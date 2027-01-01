module Lua
  # Compiles a syntax tree to bytecode, one instance per function.
  #
  # Locals live in registers. A local captured by a closure lives in a cell
  # instead (a slot of the frame's cell area), created afresh each time its
  # declaration runs, so nothing has to be closed when a scope ends.
  class Compiler
    include AST

    MAX_REGS       =  250
    SETLIST_BATCH  =   50
    MAX_TABLE_HINT = 4096

    private record Label, pc : Int32, nactive : Int32, line : Int32
    private record PendingGoto, name : String, pc : Int32, line : Int32, nactive : Int32
    # How an assignment target is stored: 1 = global (upvalue a, key constant k),
    # 2 = field (table a, key constant k), 3 = indexed (table a, key RK k).
    private record Target, mode : Int32, a : Int32, k : Int32

    private class Scope
      getter nactive : Int32
      getter nactreg : Int32
      getter freecell : Int32
      getter breaks : Array(Int32)?
      getter labels = {} of String => Label
      getter gotos = [] of PendingGoto

      def initialize(@nactive, @nactreg, @freecell, @breaks)
      end
    end

    ARITH = {
      BinOp::Add => Op::ADD, BinOp::Sub => Op::SUB, BinOp::Mul => Op::MUL, BinOp::Div => Op::DIV,
      BinOp::Mod => Op::MOD, BinOp::Pow => Op::POW, BinOp::IDiv => Op::IDIV, BinOp::BAnd => Op::BAND,
      BinOp::BOr => Op::BOR, BinOp::BXor => Op::BXOR, BinOp::Shl => Op::SHL, BinOp::Shr => Op::SHR,
    }

    # Compiles a chunk. `name` follows Lua's convention ("@file", "=name" or the source itself).
    def self.compile(source : String, name : String) : Prototype
      chunk = Lua.chunk_id(name)
      func = Parser.new(source, chunk).parse
      new(func, chunk).generate
    end

    def initialize(@func : FuncDef, @chunk : String)
      @code = [] of Ins
      @lines = [] of Int32
      @consts = [] of Value
      @kint = {} of Int64 => Int32
      @kfloat = {} of UInt64 => Int32
      @kstr = {} of String => Int32
      @kfixed = StaticArray(Int32, 3).new(-1)
      @protos = [] of Prototype
      @locals = [] of LocalInfo
      @active = [] of LocalVar
      @active_info = [] of LocalInfo
      @scopes = [] of Scope
      @freereg = 0
      @maxreg = 0
      @nactreg = 0
      @freecell = 0
      @maxcell = 0
      @line = @func.line
    end

    def generate : Prototype
      open_scope
      @func.params.each do |var|
        reg = alloc_reg
        declare(var, reg)
      end
      @nactreg = @freereg
      statements(@func.body, true)
      @line = @func.last_line
      emit(Op::RETURN, 0, 1)
      close_scope
      upvals = @func.upvals.map do |desc|
        if local = desc.local
          UpvalSpec.new(desc.name, true, local.cell)
        else
          UpvalSpec.new(desc.name, false, desc.index)
        end
      end
      Prototype.new(@code, @lines, @consts, @protos, upvals, @locals, @func.params.size, @func.vararg?,
        @maxreg + 2, @maxcell, @chunk, @func.name, @func.line)
    end

    # --- emitting ------------------------------------------------------------------

    private def error(message : String, line : Int32 = @line) : NoReturn
      raise SyntaxError.new("#{@chunk}:#{line}: #{message}")
    end

    private def emit(op : Op, a : Int32 = 0, b : Int32 = 0, c : Int32 = 0) : Int32
      @code << Ins.new(op, a, b, c)
      @lines << @line
      @code.size - 1
    end

    private def here : Int32
      @code.size
    end

    private def patch(pc : Int32, target : Int32) : Nil
      ins = @code[pc]
      @code[pc] = Ins.new(ins.op, target, ins.b, ins.c)
    end

    private def patch(pcs : Array(Int32), target : Int32) : Nil
      pcs.each { |pc| patch(pc, target) }
    end

    private def alloc_reg(count : Int32 = 1) : Int32
      reg = @freereg
      @freereg += count
      if @freereg > @maxreg
        error("function or expression needs too many registers") if @freereg > MAX_REGS
        @maxreg = @freereg
      end
      reg
    end

    private def alloc_cell : Int32
      cell = @freecell
      @freecell += 1
      @maxcell = @freecell if @freecell > @maxcell
      cell
    end

    private def const_index(value : Value) : Int32
      case value
      in Int64
        @kint[value] ||= add_const(value)
      in Float64
        @kfloat[value.unsafe_as(UInt64)] ||= add_const(value)
      in String
        @kstr[value] ||= add_const(value)
      in Nil
        fixed_const(0, value)
      in Bool
        fixed_const(value ? 1 : 2, value)
      in Table, Function
        raise "not a constant"
      end
    end

    private def fixed_const(slot : Int32, value : Value) : Int32
      @kfixed[slot] = add_const(value) if @kfixed[slot] < 0
      @kfixed[slot]
    end

    private def add_const(value : Value) : Int32
      @consts << value
      @consts.size - 1
    end

    private def load_const(dst : Int32, value : Value) : Nil
      case value
      when Nil  then emit(Op::LOADNIL, dst, 1)
      when Bool then emit(Op::LOADBOOL, dst, value ? 1 : 0)
      else           emit(Op::LOADK, dst, const_index(value))
      end
    end

    # --- scopes --------------------------------------------------------------------

    private def open_scope(loop : Bool = false) : Scope
      scope = Scope.new(@active.size, @nactreg, @freecell, loop ? [] of Int32 : nil)
      @scopes << scope
      scope
    end

    private def close_scope : Nil
      scope = @scopes.pop
      unless scope.gotos.empty?
        parent = @scopes.last?
        scope.gotos.each do |pending|
          unless parent
            error("no visible label '#{pending.name}' for <goto> at line #{pending.line}", pending.line)
          end
          parent.gotos << pending.copy_with(nactive: Math.min(pending.nactive, scope.nactive))
        end
      end
      (scope.nactive...@active.size).each { |index| @active_info[index].end_pc = here }
      @active.truncate(0, scope.nactive)
      @active_info.truncate(0, scope.nactive)
      @nactreg = scope.nactreg
      @freereg = scope.nactreg
      @freecell = scope.freecell
    end

    # Makes `var` a local whose value is in `reg`: moves it into a fresh cell when it is captured.
    private def declare(var : LocalVar, reg : Int32) : Nil
      if var.captured?
        var.cell = alloc_cell
        emit(Op::NEWCELL, var.cell, reg)
        info = LocalInfo.new(var.name, true, var.cell, here)
      else
        var.reg = reg
        info = LocalInfo.new(var.name, false, reg, here)
      end
      @active << var
      @active_info << info
      @locals << info
    end

    # --- statements ----------------------------------------------------------------

    # `ends_block` says the end of the list is the end of a scope, which lets a
    # label there be jumped to from before later local declarations.
    private def statements(stmts : Array(Stmt), ends_block : Bool) : Nil
      stmts.each_with_index do |stmt, index|
        @line = stmt.line
        case stmt
        when LabelStmt
          last = ends_block && (index + 1...stmts.size).all? { |rest| stmts[rest].is_a?(LabelStmt) }
          label(stmt, last)
        else
          statement(stmt)
        end
        @freereg = @nactreg
      end
    end

    private def block(stmts : Array(Stmt)) : Nil
      open_scope
      statements(stmts, true)
      close_scope
    end

    private def statement(stmt : Stmt) : Nil
      case stmt
      when LocalStmt     then local_stmt(stmt)
      when AssignStmt    then assign_stmt(stmt)
      when CallStmt      then call(stmt.call, 0)
      when DoStmt        then block(stmt.body)
      when WhileStmt     then while_stmt(stmt)
      when RepeatStmt    then repeat_stmt(stmt)
      when IfStmt        then if_stmt(stmt)
      when NumForStmt    then num_for(stmt)
      when GenForStmt    then gen_for(stmt)
      when LocalFuncStmt then local_function(stmt)
      when ReturnStmt    then return_stmt(stmt)
      when BreakStmt
        scope = @scopes.reverse_each.find(&.breaks)
        error("break outside loop at line #{stmt.line}") unless scope
        scope.breaks.not_nil! << emit(Op::JMP)
      when GotoStmt then goto_stmt(stmt)
      else               raise "unknown statement"
      end
    end

    private def label(stmt : LabelStmt, last : Bool) : Nil
      @scopes.each do |scope|
        if existing = scope.labels[stmt.name]?
          error("label '#{stmt.name}' already defined on line #{existing.line}")
        end
      end
      scope = @scopes.last
      label = Label.new(here, last ? scope.nactive : @active.size, stmt.line)
      scope.labels[stmt.name] = label
      scope.gotos.reject! do |pending|
        next false unless pending.name == stmt.name
        if pending.nactive < label.nactive
          name = @active[pending.nactive].name
          error("<goto #{stmt.name}> at line #{pending.line} jumps into the scope of local '#{name}'")
        end
        patch(pending.pc, label.pc)
        true
      end
    end

    private def goto_stmt(stmt : GotoStmt) : Nil
      @scopes.reverse_each do |scope|
        if label = scope.labels[stmt.label]?
          emit(Op::JMP, label.pc)
          return
        end
      end
      @scopes.last.gotos << PendingGoto.new(stmt.label, emit(Op::JMP), stmt.line, @active.size)
    end

    private def local_stmt(stmt : LocalStmt) : Nil
      vars = stmt.vars
      base = explist(stmt.exprs, vars.size)
      if vars.none?(&.captured?)
        vars.each_with_index { |var, index| declare(var, base + index) }
      else
        @freereg = base
        vars.each_with_index do |var, index|
          if var.captured?
            declare(var, base + index)
          else
            reg = alloc_reg
            emit(Op::MOVE, reg, base + index) unless reg == base + index
            declare(var, reg)
          end
        end
      end
      @nactreg = @freereg
    end

    private def local_function(stmt : LocalFuncStmt) : Nil
      var = stmt.var
      if var.captured?
        var.cell = alloc_cell
        emit(Op::NEWCELL, var.cell, -1)
        info = LocalInfo.new(var.name, true, var.cell, here)
        @active << var
        @active_info << info
        @locals << info
        reg = alloc_reg
        expr(stmt.func, reg)
        emit(Op::SETCELL, var.cell, reg)
      else
        reg = alloc_reg
        declare(var, reg)
        @nactreg = @freereg
        expr(stmt.func, reg)
      end
    end

    private def target(expr : Expr, copy : Bool) : Target
      return Target.new(0, 0, 0) unless expr.is_a?(Index)
      obj = expr.obj
      key = expr.key
      key_string = key.is_a?(Const) && key.value.is_a?(String)
      if obj.is_a?(UpvalRef) && key.is_a?(Const) && key_string
        return Target.new(1, obj.index, const_index(key.value))
      end
      if copy
        table = alloc_reg
        expr(obj, table)
      else
        table = anyreg(obj)
      end
      if key.is_a?(Const) && key_string
        Target.new(2, table, const_index(key.value))
      elsif key.is_a?(Const) || !copy
        Target.new(3, table, rk(key))
      else
        reg = alloc_reg
        expr(key, reg)
        Target.new(3, table, reg)
      end
    end

    private def store(expr : Expr, target : Target, value : Int32) : Nil
      @line = expr.line if expr.line > 0
      case expr
      when LocalRef
        var = expr.var
        if var.captured?
          emit(Op::SETCELL, var.cell, value)
        elsif value < 0
          emit(Op::LOADK, var.reg, ~value)
        elsif value != var.reg
          emit(Op::MOVE, var.reg, value)
        end
      when UpvalRef
        emit(Op::SETUPVAL, expr.index, value)
      else
        case target.mode
        when 1 then emit(Op::SETTABUP, target.a, target.k, value)
        when 2 then emit(Op::SETFIELD, target.a, target.k, value)
        else        emit(Op::SETTABLE, target.a, target.k, value)
        end
      end
    end

    private def assign_stmt(stmt : AssignStmt) : Nil
      targets = stmt.targets
      exprs = stmt.exprs
      if targets.size == 1 && exprs.size == 1
        single = targets[0]
        if single.is_a?(LocalRef) && !single.var.captured?
          expr(exprs[0], single.var.reg)
        else
          prepared = target(single, false)
          store(single, prepared, rk(exprs[0]))
        end
        return
      end
      prepared = targets.map { |expr| target(expr, true) }
      base = explist(exprs, targets.size)
      (targets.size - 1).downto(0) do |index|
        store(targets[index], prepared[index], base + index)
      end
    end

    private def while_stmt(stmt : WhileStmt) : Nil
      scope = open_scope(loop: true)
      top = here
      exits = jump_if(stmt.cond, false)
      @freereg = @nactreg
      statements(stmt.body, true)
      @line = stmt.line
      emit(Op::JMP, top)
      patch(exits, here)
      patch(scope.breaks.not_nil!, here)
      close_scope
    end

    private def repeat_stmt(stmt : RepeatStmt) : Nil
      scope = open_scope(loop: true)
      top = here
      statements(stmt.body, false)
      @line = stmt.cond.line if stmt.cond.line > 0
      patch(jump_if(stmt.cond, false), top)
      patch(scope.breaks.not_nil!, here)
      close_scope
    end

    private def if_stmt(stmt : IfStmt) : Nil
      exits = [] of Int32
      clauses = stmt.clauses
      clauses.each_with_index do |(cond, body), index|
        @line = cond.line if cond.line > 0
        skip = jump_if(cond, false)
        @freereg = @nactreg
        block(body)
        exits << emit(Op::JMP) if index < clauses.size - 1 || stmt.else_body
        patch(skip, here)
      end
      if body = stmt.else_body
        block(body)
      end
      patch(exits, here)
    end

    private def num_for(stmt : NumForStmt) : Nil
      scope = open_scope(loop: true)
      base = alloc_reg(3)
      expr(stmt.start, base)
      expr(stmt.limit, base + 1)
      if step = stmt.step
        expr(step, base + 2)
      else
        load_const(base + 2, 1_i64)
      end
      var_reg = alloc_reg
      @nactreg = @freereg
      @line = stmt.line
      prep = emit(Op::FORPREP, 0, base)
      top = here
      declare(stmt.var, var_reg)
      statements(stmt.body, true)
      @line = stmt.line
      emit(Op::FORLOOP, top, base)
      patch(prep, here)
      patch(scope.breaks.not_nil!, here)
      close_scope
    end

    private def gen_for(stmt : GenForStmt) : Nil
      scope = open_scope(loop: true)
      base = explist(stmt.exprs, 3)
      count = stmt.vars.size
      first = alloc_reg(count)
      # The iterator call uses three registers from `first` on, whatever `count` is.
      if count < 3
        alloc_reg(3 - count)
        @freereg = first + count
      end
      @nactreg = @freereg
      @line = stmt.line
      enter = emit(Op::JMP)
      top = here
      stmt.vars.each_with_index { |var, index| declare(var, first + index) }
      statements(stmt.body, true)
      patch(enter, here)
      @line = stmt.line
      emit(Op::TFORCALL, 0, base, count)
      emit(Op::TFORLOOP, top, base)
      patch(scope.breaks.not_nil!, here)
      close_scope
    end

    private def return_stmt(stmt : ReturnStmt) : Nil
      exprs = stmt.exprs
      if exprs.empty?
        emit(Op::RETURN, 0, 1)
      elsif exprs.size == 1
        only = exprs[0]
        case only
        when Call, MethodCall
          base = call(only, -1)
          last = @code[-1]
          @code[-1] = Ins.new(Op::TAILCALL, last.a, last.b)
          emit(Op::RETURN, base, 0)
        when Vararg
          reg = alloc_reg
          emit(Op::VARARG, reg, 0)
          emit(Op::RETURN, reg, 0)
        else
          reg = anyreg(only)
          @line = stmt.line
          emit(Op::RETURN, reg, 2)
        end
      else
        base = @freereg
        open = false
        exprs.each_with_index do |expr, index|
          if index == exprs.size - 1 && multi?(expr)
            multi(expr, -1)
            open = true
          else
            expr(expr, alloc_reg)
          end
        end
        @line = stmt.line
        emit(Op::RETURN, base, open ? 0 : exprs.size + 1)
      end
    end

    # --- expressions ---------------------------------------------------------------

    private def multi?(expr : Expr) : Bool
      expr.is_a?(Call) || expr.is_a?(MethodCall) || expr.is_a?(Vararg)
    end

    # Evaluates a call or `...` so its values start at the first free register.
    # `want` is the number of values, or -1 for all of them (up to top).
    private def multi(expr : Expr, want : Int32) : Nil
      if expr.is_a?(Vararg)
        @line = expr.line if expr.line > 0
        emit(Op::VARARG, alloc_reg, want + 1)
      else
        call(expr, want)
      end
    end

    # Evaluates a list of expressions into `want` consecutive registers.
    private def explist(exprs : Array(Expr), want : Int32) : Int32
      base = @freereg
      filled = 0
      exprs.each_with_index do |expr, index|
        if index >= want
          mark = @freereg
          multi?(expr) && !expr.is_a?(Vararg) ? call(expr, 0) : expr(expr, alloc_reg)
          @freereg = mark
        elsif index == exprs.size - 1 && multi?(expr) && want - index > 1
          multi(expr, want - index)
          filled = want
        else
          expr(expr, alloc_reg)
          filled = index + 1
        end
      end
      @freereg = base
      alloc_reg(want)
      emit(Op::LOADNIL, base + filled, want - filled) if filled < want
      base
    end

    # Evaluates `expr` into register `dst`.
    private def expr(expr : Expr, dst : Int32) : Nil
      mark = @freereg
      @line = expr.line if expr.line > 0
      case expr
      when Const
        load_const(dst, expr.value)
      when LocalRef
        var = expr.var
        if var.captured?
          emit(Op::GETCELL, dst, var.cell)
        elsif var.reg != dst
          emit(Op::MOVE, dst, var.reg)
        end
      when UpvalRef
        emit(Op::GETUPVAL, dst, expr.index)
      when Index
        index_expr(expr, dst)
      when Call, MethodCall
        base = call(expr, 1)
        emit(Op::MOVE, dst, base) unless base == dst
      when Vararg
        emit(Op::VARARG, dst, 2)
      when FuncExpr
        child = Compiler.new(expr.func, @chunk).generate
        @protos << child
        @line = expr.line
        emit(Op::CLOSURE, dst, @protos.size - 1)
      when Paren
        expr(expr.inner, dst)
      when Binop
        if expr.op.concat?
          concat(expr, dst)
        elsif expr.op.comparison?
          bool_value(expr, dst)
        else
          b = rk(expr.left)
          c = rk(expr.right)
          @line = expr.line
          emit(ARITH[expr.op], dst, b, c)
        end
      when Unop
        reg = anyreg(expr.operand)
        @line = expr.line
        op = case expr.op
             in .neg?   then Op::UNM
             in .b_not? then Op::BNOT
             in .not?   then Op::NOT
             in .len?   then Op::LEN
             end
        emit(op, dst, reg)
      when Logical
        logical(expr, dst)
      when TableCons
        table(expr, dst)
      else
        raise "unknown expression"
      end
      @freereg = mark
    end

    # A register holding the value of `expr`: the local's own register when it is
    # one, otherwise a new temporary.
    private def anyreg(expr : Expr) : Int32
      case expr
      when LocalRef
        return expr.var.reg unless expr.var.captured?
      when Call, MethodCall
        return call(expr, 1)
      end
      reg = alloc_reg
      expr(expr, reg)
      reg
    end

    private def rk(expr : Expr) : Int32
      expr.is_a?(Const) ? ~const_index(expr.value) : anyreg(expr)
    end

    private def index_expr(expr : Index, dst : Int32) : Nil
      obj = expr.obj
      key = expr.key
      key_string = key.is_a?(Const) && key.value.is_a?(String)
      if obj.is_a?(UpvalRef) && key.is_a?(Const) && key_string
        emit(Op::GETTABUP, dst, obj.index, const_index(key.value))
        return
      end
      table = anyreg(obj)
      if key.is_a?(Const) && key_string
        @line = expr.line
        emit(Op::GETFIELD, dst, table, const_index(key.value))
      else
        k = rk(key)
        @line = expr.line
        emit(Op::GETTABLE, dst, table, k)
      end
    end

    # Emits the call and returns the register its results start at.
    private def call(expr : Expr, want : Int32) : Int32
      base = @freereg
      case expr
      when Call
        alloc_reg
        expr(expr.fn, base)
        args = expr.args
      when MethodCall
        alloc_reg(2)
        obj = anyreg(expr.obj)
        @line = expr.line
        emit(Op::SELF, base, obj, const_index(expr.name))
        @freereg = base + 2
        args = expr.args
      else
        raise "not a call"
      end
      open = false
      args.each_with_index do |arg, index|
        if index == args.size - 1 && multi?(arg)
          multi(arg, -1)
          open = true
        else
          expr(arg, alloc_reg)
        end
      end
      count = @freereg - base - 1
      @line = expr.line
      emit(Op::CALL, base, open ? 0 : count + 1, want + 1)
      @freereg = base
      alloc_reg(want > 1 ? want : 1)
      base
    end

    private def concat(expr : Binop, dst : Int32) : Nil
      operands = [] of Expr
      node = expr.as(Expr)
      while node.is_a?(Binop) && node.op.concat?
        operands << node.left
        node = node.right
      end
      operands << node
      first = @freereg
      operands.each { |operand| expr(operand, alloc_reg) }
      @line = expr.line
      emit(Op::CONCAT, dst, first, first + operands.size - 1)
    end

    private def comparison_like?(expr : Expr) : Bool
      (expr.is_a?(Binop) && expr.op.comparison?) || (expr.is_a?(Unop) && expr.op.not?)
    end

    private def bool_value(expr : Expr, dst : Int32) : Nil
      exits = jump_if(expr, false)
      emit(Op::LOADBOOL, dst, 1)
      skip = emit(Op::JMP)
      patch(exits, here)
      emit(Op::LOADBOOL, dst, 0)
      patch(skip, here)
    end

    private def logical(expr : Logical, dst : Int32) : Nil
      left = expr.left
      same = left.is_a?(LocalRef) && !left.var.captured? && left.var.reg == dst
      # Writing into a live local before the right operand is read would lose its value.
      if dst < @nactreg && !same
        temp = alloc_reg
        logical_into(expr, temp)
        emit(Op::MOVE, dst, temp)
      else
        logical_into(expr, dst)
      end
    end

    private def logical_into(expr : Logical, dst : Int32) : Nil
      left = expr.left
      if expr.and? && comparison_like?(left)
        exits = jump_if(left, false)
        expr(expr.right, dst)
        skip = emit(Op::JMP)
        patch(exits, here)
        emit(Op::LOADBOOL, dst, 0)
        patch(skip, here)
      else
        if left.is_a?(Logical)
          logical_into(left, dst)
        else
          expr(left, dst)
        end
        skip = emit(expr.and? ? Op::JMPIFNOT : Op::JMPIF, 0, dst)
        expr(expr.right, dst)
        patch(skip, here)
      end
    end

    # Emits code that jumps when the truth of `expr` equals `cond` and falls through
    # otherwise. Returns the jumps to patch.
    private def jump_if(expr : Expr, cond : Bool) : Array(Int32)
      mark = @freereg
      jumps = case expr
              when Const
                value = expr.value
                truth = !(value.nil? || value == false)
                truth == cond ? [emit(Op::JMP)] : [] of Int32
              when Logical
                if expr.and? == cond
                  # (a and b) is true / (a or b) is false: both operands decide.
                  skip = jump_if(expr.left, !cond)
                  result = jump_if(expr.right, cond)
                  patch(skip, here)
                  result
                else
                  jump_if(expr.left, cond) + jump_if(expr.right, cond)
                end
              when Unop
                if expr.op.not?
                  jump_if(expr.operand, !cond)
                else
                  [emit(cond ? Op::JMPIF : Op::JMPIFNOT, 0, anyreg(expr))]
                end
              when Binop
                if expr.op.comparison?
                  b = rk(expr.left)
                  c = rk(expr.right)
                  @line = expr.line
                  op = case expr.op
                       when .eq? then cond ? Op::JEQ : Op::JNE
                       when .ne? then cond ? Op::JNE : Op::JEQ
                       when .lt? then cond ? Op::JLT : Op::JNLT
                       when .le? then cond ? Op::JLE : Op::JNLE
                       when .gt?
                         b, c = c, b
                         cond ? Op::JLT : Op::JNLT
                       else
                         b, c = c, b
                         cond ? Op::JLE : Op::JNLE
                       end
                  [emit(op, 0, b, c)]
                else
                  [emit(cond ? Op::JMPIF : Op::JMPIFNOT, 0, anyreg(expr))]
                end
              else
                [emit(cond ? Op::JMPIF : Op::JMPIFNOT, 0, anyreg(expr))]
              end
      @freereg = mark
      jumps
    end

    private def table(expr : TableCons, dst : Int32) : Nil
      items = expr.items
      table = dst == @freereg - 1 && dst >= @nactreg ? dst : alloc_reg
      positional = items.count { |item| item.key.nil? }
      emit(Op::NEWTABLE, table, Math.min(positional, MAX_TABLE_HINT), Math.min(items.size - positional, MAX_TABLE_HINT))
      pending = 0
      flushed = 0
      items.each_with_index do |item, index|
        value = item.value
        if key = item.key
          mark = @freereg
          if key.is_a?(Const) && key.value.is_a?(String)
            v = rk(value)
            @line = key.line if key.line > 0
            emit(Op::SETFIELD, table, const_index(key.value), v)
          else
            k = rk(key)
            v = rk(value)
            @line = key.line if key.line > 0
            emit(Op::SETTABLE, table, k, v)
          end
          @freereg = mark
        elsif index == items.size - 1 && multi?(value)
          multi(value, -1)
          emit(Op::SETLIST, table, 0, flushed)
          pending = 0
          @freereg = table + 1
        else
          expr(value, alloc_reg)
          pending += 1
          if pending == SETLIST_BATCH
            emit(Op::SETLIST, table, pending, flushed)
            flushed += pending
            pending = 0
            @freereg = table + 1
          end
        end
      end
      emit(Op::SETLIST, table, pending, flushed) if pending > 0
      @freereg = table + 1
      emit(Op::MOVE, dst, table) unless table == dst
    end
  end
end
