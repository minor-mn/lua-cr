module Lua
  # A Lua table: an array part for the keys 1..n and an insertion-ordered hash
  # part for everything else. All methods here are raw (no metamethods).
  class Table
    include Enumerable({Value, Value})

    getter metatable : Table?
    getter? frozen : Bool = false
    # True while plain assignment is enough: no metatable and not frozen.
    getter? plain : Bool = true

    @arr : Array(Value)
    @hk : Pointer(Value) = Pointer(Value).null
    @hv : Pointer(Value) = Pointer(Value).null
    @hh : Pointer(UInt64) = Pointer(UInt64).null
    @index : Pointer(Int32) = Pointer(Int32).null
    @imask : UInt64 = 0_u64
    @hcap : Int32 = 0
    @hcount : Int32 = 0 # entries in use, including those whose value is nil
    @hlive : Int32 = 0  # entries with a value
    @hints : Int32 = 0  # live entries with an integer key
    @acap : Int32       # array slots already charged to the budget
    @budget : Budget

    ENTRY_BYTES = 48_i64
    SLOT_BYTES  = 16_i64
    BASE_BYTES  = 64_i64

    # Seeds the hashes of non-string keys, so a script cannot prepare keys that
    # all collide. Traversal order does not depend on hashes, so scripts still
    # behave the same in every process.
    SEED = Random::Secure.rand(UInt64)

    def initialize(@budget : Budget = Budget::UNLIMITED, narr : Int32 = 0, nhash : Int32 = 0)
      @budget.charge(BASE_BYTES + narr.to_i64 * SLOT_BYTES)
      @arr = Array(Value).new(narr)
      @acap = narr
      rebuild(nhash) if nhash > 0
    end

    # A writable table with the same entries, in the same order, and the same
    # metatable, charged to `budget`. Values are not copied: an entry that
    # refers to this table still refers to this table.
    def copy(budget : Budget) : Table
      table = Table.new
      table.restore(self, budget)
      table
    end

    # Makes this table equal to `other` (entries, order, metatable), charging
    # its size to `budget`. Buffers of the same size are reused, so restoring a
    # table that did not grow allocates nothing; larger ones are let go.
    def restore(other : Table, budget : Budget) : Nil
      @budget = budget
      size = other.@arr.size
      capacity = other.@hcap
      budget.charge(BASE_BYTES + size.to_i64 * SLOT_BYTES + capacity.to_i64 * ENTRY_BYTES)
      if @acap == size
        @arr.clear
      else
        @arr = Array(Value).new(size)
        @acap = size
      end
      @arr.concat(other.@arr)
      count = other.@hcount
      isize = capacity == 0 ? 0 : (other.@imask + 1).to_i32
      if @hcap != capacity
        @hk = Pointer(Value).malloc(capacity)
        @hv = Pointer(Value).malloc(capacity)
        @hh = Pointer(UInt64).malloc(capacity)
        @index = Pointer(Int32).malloc(isize)
        @hcap = capacity
      elsif @hcount > count
        (@hk + count).clear(@hcount - count)
        (@hv + count).clear(@hcount - count)
      end
      @hk.copy_from(other.@hk, count)
      @hv.copy_from(other.@hv, count)
      @hh.copy_from(other.@hh, count)
      @index.copy_from(other.@index, isize)
      @imask = other.@imask
      @hcount = count
      @hlive = other.@hlive
      @hints = other.@hints
      self.metatable = other.metatable
    end

    def metatable=(table : Table?) : Table?
      @metatable = table
      @plain = table.nil? && !@frozen
      table
    end

    # Makes every later write fail, including `rawset`.
    def freeze : self
      @frozen = true
      @plain = false
      self
    end

    @[AlwaysInline]
    def self.mix(x : UInt64) : UInt64
      x = x &+ SEED
      x = (x ^ (x >> 30)) &* 0xBF58476D1CE4E5B9_u64
      x = (x ^ (x >> 27)) &* 0x94D049BB133111EB_u64
      x ^ (x >> 31)
    end

    @[AlwaysInline]
    def self.hash_int(i : Int64) : UInt64
      mix(i.to_u64!)
    end

    def self.hash_of(key : Value) : UInt64
      case key
      when String   then key.hash
      when Int64    then hash_int(key)
      when Float64  then mix(key.unsafe_as(UInt64) &+ 1)
      when Bool     then key ? 3_u64 : 5_u64
      when Table    then mix(key.object_id)
      when Function then mix(key.object_id)
      else               0_u64
      end
    end

    # Keys here are already normalized: a float never equals an integer.
    def self.key_eq(a : Value, b : Value) : Bool
      case a
      when String   then b.is_a?(String) && (a.same?(b) || a == b)
      when Int64    then b.is_a?(Int64) && a == b
      when Float64  then b.is_a?(Float64) && a == b
      when Bool     then b.is_a?(Bool) && a == b
      when Table    then b.is_a?(Table) && a.same?(b)
      when Function then b.is_a?(Function) && a.same?(b)
      else               false
      end
    end

    private def find(key : Value, hash : UInt64) : Int32
      return -1 if @hcount == 0
      pos = hash & @imask
      loop do
        e = @index[pos]
        return -1 if e == 0
        e -= 1
        return e if @hh[e] == hash && Table.key_eq(@hk[e], key)
        pos = (pos &+ 1) & @imask
      end
    end

    private def find_str(key : String, hash : UInt64) : Int32
      return -1 if @hcount == 0
      pos = hash & @imask
      loop do
        e = @index[pos]
        return -1 if e == 0
        e -= 1
        if @hh[e] == hash
          k = @hk[e]
          return e if k.is_a?(String) && (k.same?(key) || k == key)
        end
        pos = (pos &+ 1) & @imask
      end
    end

    private def find_int(key : Int64, hash : UInt64) : Int32
      return -1 if @hcount == 0
      pos = hash & @imask
      loop do
        e = @index[pos]
        return -1 if e == 0
        e -= 1
        if @hh[e] == hash
          k = @hk[e]
          return e if k.is_a?(Int64) && k == key
        end
        pos = (pos &+ 1) & @imask
      end
    end

    # Drops the entries without a value, keeping the buffers.
    private def compact : Nil
      count = 0
      @hcount.times do |i|
        value = @hv[i]
        next if value.nil?
        if count != i
          @hk[count] = @hk[i]
          @hv[count] = value
          @hh[count] = @hh[i]
        end
        count += 1
      end
      (@hk + count).clear(@hcount - count)
      (@hv + count).clear(@hcount - count)
      @index.clear(@imask + 1)
      count.times do |i|
        pos = @hh[i] & @imask
        while @index[pos] != 0
          pos = (pos &+ 1) & @imask
        end
        @index[pos] = i + 1
      end
      @hcount = count
      @hlive = count
    end

    private def rebuild(capacity : Int32) : Nil
      return compact if capacity == @hcap
      @budget.charge((capacity - @hcap).to_i64 * ENTRY_BYTES)
      keys = Pointer(Value).malloc(capacity)
      values = Pointer(Value).malloc(capacity)
      hashes = Pointer(UInt64).malloc(capacity)
      isize = 8
      while isize < capacity * 2
        isize *= 2
      end
      index = Pointer(Int32).malloc(isize)
      mask = (isize - 1).to_u64
      count = 0
      @hcount.times do |i|
        value = @hv[i]
        next if value.nil?
        keys[count] = @hk[i]
        values[count] = value
        hash = @hh[i]
        hashes[count] = hash
        pos = hash & mask
        while index[pos] != 0
          pos = (pos &+ 1) & mask
        end
        count += 1
        index[pos] = count
      end
      @hk = keys
      @hv = values
      @hh = hashes
      @index = index
      @imask = mask
      @hcap = capacity
      @hcount = count
      @hlive = count
    end

    private def hash_set(key : Value, hash : UInt64, value : Value) : Nil
      e = find(key, hash)
      if e >= 0
        if @hv[e].nil?
          return if value.nil?
          @hlive += 1
          @hints += 1 if key.is_a?(Int64)
        elsif value.nil?
          @hlive -= 1
          @hints -= 1 if key.is_a?(Int64)
        end
        @hv[e] = value
        return
      end
      return if value.nil?
      if @hcount == @hcap
        rebuild(@hlive >= @hcap // 2 ? Math.max(4, @hcap * 2) : @hcap)
      end
      e = @hcount
      @hcount += 1
      @hk[e] = key
      @hv[e] = value
      @hh[e] = hash
      @hlive += 1
      @hints += 1 if key.is_a?(Int64)
      pos = hash & @imask
      while @index[pos] != 0
        pos = (pos &+ 1) & @imask
      end
      @index[pos] = e + 1
    end

    # --- reading -------------------------------------------------------------------

    def get(key : Value) : Value
      case key
      when Int64  then get_int(key)
      when String then get_str(key, key.hash)
      when Nil    then nil
      when Float64
        if i = Num.float_to_int?(key)
          get_int(i)
        elsif @hcount == 0 || key.nan?
          nil
        else
          e = find(key, Table.hash_of(key))
          e >= 0 ? @hv[e] : nil
        end
      else
        return nil if @hcount == 0
        e = find(key, Table.hash_of(key))
        e >= 0 ? @hv[e] : nil
      end
    end

    @[AlwaysInline]
    def get_int(i : Int64) : Value
      if i > 0 && i <= @arr.size
        @arr.unsafe_fetch(i - 1)
      elsif @hcount == 0
        nil
      else
        e = find_int(i, Table.hash_int(i))
        e >= 0 ? @hv[e] : nil
      end
    end

    @[AlwaysInline]
    def get_str(key : String, hash : UInt64) : Value
      return nil if @hcount == 0
      e = find_str(key, hash)
      e >= 0 ? @hv[e] : nil
    end

    def get_str(key : String) : Value
      get_str(key, key.hash)
    end

    def [](key : Value) : Value
      get(key)
    end

    def [](key : Int32) : Value
      get_int(key.to_i64)
    end

    # The border `#t`: the array part never ends with nil, and the key after it
    # is never kept in the hash part.
    def length : Int64
      @arr.size.to_i64
    end

    # --- writing -------------------------------------------------------------------

    def set(key : Value, value : Value) : Nil
      case key
      when Int64  then set_int(key, value)
      when String then set_str(key, key.hash, value)
      when Nil    then raise ScriptError.new("table index is nil")
      when Float64
        if i = Num.float_to_int?(key)
          set_int(i, value)
        elsif key.nan?
          raise ScriptError.new("table index is NaN")
        else
          check_writable
          hash_set(key, Table.hash_of(key), value)
        end
      else
        check_writable
        hash_set(key, Table.hash_of(key), value)
      end
    end

    private def check_writable : Nil
      raise ScriptError.new("Attempt to modify a readonly table") if @frozen
    end

    def set_int(i : Int64, value : Value) : Nil
      check_writable
      size = @arr.size
      if i > 0 && i <= size
        @arr.unsafe_put(i - 1, value)
        if value.nil? && i == size
          @arr.pop
          while !@arr.empty? && @arr.unsafe_fetch(@arr.size - 1).nil?
            @arr.pop
          end
        end
      elsif i == size.to_i64 + 1
        return if value.nil?
        array_push(value)
        migrate if @hints > 0
      else
        hash_set(i, Table.hash_int(i), value)
      end
    end

    # Appends to the array part. Only growth beyond the largest size so far is
    # charged, so pushing and popping the same slots costs nothing.
    @[AlwaysInline]
    private def array_push(value : Value) : Nil
      @arr.push(value)
      if @arr.size > @acap
        @acap = @arr.size
        @budget.charge(SLOT_BYTES)
      end
    end

    # Moves the keys that now continue the array part out of the hash part.
    private def migrate : Nil
      while @hints > 0
        key = @arr.size.to_i64 + 1
        e = find_int(key, Table.hash_int(key))
        break if e < 0
        value = @hv[e]
        break if value.nil?
        @hv[e] = nil
        @hlive -= 1
        @hints -= 1
        array_push(value)
      end
    end

    def set_str(key : String, hash : UInt64, value : Value) : Nil
      check_writable
      hash_set(key, hash, value)
    end

    def set_str(key : String, value : Value) : Nil
      set_str(key, key.hash, value)
    end

    def []=(key : Value, value : Value) : Value
      set(key, value)
      value
    end

    def []=(key : Int32, value : Value) : Value
      set_int(key.to_i64, value)
      value
    end

    # Appends to the array part (`t[#t + 1] = value`).
    def push(value : Value) : Nil
      set_int(@arr.size.to_i64 + 1, value)
    end

    # --- traversal -----------------------------------------------------------------

    # The entry after `key` (nil starts the traversal), or nil at the end.
    # Raises when `key` is not in the table.
    def next_entry(key : Value) : {Value, Value}?
      array_from = 0
      hash_from = 0
      if key.is_a?(Float64) && (converted = Num.float_to_int?(key))
        key = converted
      end
      if key.nil?
        # start
      elsif key.is_a?(Int64) && key > 0 && key <= @arr.size
        array_from = key.to_i32
      else
        e = find(key, Table.hash_of(key))
        if e >= 0
          hash_from = e + 1
        elsif !(key.is_a?(Int64) && key > 0)
          raise ScriptError.new("invalid key to 'next'")
        end
        # A positive integer that is not in the hash part was in the array part,
        # which has shrunk since (fields may be cleared during a traversal).
        array_from = @arr.size
      end
      while array_from < @arr.size
        value = @arr.unsafe_fetch(array_from)
        array_from += 1
        return {array_from.to_i64.as(Value), value} unless value.nil?
      end
      while hash_from < @hcount
        value = @hv[hash_from]
        return {@hk[hash_from], value} unless value.nil?
        hash_from += 1
      end
      nil
    end

    def each(& : {Value, Value} ->) : Nil
      @arr.each_with_index do |value, index|
        yield({(index + 1).to_i64.as(Value), value}) unless value.nil?
      end
      i = 0
      while i < @hcount
        value = @hv[i]
        yield({@hk[i], value}) unless value.nil?
        i += 1
      end
    end

    # Number of entries with a value.
    def entry_count : Int32
      @arr.count { |value| !value.nil? } + @hlive
    end

    # Direct access to the array part, for the library functions.
    def array_part : Array(Value)
      @arr
    end

    def has_hash_part? : Bool
      @hlive > 0
    end
  end
end
