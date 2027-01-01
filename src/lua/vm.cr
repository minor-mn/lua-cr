module Lua
  # Resource limits of one VM.
  class Limits
    # Wall-clock limit, counted from `VM.new` (or `VM#restart_clock`). Zero = none.
    property time_limit : Time::Span
    # Total bytes of the objects a script may create.
    property memory : Int64
    # Nesting of Lua function calls.
    property call_depth : Int32
    # How often the VM yields to other fibers. Zero = never.
    property yield_every : Time::Span

    def initialize(@time_limit : Time::Span = Time::Span::ZERO, @memory : Int64 = 64_i64 * 1024 * 1024,
                   @call_depth : Int32 = 20_000, @yield_every : Time::Span = 1.millisecond)
    end
  end

  # The arguments of a native function call, 1-based as in Lua.
  struct Args
    getter vm : VM
    getter fn : Native
    getter base : Int32
    getter size : Int32

    def initialize(@vm : VM, @fn : Native, @base : Int32, @size : Int32)
    end

    @[AlwaysInline]
    def [](index : Int32) : Value
      index <= @size ? @vm.slot(@base + index - 1) : nil
    end

    def to_a : Array(Value)
      Array(Value).new(@size) { |index| @vm.slot(@base + index) }
    end

    # --- results -------------------------------------------------------------------

    def ret : Int32
      0
    end

    def ret(value : Value) : Int32
      @vm.put(@base, value)
      1
    end

    def ret(first : Value, second : Value) : Int32
      @vm.put(@base, first)
      @vm.put(@base + 1, second)
      2
    end

    def ret(first : Value, second : Value, third : Value) : Int32
      @vm.put(@base, first)
      @vm.put(@base + 1, second)
      @vm.put(@base + 2, third)
      3
    end

    def ret_all(values : Array(Value)) : Int32
      @vm.reserve(@base + values.size)
      values.each_with_index { |value, index| @vm.put(@base + index, value) }
      values.size
    end

    # --- errors --------------------------------------------------------------------

    def error(message : String) : NoReturn
      @vm.rt_error(message)
    end

    def arg_error(index : Int32, message : String) : NoReturn
      error("bad argument ##{index} to '#{@fn.name}' (#{message})")
    end

    def type_error(index : Int32, expected : String) : NoReturn
      got = index > @size ? "no value" : Lua.type_name(self[index])
      arg_error(index, "#{expected} expected, got #{got}")
    end

    # --- checked arguments ---------------------------------------------------------

    def any(index : Int32) : Value
      arg_error(index, "value expected") if index > @size
      self[index]
    end

    def str(index : Int32) : String
      case value = self[index]
      when String  then value
      when Int64   then value.to_s
      when Float64 then Num.fmt_float(value)
      else              type_error(index, "string")
      end
    end

    def opt_str(index : Int32, default : String) : String
      self[index].nil? ? default : str(index)
    end

    def int(index : Int32) : Int64
      value = self[index]
      return value if value.is_a?(Int64)
      if converted = Num.to_int?(value)
        converted
      elsif !Num.to_number?(value).nil?
        arg_error(index, "number has no integer representation")
      else
        type_error(index, "number")
      end
    end

    def opt_int(index : Int32, default : Int64) : Int64
      self[index].nil? ? default : int(index)
    end

    # An integer or a float (a numeric string is converted).
    def num(index : Int32) : Value
      number = Num.to_number?(self[index])
      number.nil? ? type_error(index, "number") : number
    end

    def float(index : Int32) : Float64
      Num.to_float?(self[index]) || type_error(index, "number")
    end

    def table(index : Int32) : Table
      value = self[index]
      value.is_a?(Table) ? value : type_error(index, "table")
    end
  end

  # Names and precomputed hashes of the metamethods.
  module Meta
    {% for name in %w(index newindex call len eq lt le concat unm bnot tostring name metatable pairs gc
                     add sub mul div mod pow idiv band bor bxor shl shr close mode) %}
      {{name.upcase.id}} = {{"__" + name}}
      H_{{name.upcase.id}} = {{"__" + name}}.hash
    {% end %}
  end

  class Frame
    property closure : Closure
    property base : Int32 = 0
    property pc : Int32 = 0
    property cell_base : Int32 = 0
    property nresults : Int32 = 0
    property? fresh : Bool = false
    property varargs : Array(Value)? = nil

    def initialize(@closure : Closure)
    end
  end

  # Runs compiled Lua. One VM is one sandbox: its own globals, memory budget and
  # clock. Use one per script execution: either a new one, or a pooled one that
  # was prepared once (`save_globals`) and is put back with `reset` before each
  # execution. Prototypes can be shared between VMs.
  class VM
    INITIAL_STACK = 256
    INITIAL_CELLS =  32
    # `reset` keeps buffers and frames up to these sizes and drops larger ones.
    KEEP_STACK  = 1024
    KEEP_CELLS  =  128
    KEEP_FRAMES =   16
    RNG_SEED    = StaticArray[0x9E3779B97F4A7C15_u64, 0xBF58476D1CE4E5B9_u64, 0x94D049BB133111EB_u64, 0x2545F4914F6CDD1D_u64]
    # What an unused frame refers to, so it keeps no script object alive.
    IDLE             = Closure.new(Lua.compile("", "=idle"), [] of Cell)
    MAX_STACK        = 1_000_000
    MAX_C_DEPTH      =       190
    MAX_CHAIN        =     2_000
    FUEL             =     2_000
    NOREG            = Int32::MIN
    STACK_SLOT_BYTES = 16_i64
    CELL_SLOT_BYTES  =  8_i64
    # Room every native function has for results without reserving more.
    NATIVE_ROOM = 8
    # Stands for "no time limit": a deadline this far away is never reached.
    FOREVER = 36_500.days

    getter globals : Table
    getter budget : Budget
    getter limits : Limits
    # Metatable shared by all strings (nil when the string library is not loaded).
    property string_meta : Table? = nil
    # State of math.random.
    property rng_state : StaticArray(UInt64, 4) = RNG_SEED
    # The globals `reset` starts every execution from; see `save_globals`.
    @template : Table? = nil

    @stack : Pointer(Value)
    @stack_size : Int32
    @cells : Pointer(Cell)
    @cells_size : Int32
    @frames = [] of Frame
    @depth = 0
    @top = 0
    @ci_top = 0
    @c_depth = 0
    @fuel = FUEL
    # Whether the native function running now was called from Lua code.
    @lua_caller = true
    @deadline : Time::Instant
    @last_yield : Time::Instant
    # Vararg slots held by the frames in use, and the most there have been.
    @vararg_live = 0_i64
    @vararg_peak = 0_i64
    # Hides heap addresses in `tostring(table)`; see `address`.
    @address_key : UInt64 = Random::Secure.rand(UInt64)

    def initialize(@limits : Limits = Limits.new, stdlib : Bool = true)
      @budget = Budget.new(@limits.memory)
      @stack_size = INITIAL_STACK
      @stack = Pointer(Value).malloc(@stack_size)
      @cells_size = INITIAL_CELLS
      @cells = Pointer(Cell).malloc(@cells_size)
      @budget.charge(@stack_size.to_i64 * STACK_SLOT_BYTES + @cells_size.to_i64 * CELL_SLOT_BYTES)
      now = Time.instant
      @last_yield = now
      @deadline = now + (@limits.time_limit.zero? ? FOREVER : @limits.time_limit)
      @globals = Table.new(@budget, 0, 32)
      Lib.install(self) if stdlib
    end

    # Starts the time limit again from now.
    def restart_clock : Nil
      now = Time.instant
      @last_yield = now
      @deadline = now + (@limits.time_limit.zero? ? FOREVER : @limits.time_limit)
    end

    # Keeps the globals as they are now as the state `reset` returns to. Call it
    # once, after installing everything every execution needs (`Redis.install`,
    # host functions) and before running a script.
    def save_globals : Nil
      template = @globals.copy(Budget::UNLIMITED)
      # `_G` is the table itself; it is pointed at each copy in `reset`.
      self_ref = @globals.get_str("_G")
      template.set_str("_G", template) if self_ref.is_a?(Table) && self_ref.same?(@globals)
      @template = template
    end

    # Makes the VM as good as new for the next execution: the globals are those
    # of `save_globals` again, the memory budget, clock and `math.random` start
    # over, and nothing of the previous execution stays reachable. Limits changed
    # in `limits` apply from here. Also valid after an execution was interrupted.
    def reset : Nil
      template = @template || raise ArgumentError.new("Lua::VM#reset needs save_globals first")
      raise ArgumentError.new("Lua::VM#reset called while the VM is running") if @depth > 0 || @c_depth > 0
      @budget.limit = @limits.memory
      @budget.used = 0_i64
      if @stack_size > KEEP_STACK
        @stack_size = INITIAL_STACK
        @stack = Pointer(Value).malloc(@stack_size)
      else
        @stack.clear(@stack_size)
      end
      if @cells_size > KEEP_CELLS
        @cells_size = INITIAL_CELLS
        @cells = Pointer(Cell).malloc(@cells_size)
      else
        @cells.clear(@cells_size)
      end
      @budget.charge(@stack_size.to_i64 * STACK_SLOT_BYTES + @cells_size.to_i64 * CELL_SLOT_BYTES)
      @frames.truncate(0, KEEP_FRAMES) if @frames.size > KEEP_FRAMES
      @frames.each do |frame|
        frame.closure = IDLE
        frame.varargs = nil
      end
      @top = 0
      @ci_top = 0
      @fuel = FUEL
      @lua_caller = true
      @vararg_live = 0_i64
      @vararg_peak = 0_i64
      @rng_state = RNG_SEED
      # The global table itself is kept and filled from the saved one again.
      @globals.restore(template, @budget)
      self_ref = @globals.get_str("_G")
      @globals.set_str("_G", @globals) if self_ref.is_a?(Table) && self_ref.same?(template)
      restart_clock
    end

    # --- running -------------------------------------------------------------------

    # Runs a compiled chunk with this VM's globals as its environment.
    def run(proto : Prototype, args : Array(Value) = [] of Value) : Array(Value)
      call(load(proto), args)
    end

    # A function for a compiled chunk; `env` replaces the globals it sees.
    def load(proto : Prototype, env : Value = @globals) : Closure
      @budget.charge(64)
      Closure.new(proto, Array(Cell).new(proto.upvals.size) { Cell.new(env) })
    end

    # Calls a Lua value and returns all its results.
    def call(function : Value, args : Array(Value) = [] of Value) : Array(Value)
      index = @ci_top
      reserve(index + args.size + NATIVE_ROOM)
      @stack[index] = function
      args.each_with_index { |value, offset| @stack[index + 1 + offset] = value }
      state = save
      begin
        count = call_at(index, args.size, -1)
        Array(Value).new(count) { |offset| @stack[index + offset] }
      rescue ex
        restore(state)
        raise ex
      ensure
        @top = state[3]
      end
    end

    # Calls a Lua value with one to three arguments for its first result.
    def call1(function : Value, a : Value) : Value
      index = @ci_top
      reserve(index + 1 + NATIVE_ROOM)
      @stack[index + 1] = a
      finish_call1(function, index, 1)
    end

    def call1(function : Value, a : Value, b : Value) : Value
      index = @ci_top
      reserve(index + 2 + NATIVE_ROOM)
      @stack[index + 1] = a
      @stack[index + 2] = b
      finish_call1(function, index, 2)
    end

    def call1(function : Value, a : Value, b : Value, c : Value) : Value
      index = @ci_top
      reserve(index + 3 + NATIVE_ROOM)
      @stack[index + 1] = a
      @stack[index + 2] = b
      @stack[index + 3] = c
      finish_call1(function, index, 3)
    end

    private def finish_call1(function : Value, index : Int32, nargs : Int32) : Value
      @stack[index] = function
      top = @top
      call_at(index, nargs, 1)
      @top = top
      @stack[index]
    end

    # State that a protected call puts back when an error unwinds to it.
    def save : {Int32, Int32, Int32, Int32, Bool}
      {@depth, @ci_top, @c_depth, @top, @lua_caller}
    end

    def restore(state : {Int32, Int32, Int32, Int32, Bool}) : Nil
      depth = state[0]
      while @depth > depth
        @depth -= 1
        drop_varargs(@frames.unsafe_fetch(@depth))
      end
      @ci_top = state[1]
      @c_depth = state[2]
      @lua_caller = state[4]
    end

    # --- clock and memory ----------------------------------------------------------

    # Called when the fuel runs out: yields to other fibers and checks the time limit.
    def tick : Nil
      @fuel = FUEL
      now = Time.instant
      every = @limits.yield_every
      if !every.zero? && now - @last_yield >= every
        Fiber.yield
        now = Time.instant
        @last_yield = now
      end
      raise TimeoutError.new if now > @deadline
    end

    # Accounts for `units` of work (one unit is about one VM jump) done outside the
    # instruction loop, so long library calls stay interruptible.
    @[AlwaysInline]
    def burn(units : Int64) : Nil
      if units >= @fuel
        tick
      else
        @fuel -= units.to_i32!
      end
    end

    # Accounts for work proportional to `bytes` of string data.
    @[AlwaysInline]
    def burn_bytes(bytes : Int64) : Nil
      burn(bytes >> 6) if bytes > 512
    end

    # Accounts for `bytes` of newly created objects.
    @[AlwaysInline]
    def charge(bytes : Int64) : Nil
      @budget.charge(bytes)
    end

    # A new string result of `bytesize` bytes is about to be built.
    def charge_string(bytesize : Int64) : Nil
      @budget.charge(bytesize + 24)
      burn_bytes(bytesize)
    end

    def new_table(narr : Int32 = 0, nhash : Int32 = 0) : Table
      Table.new(@budget, narr, nhash)
    end

    # --- stack ---------------------------------------------------------------------

    @[AlwaysInline]
    def slot(index : Int32) : Value
      @stack[index]
    end

    @[AlwaysInline]
    def put(index : Int32, value : Value) : Nil
      @stack[index] = value
    end

    @[AlwaysInline]
    def reserve(size : Int32) : Nil
      grow_stack(size) if size > @stack_size
    end

    private def grow_stack(size : Int32) : Nil
      rt_error("stack overflow") if size > MAX_STACK
      new_size = @stack_size
      while new_size < size
        new_size *= 2
      end
      new_size = MAX_STACK if new_size > MAX_STACK
      @budget.charge((new_size - @stack_size).to_i64 * STACK_SLOT_BYTES)
      @stack = @stack.realloc(new_size)
      (@stack + @stack_size).clear(new_size - @stack_size)
      @stack_size = new_size
    end

    private def reserve_cells(size : Int32) : Nil
      return if size <= @cells_size
      new_size = @cells_size
      while new_size < size
        new_size *= 2
      end
      @budget.charge((new_size - @cells_size).to_i64 * CELL_SLOT_BYTES)
      @cells = @cells.realloc(new_size)
      (@cells + @cells_size).clear(new_size - @cells_size)
      @cells_size = new_size
    end

    # --- errors --------------------------------------------------------------------

    # "chunk:line: " of the Lua function `level` levels up (1 = the one running now).
    def where(level : Int32 = 1) : String
      return "" if level <= 0
      unless @lua_caller
        # The running native function was called by another native one (as in
        # `pcall(error, "x")`), which has no position.
        return "" if level == 1
        level -= 1
      end
      index = @depth - level
      return "" if index < 0
      frame = @frames.unsafe_fetch(index)
      proto = frame.closure.proto
      line = frame.pc > 0 ? proto.lines[frame.pc - 1] : proto.line_defined
      "#{proto.source}:#{line}: "
    end

    def rt_error(message : String) : NoReturn
      raise ScriptError.new(where(1) + message)
    end

    private def type_error(action : String, value : Value, operand : Int32 = NOREG) : NoReturn
      rt_error("attempt to #{action} a #{Lua.type_name(value)} value#{varinfo(operand)}")
    end

    # Describes the variable an operand of the current instruction came from.
    private def varinfo(operand : Int32) : String
      return "" if operand == NOREG || @depth == 0
      frame = @frames.unsafe_fetch(@depth - 1)
      proto = frame.closure.proto
      pc = frame.pc - 1
      if operand < 0
        constant = proto.consts[~operand]?
        return constant.is_a?(String) ? " (constant '#{constant}')" : ""
      end
      describe_register(proto, pc, operand)
    end

    private def local_name(proto : Prototype, pc : Int32, cell : Bool, slot : Int32) : String?
      proto.locals.each do |local|
        if local.cell? == cell && local.slot == slot && local.start_pc <= pc && pc < local.end_pc
          return local.name
        end
      end
      nil
    end

    private def describe_register(proto : Prototype, pc : Int32, reg : Int32) : String
      if name = local_name(proto, pc, false, reg)
        return " (local '#{name}')"
      end
      index = pc - 1
      while index >= 0
        ins = proto.code[index]
        case ins.op
        when .move?
          if ins.a == reg
            name = local_name(proto, index, false, ins.b)
            return name ? " (local '#{name}')" : ""
          end
        when .gettabup?
          if ins.a == reg
            kind = proto.upvals[ins.b]?.try(&.name) == "_ENV" ? "global" : "field"
            return " (#{kind} '#{proto.consts[ins.c]}')"
          end
        when .getfield?
          return " (field '#{proto.consts[ins.c]}')" if ins.a == reg
        when .gettable?
          if ins.a == reg
            key = ins.c < 0 ? proto.consts[~ins.c]? : nil
            return key.is_a?(String) ? " (field '#{key}')" : ""
          end
        when .self?
          return " (method '#{proto.consts[ins.c]}')" if ins.a == reg
          return "" if ins.a + 1 == reg
        when .getupval?
          return " (upvalue '#{proto.upvals[ins.b].name}')" if ins.a == reg
        when .getcell?
          if ins.a == reg
            name = local_name(proto, index, true, ins.b)
            return name ? " (local '#{name}')" : ""
          end
        when .loadk?, .loadbool?, .newtable?, .closure?, .unm?, .bnot?, .not?, .len?, .concat?,
             .add?, .sub?, .mul?, .div?, .mod?, .pow?, .idiv?, .band?, .bor?, .bxor?, .shl?, .shr?
          return "" if ins.a == reg
        when .loadnil?
          return "" if ins.a <= reg < ins.a + ins.b
        when .call?, .vararg?
          return "" if reg >= ins.a
        when .tforcall?
          return "" if reg >= ins.b + 3
        end
        index -= 1
      end
      ""
    end

    # --- metatables ----------------------------------------------------------------

    def metatable_of(value : Value) : Table?
      case value
      when Table  then value.metatable
      when String then @string_meta
      end
    end

    private def metamethod(value : Value, name : String, hash : UInt64) : Value
      if table = metatable_of(value)
        table.get_str(name, hash)
      end
    end

    # `obj[key]` with metamethods.
    def index(obj : Value, key : Value, operand : Int32 = NOREG) : Value
      MAX_CHAIN.times do
        if obj.is_a?(Table)
          value = obj.get(key)
          return value unless value.nil?
          meta = obj.metatable
          return nil if meta.nil?
          handler = meta.get_str(Meta::INDEX, Meta::H_INDEX)
          return nil if handler.nil?
        else
          handler = metamethod(obj, Meta::INDEX, Meta::H_INDEX)
          type_error("index", obj, operand) if handler.nil?
        end
        return call1(handler, obj, key) if handler.is_a?(Function)
        obj = handler
        operand = NOREG
      end
      rt_error("'__index' chain too long; possible loop")
    end

    # Indexing an upvalue (usually _ENV) that cannot be indexed.
    private def check_upvalue(obj : Value, proto : Prototype, upvalue : Int32) : Nil
      return if obj.is_a?(Table) || !metatable_of(obj).nil?
      name = proto.upvals[upvalue]?.try(&.name) || "?"
      rt_error("attempt to index a #{Lua.type_name(obj)} value (upvalue '#{name}')")
    end

    # Raw assignment with the errors a script should see.
    def table_set(table : Table, key : Value, value : Value) : Nil
      rt_error("Attempt to modify a readonly table") if table.frozen?
      case key
      when Nil     then rt_error("table index is nil")
      when Float64 then rt_error("table index is NaN") if key.nan?
      when String  then burn_bytes(key.bytesize)
      end
      table.set(key, value)
    end

    # `obj[key] = value` with metamethods.
    def setindex(obj : Value, key : Value, value : Value, operand : Int32 = NOREG) : Nil
      MAX_CHAIN.times do
        if obj.is_a?(Table)
          meta = obj.metatable
          return table_set(obj, key, value) if meta.nil?
          return table_set(obj, key, value) unless obj.get(key).nil?
          handler = meta.get_str(Meta::NEWINDEX, Meta::H_NEWINDEX)
          return table_set(obj, key, value) if handler.nil?
        else
          handler = metamethod(obj, Meta::NEWINDEX, Meta::H_NEWINDEX)
          type_error("index", obj, operand) if handler.nil?
        end
        if handler.is_a?(Function)
          call1(handler, obj, key, value)
          return
        end
        obj = handler
        operand = NOREG
      end
      rt_error("'__newindex' chain too long; possible loop")
    end

    # --- comparison ----------------------------------------------------------------

    @[AlwaysInline]
    def truthy?(value : Value) : Bool
      value.is_a?(Bool) ? value : !value.nil?
    end

    private def string_equal(a : String, b : String) : Bool
      return true if a.same?(b)
      return false unless a.bytesize == b.bytesize
      burn_bytes(a.bytesize)
      a == b
    end

    def raw_equal(a : Value, b : Value) : Bool
      case a
      when Int64    then b.is_a?(Int64) ? a == b : (b.is_a?(Float64) && Num.eq(a, b))
      when Float64  then b.is_a?(Float64) ? a == b : (b.is_a?(Int64) && Num.eq(b, a))
      when String   then b.is_a?(String) && string_equal(a, b)
      when Nil      then b.nil?
      when Bool     then b.is_a?(Bool) && a == b
      when Table    then b.is_a?(Table) && a.same?(b)
      when Function then b.is_a?(Function) && a.same?(b)
      else               false
      end
    end

    # `a == b` with the `__eq` metamethod.
    @[AlwaysInline]
    def equals(a : Value, b : Value) : Bool
      if a.is_a?(Int64) && b.is_a?(Int64)
        a == b
      elsif a.is_a?(Table) && b.is_a?(Table)
        a.same?(b) || table_equal(a, b)
      else
        raw_equal(a, b)
      end
    end

    private def table_equal(a : Table, b : Table) : Bool
      return false if a.metatable.nil? && b.metatable.nil?
      handler = metamethod(a, Meta::EQ, Meta::H_EQ)
      handler = metamethod(b, Meta::EQ, Meta::H_EQ) if handler.nil?
      return false if handler.nil?
      truthy?(call1(handler, a, b))
    end

    private def compare_strings(a : String, b : String) : Int32
      burn_bytes(Math.min(a.bytesize, b.bytesize))
      a.to_slice <=> b.to_slice
    end

    private def compare_error(a : Value, b : Value) : NoReturn
      left = Lua.type_name(a)
      right = Lua.type_name(b)
      if left == right
        rt_error("attempt to compare two #{left} values")
      else
        rt_error("attempt to compare #{left} with #{right}")
      end
    end

    # `a < b` with the `__lt` metamethod.
    def less_than(a : Value, b : Value) : Bool
      case a
      when Int64
        return a < b if b.is_a?(Int64)
        return Num.lt(a, b) if b.is_a?(Float64)
      when Float64
        return a < b if b.is_a?(Float64)
        return Num.lt(a, b) if b.is_a?(Int64)
      when String
        return compare_strings(a, b) < 0 if b.is_a?(String)
      end
      handler = metamethod(a, Meta::LT, Meta::H_LT)
      handler = metamethod(b, Meta::LT, Meta::H_LT) if handler.nil?
      compare_error(a, b) if handler.nil?
      truthy?(call1(handler, a, b))
    end

    # `a <= b` with the `__le` metamethod.
    def less_equal(a : Value, b : Value) : Bool
      case a
      when Int64
        return a <= b if b.is_a?(Int64)
        return Num.le(a, b) if b.is_a?(Float64)
      when Float64
        return a <= b if b.is_a?(Float64)
        return Num.le(a, b) if b.is_a?(Int64)
      when String
        return compare_strings(a, b) <= 0 if b.is_a?(String)
      end
      handler = metamethod(a, Meta::LE, Meta::H_LE)
      handler = metamethod(b, Meta::LE, Meta::H_LE) if handler.nil?
      compare_error(a, b) if handler.nil?
      truthy?(call1(handler, a, b))
    end

    # --- arithmetic ----------------------------------------------------------------

    private def int_arith(op : Op, a : Int64, b : Int64) : Value
      case op
      when .add? then a &+ b
      when .sub? then a &- b
      when .mul? then a &* b
      when .div? then a.to_f64 / b.to_f64
      when .pow? then a.to_f64 ** b.to_f64
      when .mod?
        rt_error("attempt to perform 'n%0'") if b == 0
        Num.mod(a, b)
      when .idiv?
        rt_error("attempt to divide by zero") if b == 0
        Num.idiv(a, b)
      when .band? then a & b
      when .bor?  then a | b
      when .bxor? then a ^ b
      when .shl?  then Num.shift_left(a, b)
      when .shr?  then Num.shift_left(a, 0_i64 &- b)
      else             raise "not an arithmetic operator"
      end
    end

    private def float_arith(op : Op, a : Float64, b : Float64) : Value
      case op
      when .add?  then a + b
      when .sub?  then a - b
      when .mul?  then a * b
      when .div?  then a / b
      when .pow?  then a ** b
      when .mod?  then Num.mod(a, b)
      when .idiv? then Num.idiv(a, b)
      else             raise "not a float operator"
      end
    end

    private def arith_meta(op : Op) : {String, UInt64}
      case op
      when .add?  then {Meta::ADD, Meta::H_ADD}
      when .sub?  then {Meta::SUB, Meta::H_SUB}
      when .mul?  then {Meta::MUL, Meta::H_MUL}
      when .div?  then {Meta::DIV, Meta::H_DIV}
      when .mod?  then {Meta::MOD, Meta::H_MOD}
      when .pow?  then {Meta::POW, Meta::H_POW}
      when .idiv? then {Meta::IDIV, Meta::H_IDIV}
      when .band? then {Meta::BAND, Meta::H_BAND}
      when .bor?  then {Meta::BOR, Meta::H_BOR}
      when .bxor? then {Meta::BXOR, Meta::H_BXOR}
      when .shl?  then {Meta::SHL, Meta::H_SHL}
      when .shr?  then {Meta::SHR, Meta::H_SHR}
      when .unm?  then {Meta::UNM, Meta::H_UNM}
      when .bnot? then {Meta::BNOT, Meta::H_BNOT}
      else             raise "not an arithmetic operator"
      end
    end

    private def bitwise?(op : Op) : Bool
      op.band? || op.bor? || op.bxor? || op.shl? || op.shr? || op.bnot?
    end

    # Any binary arithmetic or bitwise operator, with coercions and metamethods.
    def arith(op : Op, a : Value, b : Value, ra : Int32 = NOREG, rb : Int32 = NOREG) : Value
      return int_arith(op, a, b) if a.is_a?(Int64) && b.is_a?(Int64)
      if bitwise?(op)
        # Strings are not converted here: only arithmetic has string coercion.
        if (a.is_a?(Int64) || a.is_a?(Float64)) && (b.is_a?(Int64) || b.is_a?(Float64))
          i = Num.to_int?(a)
          j = Num.to_int?(b)
          return int_arith(op, i, j) if i && j
        end
        x = nil
      else
        x = Num.to_number?(a)
        y = Num.to_number?(b)
        return int_arith(op, x, y) if x.is_a?(Int64) && y.is_a?(Int64)
        return float_arith(op, Num.as_float(x), Num.as_float(y)) unless x.nil? || y.nil?
      end
      name, hash = arith_meta(op)
      handler = metamethod(a, name, hash)
      handler = metamethod(b, name, hash) if handler.nil?
      return call1(handler, a, b) unless handler.nil?
      if bitwise?(op)
        if (a.is_a?(Int64) || a.is_a?(Float64)) && (b.is_a?(Int64) || b.is_a?(Float64))
          rt_error("number has no integer representation")
        end
        culprit, operand = a.is_a?(Int64) || a.is_a?(Float64) ? {b, rb} : {a, ra}
        type_error("perform bitwise operation on", culprit, operand)
      end
      # The string library's arithmetic metamethods report a failed coercion this way.
      if a.is_a?(String) || b.is_a?(String)
        rt_error("attempt to #{name.lchop("__")} a '#{Lua.type_name(a)}' with a '#{Lua.type_name(b)}'")
      end
      culprit, operand = x.nil? ? {a, ra} : {b, rb}
      type_error("perform arithmetic on", culprit, operand)
    end

    private def unary_minus(value : Value, operand : Int32) : Value
      case number = Num.to_number?(value)
      when Int64   then return 0_i64 &- number
      when Float64 then return -number
      end
      handler = metamethod(value, Meta::UNM, Meta::H_UNM)
      return call1(handler, value, value) unless handler.nil?
      rt_error("attempt to unm a 'string' with a 'string'") if value.is_a?(String)
      type_error("perform arithmetic on", value, operand)
    end

    private def bitwise_not(value : Value, operand : Int32) : Value
      if value.is_a?(Float64) && (integer = Num.float_to_int?(value))
        return ~integer
      end
      handler = metamethod(value, Meta::BNOT, Meta::H_BNOT)
      return call1(handler, value, value) unless handler.nil?
      rt_error("number has no integer representation") if value.is_a?(Float64)
      type_error("perform bitwise operation on", value, operand)
    end

    # `#value` with the `__len` metamethod.
    def length(value : Value, operand : Int32 = NOREG) : Value
      case value
      when String
        value.bytesize.to_i64
      when Table
        meta = value.metatable
        return value.length if meta.nil?
        handler = meta.get_str(Meta::LEN, Meta::H_LEN)
        handler.nil? ? value.length : call1(handler, value)
      else
        type_error("get length of", value, operand)
      end
    end

    # `#value` as an integer, for the library functions.
    def length_int(value : Value) : Int64
      result = length(value)
      return result if result.is_a?(Int64)
      Num.to_int?(result) || rt_error("object length is not an integer")
    end

    # --- strings -------------------------------------------------------------------

    def self.raw_tostring(value : Value) : String
      case value
      in Nil      then "nil"
      in Bool     then value ? "true" : "false"
      in Int64    then value.to_s
      in Float64  then Num.fmt_float(value)
      in String   then value
      in Table    then "table"
      in Function then "function"
      end
    end

    # What `tostring` shows for a table or function: a number that is unique
    # to the object in this VM but does not reveal its address in the heap.
    def address(object : Table | Function) : String
      x = object.object_id ^ @address_key
      x = (x ^ (x >> 30)) &* 0xBF58476D1CE4E5B9_u64
      x = (x &+ (@address_key >> 1 | 1)) &* 0x94D049BB133111EB_u64
      x ^= x >> 32
      x = (x &+ @address_key) &* 0x9E3779B97F4A7C15_u64
      "0x#{(x ^ (x >> 29)).to_s(16).rjust(16, '0')}"
    end

    # `tostring(value)` with the `__tostring` and `__name` metafields.
    def tostring(value : Value) : String
      if value.is_a?(Table) && (meta = value.metatable)
        handler = meta.get_str(Meta::TOSTRING, Meta::H_TOSTRING)
        unless handler.nil?
          case result = call1(handler, value)
          when String         then return result
          when Int64, Float64 then return VM.raw_tostring(result)
          else                     rt_error("'__tostring' must return a string")
          end
        end
        name = meta.get_str(Meta::NAME, Meta::H_NAME)
        return "#{name}: #{address(value)}" if name.is_a?(String)
      end
      case value
      when Table    then "table: #{address(value)}"
      when Function then "function: #{address(value)}"
      else               VM.raw_tostring(value)
      end
    end

    private def concat_piece(value : Value) : String?
      case value
      when String  then value
      when Int64   then value.to_s
      when Float64 then Num.fmt_float(value)
      end
    end

    # Joins strings, charging the result to the memory budget.
    def join(pieces : Array(String), total : Int32) : String
      charge_string(total.to_i64)
      String.new(total) do |buffer|
        offset = 0
        pieces.each do |piece|
          piece.to_slice.copy_to(buffer + offset, piece.bytesize)
          offset += piece.bytesize
        end
        {total, 0}
      end
    end

    private def concat_pair(a : Value, b : Value, ra : Int32, rb : Int32) : Value
      left = concat_piece(a)
      right = concat_piece(b)
      if left && right
        total = left.bytesize.to_i64 + right.bytesize
        rt_error("string length overflow") if total > Int32::MAX
        return join([left, right], total.to_i32)
      end
      handler = metamethod(a, Meta::CONCAT, Meta::H_CONCAT)
      handler = metamethod(b, Meta::CONCAT, Meta::H_CONCAT) if handler.nil?
      return call1(handler, a, b) unless handler.nil?
      culprit, operand = left ? {b, rb} : {a, ra}
      type_error("concatenate", culprit, operand)
    end

    # R[first] .. ... .. R[last], both absolute stack indexes.
    private def concat_range(first : Int32, last : Int32, base : Int32) : Value
      count = last - first + 1
      pieces = Array(String).new(count)
      total = 0_i64
      index = first
      while index <= last
        piece = concat_piece(@stack[index])
        break unless piece
        pieces << piece
        total += piece.bytesize
        index += 1
      end
      if index > last
        rt_error("string length overflow") if total > Int32::MAX
        return pieces.first if count == 1
        return join(pieces, total.to_i32)
      end
      # Some operand needs a metamethod: go pairwise from the right, as Lua does.
      result = @stack[last]
      index = last - 1
      while index >= first
        result = concat_pair(@stack[index], result, index - base, index + 1 == last ? last - base : NOREG)
        index -= 1
      end
      result
    end

    # --- calls ---------------------------------------------------------------------

    # Replaces a non-function at `index` by its `__call` handler, which gets the
    # value as first argument. Returns the new argument count.
    private def call_meta(index : Int32, nargs : Int32, operand : Int32) : Int32
      MAX_CHAIN.times do
        value = @stack[index]
        return nargs if value.is_a?(Function)
        handler = metamethod(value, Meta::CALL, Meta::H_CALL)
        type_error("call", value, operand) if handler.nil?
        reserve(index + nargs + 2 + NATIVE_ROOM)
        offset = nargs
        while offset >= 0
          @stack[index + offset + 1] = @stack[index + offset]
          offset -= 1
        end
        @stack[index] = handler
        nargs += 1
        operand = NOREG
      end
      rt_error("'__call' chain too long; possible loop")
    end

    private def setup_frame(frame : Frame, closure : Closure, base : Int32, nargs : Int32) : Nil
      proto = closure.proto
      reserve(base + proto.max_stack)
      params = proto.num_params
      varargs = nil
      if nargs < params
        index = nargs
        while index < params
          @stack[base + index] = nil
          index += 1
        end
      elsif nargs > params && proto.vararg?
        extra = nargs - params
        hold_varargs(extra)
        varargs = Array(Value).new(extra) { |offset| @stack[base + params + offset] }
      end
      frame.closure = closure
      frame.base = base
      frame.pc = 0
      frame.varargs = varargs
      reserve_cells(frame.cell_base + proto.num_cells) if proto.num_cells > 0
      @ci_top = base + proto.max_stack
    end

    # The extra arguments of a vararg function live outside the stack until it
    # returns. Like the stack, they are charged up to the most held at once.
    private def hold_varargs(count : Int32) : Nil
      @vararg_live += count
      if @vararg_live > @vararg_peak
        @budget.charge((@vararg_live - @vararg_peak) * STACK_SLOT_BYTES)
        @vararg_peak = @vararg_live
      end
      burn(count.to_i64 >> 4) if count > 64
    end

    @[AlwaysInline]
    private def drop_varargs(frame : Frame) : Nil
      if varargs = frame.varargs
        @vararg_live -= varargs.size
        frame.varargs = nil
      end
    end

    private def push_frame(closure : Closure, index : Int32, nargs : Int32, nresults : Int32, fresh : Bool) : Frame
      depth = @depth
      rt_error("stack overflow") if depth >= @limits.call_depth
      if depth < @frames.size
        frame = @frames.unsafe_fetch(depth)
      else
        frame = Frame.new(closure)
        @frames << frame
      end
      if depth > 0
        caller = @frames.unsafe_fetch(depth - 1)
        frame.cell_base = caller.cell_base + caller.closure.proto.num_cells
      else
        frame.cell_base = 0
      end
      frame.nresults = nresults
      frame.fresh = fresh
      setup_frame(frame, closure, index + 1, nargs)
      @depth = depth + 1
      frame
    end

    # Calls a native function whose arguments follow it on the stack, and leaves
    # its results at `index`, adjusted to `nresults` (or all of them, setting top).
    private def call_native(native : Native, index : Int32, nargs : Int32, nresults : Int32, from_lua : Bool) : Int32
      reserve(index + 1 + nargs + NATIVE_ROOM)
      saved = @ci_top
      caller = @lua_caller
      @ci_top = index + 1 + nargs
      @lua_caller = from_lua
      count = native.proc.call(Args.new(self, native, index + 1, nargs))
      @ci_top = saved
      @lua_caller = caller
      if nresults < 0
        offset = 0
        while offset < count
          @stack[index + offset] = @stack[index + 1 + offset]
          offset += 1
        end
        @top = index + count
        count
      else
        offset = 0
        while offset < nresults
          @stack[index + offset] = offset < count ? @stack[index + 1 + offset] : nil
          offset += 1
        end
        nresults
      end
    end

    # Calls the value at stack `index` with the `nargs` values after it. The
    # results replace them from `index` on; returns how many there are.
    def call_at(index : Int32, nargs : Int32, nresults : Int32) : Int32
      function = @stack[index]
      unless function.is_a?(Function)
        nargs = call_meta(index, nargs, NOREG)
        function = @stack[index]
      end
      if function.is_a?(Closure)
        rt_error("stack overflow") if @c_depth >= MAX_C_DEPTH
        saved = @ci_top
        caller = @lua_caller
        @c_depth += 1
        @lua_caller = true
        push_frame(function, index, nargs, nresults, true)
        execute
        @c_depth -= 1
        @ci_top = saved
        @lua_caller = caller
        nresults < 0 ? @top - index : nresults
      else
        call_native(function.as(Native), index, nargs, nresults, false)
      end
    end

    # --- numeric for ---------------------------------------------------------------

    private def for_number(value : Value, what : String) : Float64
      Num.to_float?(value) || rt_error("bad 'for' #{what} (number expected, got #{Lua.type_name(value)})")
    end

    # Prepares the loop whose registers start at stack index `a`; true = skip it.
    private def for_prep(a : Int32) : Bool
      init = @stack[a]
      limit = @stack[a + 1]
      step = @stack[a + 2]
      if init.is_a?(Int64) && step.is_a?(Int64)
        rt_error("'for' step is zero") if step == 0
        if limit.is_a?(Int64)
          bound = limit
        else
          number = Num.to_number?(limit)
          float = number.is_a?(Float64) ? number : 0.0
          if number.is_a?(Int64)
            bound = number
          elsif !number.is_a?(Float64)
            rt_error("bad 'for' limit (number expected, got #{Lua.type_name(limit)})")
          elsif float.nan?
            return true
          elsif converted = Num.float_to_int?(step > 0 ? float.floor : float.ceil)
            bound = converted
          elsif float > 0
            return true if step < 0
            bound = Int64::MAX
          else
            return true if step > 0
            bound = Int64::MIN
          end
        end
        return true if step > 0 ? init > bound : init < bound
        count = if step > 0
                  (bound.to_u64! &- init.to_u64!) // step.to_u64!
                else
                  (init.to_u64! &- bound.to_u64!) // ((0_i64 &- (step &+ 1)).to_u64! &+ 1)
                end
        @stack[a + 1] = count.to_i64!
        @stack[a + 3] = init
        false
      else
        first = for_number(init, "initial value")
        last = for_number(limit, "limit")
        delta = for_number(step, "step")
        rt_error("'for' step is zero") if delta == 0
        return true if delta > 0 ? last < first : first < last
        @stack[a] = first
        @stack[a + 1] = last
        @stack[a + 2] = delta
        @stack[a + 3] = first
        false
      end
    end

    # --- the instruction loop ------------------------------------------------------

    private macro rk(operand)
      ({{operand}} >= 0 ? @stack[base + {{operand}}] : k[~{{operand}}])
    end

    private macro load_frame
      cl = frame.closure
      proto = cl.proto
      code = proto.code.to_unsafe
      k = proto.consts.to_unsafe
      kh = proto.const_hashes.to_unsafe
      base = frame.base
      pc = frame.pc
    end

    private macro jump
      pc = ins.a
      if (@fuel -= 1) <= 0
        tick
      end
    end

    private macro do_call(index, nargs, nresults, operand)
      %index = {{index}}
      %nargs = {{nargs}}
      if (@fuel -= 1) <= 0
        tick
      end
      %function = @stack[%index]
      unless %function.is_a?(Function)
        %nargs = call_meta(%index, %nargs, {{operand}})
        %function = @stack[%index]
      end
      if %function.is_a?(Closure)
        frame = push_frame(%function, %index, %nargs, {{nresults}}, false)
        load_frame
      else
        call_native(%function.as(Native), %index, %nargs, {{nresults}}, true)
      end
    end

    # Runs the frame on top until it returns. Calls between Lua functions do not
    # recurse here, so Lua recursion does not use the machine stack.
    private def execute : Nil
      frame = @frames.unsafe_fetch(@depth - 1)
      cl = frame.closure
      proto = cl.proto
      code = proto.code.to_unsafe
      k = proto.consts.to_unsafe
      kh = proto.const_hashes.to_unsafe
      base = frame.base
      pc = frame.pc
      loop do
        ins = code[pc]
        pc += 1
        frame.pc = pc
        case ins.op
        in .move?
          @stack[base + ins.a] = @stack[base + ins.b]
        in .loadk?
          @stack[base + ins.a] = k[ins.b]
        in .loadnil?
          index = base + ins.a
          last = index + ins.b
          while index < last
            @stack[index] = nil
            index += 1
          end
        in .loadbool?
          @stack[base + ins.a] = ins.b != 0
        in .getupval?
          @stack[base + ins.a] = cl.upvals.unsafe_fetch(ins.b).value
        in .setupval?
          cl.upvals.unsafe_fetch(ins.a).value = rk(ins.b)
        in .newcell?
          @budget.charge(32)
          @cells[frame.cell_base + ins.a] = Cell.new(ins.b >= 0 ? @stack[base + ins.b] : nil)
        in .getcell?
          @stack[base + ins.a] = @cells[frame.cell_base + ins.b].value
        in .setcell?
          @cells[frame.cell_base + ins.a].value = rk(ins.b)
        in .gettabup?
          obj = cl.upvals.unsafe_fetch(ins.b).value
          key = k[ins.c].as(String)
          if obj.is_a?(Table)
            value = obj.get_str(key, kh[ins.c])
            value = index(obj, key) if value.nil? && !obj.metatable.nil?
          else
            check_upvalue(obj, proto, ins.b)
            value = index(obj, key)
          end
          @stack[base + ins.a] = value
        in .settabup?
          obj = cl.upvals.unsafe_fetch(ins.a).value
          key = k[ins.b].as(String)
          value = rk(ins.c)
          if obj.is_a?(Table) && obj.plain?
            obj.set_str(key, kh[ins.b], value)
          else
            check_upvalue(obj, proto, ins.a)
            setindex(obj, key, value)
          end
        in .gettable?
          obj = @stack[base + ins.b]
          key = rk(ins.c)
          if obj.is_a?(Table)
            if key.is_a?(Int64)
              value = obj.get_int(key)
            elsif key.is_a?(String)
              burn_bytes(key.bytesize)
              value = obj.get_str(key, key.hash)
            else
              value = obj.get(key)
            end
            value = index(obj, key) if value.nil? && !obj.metatable.nil?
          else
            value = index(obj, key, ins.b)
          end
          @stack[base + ins.a] = value
        in .getfield?
          obj = @stack[base + ins.b]
          key = k[ins.c].as(String)
          if obj.is_a?(Table)
            value = obj.get_str(key, kh[ins.c])
            value = index(obj, key) if value.nil? && !obj.metatable.nil?
          else
            value = index(obj, key, ins.b)
          end
          @stack[base + ins.a] = value
        in .settable?
          obj = @stack[base + ins.a]
          key = rk(ins.b)
          value = rk(ins.c)
          if obj.is_a?(Table) && obj.plain?
            if key.is_a?(Int64)
              obj.set_int(key, value)
            elsif key.is_a?(String)
              burn_bytes(key.bytesize)
              obj.set_str(key, key.hash, value)
            else
              table_set(obj, key, value)
            end
          else
            setindex(obj, key, value, ins.a)
          end
        in .setfield?
          obj = @stack[base + ins.a]
          key = k[ins.b].as(String)
          value = rk(ins.c)
          if obj.is_a?(Table) && obj.plain?
            obj.set_str(key, kh[ins.b], value)
          else
            setindex(obj, key, value, ins.a)
          end
        in .newtable?
          table = Table.new(@budget, ins.b, ins.c)
          @stack[base + ins.a] = table
        in .self?
          obj = @stack[base + ins.b]
          key = k[ins.c].as(String)
          if obj.is_a?(Table)
            value = obj.get_str(key, kh[ins.c])
            value = index(obj, key) if value.nil? && !obj.metatable.nil?
          else
            value = index(obj, key, ins.b)
          end
          @stack[base + ins.a + 1] = obj
          @stack[base + ins.a] = value
        in .add?
          b = rk(ins.b)
          c = rk(ins.c)
          if b.is_a?(Int64) && c.is_a?(Int64)
            @stack[base + ins.a] = b &+ c
          elsif b.is_a?(Float64) && c.is_a?(Float64)
            @stack[base + ins.a] = b + c
          else
            value = arith(Op::ADD, b, c, ins.b, ins.c)
            @stack[base + ins.a] = value
          end
        in .sub?
          b = rk(ins.b)
          c = rk(ins.c)
          if b.is_a?(Int64) && c.is_a?(Int64)
            @stack[base + ins.a] = b &- c
          elsif b.is_a?(Float64) && c.is_a?(Float64)
            @stack[base + ins.a] = b - c
          else
            value = arith(Op::SUB, b, c, ins.b, ins.c)
            @stack[base + ins.a] = value
          end
        in .mul?
          b = rk(ins.b)
          c = rk(ins.c)
          if b.is_a?(Int64) && c.is_a?(Int64)
            @stack[base + ins.a] = b &* c
          elsif b.is_a?(Float64) && c.is_a?(Float64)
            @stack[base + ins.a] = b * c
          else
            value = arith(Op::MUL, b, c, ins.b, ins.c)
            @stack[base + ins.a] = value
          end
        in .div?, .mod?, .pow?, .idiv?, .band?, .bor?, .bxor?, .shl?, .shr?
          value = arith(ins.op, rk(ins.b), rk(ins.c), ins.b, ins.c)
          @stack[base + ins.a] = value
        in .unm?
          operand = @stack[base + ins.b]
          if operand.is_a?(Int64)
            @stack[base + ins.a] = 0_i64 &- operand
          elsif operand.is_a?(Float64)
            @stack[base + ins.a] = -operand
          else
            value = unary_minus(operand, ins.b)
            @stack[base + ins.a] = value
          end
        in .bnot?
          operand = @stack[base + ins.b]
          if operand.is_a?(Int64)
            @stack[base + ins.a] = ~operand
          else
            value = bitwise_not(operand, ins.b)
            @stack[base + ins.a] = value
          end
        in .not?
          @stack[base + ins.a] = !truthy?(@stack[base + ins.b])
        in .len?
          operand = @stack[base + ins.b]
          if operand.is_a?(String)
            @stack[base + ins.a] = operand.bytesize.to_i64
          elsif operand.is_a?(Table) && operand.metatable.nil?
            @stack[base + ins.a] = operand.length
          else
            value = length(operand, ins.b)
            @stack[base + ins.a] = value
          end
        in .concat?
          value = concat_range(base + ins.b, base + ins.c, base)
          @stack[base + ins.a] = value
        in .jmp?
          jump
        in .jmpif?
          if truthy?(@stack[base + ins.b])
            jump
          end
        in .jmpifnot?
          unless truthy?(@stack[base + ins.b])
            jump
          end
        in .jeq?
          if equals(rk(ins.b), rk(ins.c))
            jump
          end
        in .jne?
          unless equals(rk(ins.b), rk(ins.c))
            jump
          end
        in .jlt?
          b = rk(ins.b)
          c = rk(ins.c)
          if b.is_a?(Int64) && c.is_a?(Int64) ? b < c : less_than(b, c)
            jump
          end
        in .jnlt?
          b = rk(ins.b)
          c = rk(ins.c)
          unless b.is_a?(Int64) && c.is_a?(Int64) ? b < c : less_than(b, c)
            jump
          end
        in .jle?
          b = rk(ins.b)
          c = rk(ins.c)
          if b.is_a?(Int64) && c.is_a?(Int64) ? b <= c : less_equal(b, c)
            jump
          end
        in .jnle?
          b = rk(ins.b)
          c = rk(ins.c)
          unless b.is_a?(Int64) && c.is_a?(Int64) ? b <= c : less_equal(b, c)
            jump
          end
        in .call?
          do_call(base + ins.a, (ins.b == 0 ? @top - (base + ins.a) - 1 : ins.b - 1), ins.c - 1, ins.a)
        in .tailcall?
          index = base + ins.a
          nargs = ins.b == 0 ? @top - index - 1 : ins.b - 1
          if (@fuel -= 1) <= 0
            tick
          end
          function = @stack[index]
          unless function.is_a?(Function)
            nargs = call_meta(index, nargs, ins.a)
            function = @stack[index]
          end
          if function.is_a?(Closure)
            target = base - 1
            offset = 0
            while offset <= nargs
              @stack[target + offset] = @stack[index + offset]
              offset += 1
            end
            drop_varargs(frame)
            setup_frame(frame, function, base, nargs)
            load_frame
          else
            # The RETURN that follows hands the results on.
            call_native(function.as(Native), index, nargs, -1, true)
          end
        in .return?
          first = base + ins.a
          count = ins.b == 0 ? @top - first : ins.b - 1
          target = base - 1
          nresults = frame.nresults
          if nresults < 0
            offset = 0
            while offset < count
              @stack[target + offset] = @stack[first + offset]
              offset += 1
            end
            @top = target + count
          else
            offset = 0
            while offset < nresults
              @stack[target + offset] = offset < count ? @stack[first + offset] : nil
              offset += 1
            end
          end
          burn(count.to_i64 >> 4) if count > 64
          drop_varargs(frame)
          @depth -= 1
          return if frame.fresh?
          frame = @frames.unsafe_fetch(@depth - 1)
          load_frame
          @ci_top = base + proto.max_stack
        in .forprep?
          if for_prep(base + ins.b)
            pc = ins.a
          end
        in .forloop?
          index = base + ins.b
          step = @stack[index + 2]
          if step.is_a?(Int64)
            remaining = @stack[index + 1].as(Int64).to_u64!
            if remaining > 0
              @stack[index + 1] = (remaining &- 1).to_i64!
              counter = @stack[index].as(Int64) &+ step
              @stack[index] = counter
              @stack[index + 3] = counter
              jump
            end
          else
            delta = step.as(Float64)
            counter = @stack[index].as(Float64) + delta
            limit = @stack[index + 1].as(Float64)
            if delta > 0 ? counter <= limit : limit <= counter
              @stack[index] = counter
              @stack[index + 3] = counter
              jump
            end
          end
        in .tforcall?
          index = base + ins.b
          iterator = @stack[index]
          state = @stack[index + 1]
          first = index + 3
          if iterator.is_a?(Native) && iterator.same?(Lib::NEXT) && state.is_a?(Table)
            entry = state.next_entry(@stack[index + 2])
            if entry
              @stack[first] = entry[0]
              @stack[first + 1] = entry[1]
            else
              @stack[first] = nil
              @stack[first + 1] = nil
            end
            offset = 2
            while offset < ins.c
              @stack[first + offset] = nil
              offset += 1
            end
          elsif iterator.is_a?(Native) && iterator.same?(Lib::IPAIRS_ITER) && state.is_a?(Table) && state.metatable.nil? &&
                (control = @stack[index + 2]).is_a?(Int64)
            value = state.get_int(control &+ 1)
            @stack[first] = value.nil? ? nil : control &+ 1
            @stack[first + 1] = value
            offset = 2
            while offset < ins.c
              @stack[first + offset] = nil
              offset += 1
            end
          else
            @stack[first] = iterator
            @stack[first + 1] = state
            @stack[first + 2] = @stack[index + 2]
            do_call(first, 2, ins.c, ins.b)
          end
        in .tforloop?
          index = base + ins.b
          value = @stack[index + 3]
          unless value.nil?
            @stack[index + 2] = value
            jump
          end
        in .setlist?
          index = base + ins.a
          table = @stack[index].as(Table)
          count = ins.b == 0 ? @top - index - 1 : ins.b
          offset = 1
          while offset <= count
            table.set_int((ins.c + offset).to_i64, @stack[index + offset])
            offset += 1
          end
        in .closure?
          child = proto.protos.unsafe_fetch(ins.b)
          specs = child.upvals
          @budget.charge(48 + 8 * specs.size)
          upvals = Array(Cell).new(specs.size)
          specs.each do |spec|
            upvals << (spec.from_cell ? @cells[frame.cell_base + spec.index] : cl.upvals.unsafe_fetch(spec.index))
          end
          @stack[base + ins.a] = Closure.new(child, upvals)
        in .vararg?
          index = base + ins.a
          varargs = frame.varargs
          available = varargs ? varargs.size : 0
          if ins.b == 0
            burn(available.to_i64 >> 4) if available > 64
            reserve(index + available + 1)
            offset = 0
            while offset < available
              @stack[index + offset] = varargs.not_nil!.unsafe_fetch(offset)
              offset += 1
            end
            @top = index + available
          else
            wanted = ins.b - 1
            offset = 0
            while offset < wanted
              @stack[index + offset] = offset < available ? varargs.not_nil!.unsafe_fetch(offset) : nil
              offset += 1
            end
          end
        end
      end
    end
  end
end
