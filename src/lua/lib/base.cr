module Lua
  # The sandboxed standard library. The library tables are built once, frozen
  # and shared by every VM; only the global table itself is per VM.
  module Lib
    MAX_UNPACK = 1_000_000

    def self.fn(table : Table, name : String, &block : Args -> Int32) : Native
      native = Native.new(name, block)
      table.set_str(name, native)
      native
    end

    # Gives a VM the global functions and the `string`, `table` and `math` tables.
    def self.install(vm : VM) : Nil
      globals = vm.globals
      BASE.each { |native| globals.set_str(native.name, native) }
      globals.set_str("_VERSION", "Lua 5.4")
      globals.set_str("_G", globals)
      globals.set_str("string", STRING)
      globals.set_str("table", TABLE)
      globals.set_str("math", MATH)
      vm.string_meta = STRING_META
    end

    NEXT = Native.new("next") do |a|
      table = a.table(1)
      a.vm.burn(1)
      # As in Lua, "invalid key to 'next'" carries no position.
      entry = table.next_entry(a[2])
      entry ? a.ret(entry[0], entry[1]) : a.ret(nil)
    end

    IPAIRS_ITER = Native.new("ipairs_iterator") do |a|
      index = a.int(2) &+ 1
      table = a[1]
      value = table.is_a?(Table) && table.metatable.nil? ? table.get_int(index) : a.vm.index(table, index)
      value.nil? ? a.ret(nil) : a.ret(index, value)
    end

    PCALL = Native.new("pcall") do |a|
      a.any(1)
      vm = a.vm
      state = vm.save
      begin
        count = vm.call_at(a.base, a.size - 1, -1)
        vm.reserve(a.base + count + 1)
        index = count
        vm.burn(count.to_i64 >> 4) if count > 64
        while index > 0
          vm.put(a.base + index, vm.slot(a.base + index - 1))
          index -= 1
        end
        vm.put(a.base, true)
        count + 1
      rescue ex : ScriptError
        vm.restore(state)
        a.ret(false, ex.value)
      end
    end

    XPCALL = Native.new("xpcall") do |a|
      handler = a[2]
      a.type_error(2, "function") unless handler.is_a?(Function)
      vm = a.vm
      state = vm.save
      begin
        vm.put(a.base + 1, a[1])
        count = vm.call_at(a.base + 1, a.size - 2, -1)
        vm.put(a.base, true)
        count + 1
      rescue ex : ScriptError
        vm.restore(state)
        begin
          a.ret(false, vm.call1(handler, ex.value))
        rescue inner : ScriptError
          vm.restore(state)
          a.ret(false, inner.value)
        end
      end
    end

    UNPACK = Native.new("unpack") do |a|
      vm = a.vm
      table = a[1]
      first = a.opt_int(2, 1_i64)
      last = a[3].nil? ? vm.length_int(table) : a.int(3)
      next a.ret if first > last
      count = last &- first
      a.error("too many results to unpack") if count < 0 || count >= MAX_UNPACK
      count += 1
      if table.is_a?(Table) && table.metatable.nil?
        vm.reserve(a.base + count.to_i32 + VM::NATIVE_ROOM)
        vm.burn(count >> 3)
        count.times { |offset| vm.put(a.base + offset.to_i32, table.get_int(first + offset)) }
        next count.to_i32
      end
      # Metamethods run Lua code, which uses the stack above the arguments, so
      # the results are collected first.
      values = Array(Value).new(count.to_i32) do |offset|
        vm.burn(1)
        vm.index(table, first + offset)
      end
      a.ret_all(values)
    end

    def self.parse_in_base(text : String, base : Int64) : Int64?
      bytes = text.to_slice
      start = 0
      finish = bytes.size
      while start < finish && (bytes[start] == 0x20 || (0x09 <= bytes[start] <= 0x0d))
        start += 1
      end
      while finish > start && (bytes[finish - 1] == 0x20 || (0x09 <= bytes[finish - 1] <= 0x0d))
        finish -= 1
      end
      negative = false
      if start < finish && bytes[start] === '-'
        negative = true
        start += 1
      elsif start < finish && bytes[start] === '+'
        start += 1
      end
      return nil if start >= finish
      result = 0_i64
      while start < finish
        byte = bytes[start]
        digit = case byte
                when 0x30..0x39 then byte.to_i64 - 0x30
                when 0x41..0x5a then byte.to_i64 - 0x41 + 10
                when 0x61..0x7a then byte.to_i64 - 0x61 + 10
                else                 return nil
                end
        return nil if digit >= base
        result = (result &* base) &+ digit
        start += 1
      end
      negative ? 0_i64 &- result : result
    end

    BASE = begin
      table = Table.new
      list = [NEXT, PCALL, XPCALL, UNPACK] of Native

      list << fn(table, "assert") do |a|
        value = a.any(1)
        unless a.vm.truthy?(value)
          raise ScriptError.new(a.size >= 2 ? a[2] : "assertion failed!")
        end
        a.size
      end

      list << fn(table, "error") do |a|
        value = a[1]
        level = a.opt_int(2, 1_i64)
        if value.is_a?(String) && level > 0
          value = a.vm.where(level.clamp(0, Int32::MAX).to_i32) + value
        end
        raise ScriptError.new(value)
      end

      list << fn(table, "type") do |a|
        a.ret(Lua.type_name(a.any(1)))
      end

      list << fn(table, "tostring") do |a|
        a.ret(a.vm.tostring(a.any(1)))
      end

      list << fn(table, "tonumber") do |a|
        if a[2].nil?
          value = a.any(1)
          case value
          when Int64, Float64 then a.ret(value)
          when String
            a.vm.burn_bytes(value.bytesize)
            a.ret(Num.parse(value))
          else
            a.ret(nil)
          end
        else
          base = a.int(2)
          text = a[1]
          a.type_error(1, "string") unless text.is_a?(String)
          a.arg_error(2, "base out of range") unless 2 <= base <= 36
          a.vm.burn_bytes(text.bytesize)
          a.ret(parse_in_base(text, base))
        end
      end

      list << fn(table, "ipairs") do |a|
        a.ret(IPAIRS_ITER, a.any(1), 0_i64)
      end

      list << fn(table, "pairs") do |a|
        value = a.any(1)
        vm = a.vm
        handler = if meta = vm.metatable_of(value)
                    meta.get_str(Meta::PAIRS, Meta::H_PAIRS)
                  end
        if handler.nil?
          a.type_error(1, "table") unless value.is_a?(Table)
          a.ret(NEXT, value, nil)
        else
          results = vm.call(handler, [value] of Value)
          a.ret(results[0]?, results[1]?, results[2]?)
        end
      end

      list << fn(table, "select") do |a|
        selector = a[1]
        count = a.size - 1
        if selector.is_a?(String) && selector == "#"
          next a.ret(count.to_i64)
        end
        index = a.int(1)
        if index < 0
          a.arg_error(1, "index out of range") if index < -count.to_i64
          index += count.to_i64 + 1
        elsif index == 0
          a.arg_error(1, "index out of range")
        end
        next a.ret if index > count
        from = index.to_i32
        kept = count - from + 1
        a.vm.burn(kept.to_i64 >> 4) if kept > 64
        kept.times { |offset| a.vm.put(a.base + offset, a.vm.slot(a.base + from + offset)) }
        kept
      end

      list << fn(table, "rawequal") do |a|
        a.ret(a.vm.raw_equal(a.any(1), a.any(2)))
      end

      list << fn(table, "rawget") do |a|
        a.ret(a.table(1).get(a.any(2)))
      end

      list << fn(table, "rawset") do |a|
        target = a.table(1)
        a.any(3)
        a.vm.table_set(target, a.any(2), a[3])
        a.ret(target)
      end

      list << fn(table, "rawlen") do |a|
        case value = a[1]
        when Table  then a.ret(value.length)
        when String then a.ret(value.bytesize.to_i64)
        else             a.arg_error(1, "table or string expected")
        end
      end

      list << fn(table, "getmetatable") do |a|
        meta = a.vm.metatable_of(a.any(1))
        next a.ret(nil) if meta.nil?
        e = meta.get_str(Meta::METATABLE, Meta::H_METATABLE)
        e.nil? ? a.ret(meta) : a.ret(e)
      end

      list << fn(table, "setmetatable") do |a|
        target = a.table(1)
        meta = a[2]
        a.type_error(2, "nil or table") unless a.size >= 2 && (meta.nil? || meta.is_a?(Table))
        a.error("Attempt to modify a readonly table") if target.frozen?
        if (current = target.metatable) && !current.get_str(Meta::METATABLE, Meta::H_METATABLE).nil?
          a.error("cannot change a protected metatable")
        end
        if meta.is_a?(Table)
          unless meta.get_str(Meta::GC, Meta::H_GC).nil?
            a.error("__gc metamethod is not allowed in scripts")
          end
          target.metatable = meta
        else
          target.metatable = nil
        end
        a.ret(target)
      end

      list << fn(table, "load") do |a|
        vm = a.vm
        chunk = a[1]
        source = case chunk
                 when String         then chunk
                 when Int64, Float64 then VM.raw_tostring(chunk)
                 when Function
                   pieces = [] of String
                   total = 0_i64
                   loop do
                     piece = vm.call(chunk)[0]?
                     break if piece.nil? || (piece.is_a?(String) && piece.empty?)
                     a.error("reader function must return a string") unless piece.is_a?(String)
                     total += piece.bytesize
                     break if total > MAX_SOURCE_BYTES
                     vm.charge(piece.bytesize.to_i64 + 16)
                     pieces << piece
                   end
                   if total > MAX_SOURCE_BYTES
                     next a.ret(nil, "script exceeds maximum allowed size (#{MAX_SOURCE_BYTES} bytes)")
                   end
                   pieces.join
                 else
                   a.type_error(1, "string")
                 end
        name = a[2]
        chunk_name = name.is_a?(String) ? name : (chunk.is_a?(Function) ? "=(load)" : source)
        if source.to_slice.first? == 0x1b_u8
          next a.ret(nil, "attempt to load a binary chunk (mode is 't')")
        end
        if source.bytesize > MAX_SOURCE_BYTES
          next a.ret(nil, "script exceeds maximum allowed size (#{MAX_SOURCE_BYTES} bytes)")
        end
        vm.charge(source.bytesize.to_i64 * 4)
        vm.burn_bytes(source.bytesize.to_i64 * 16)
        begin
          proto = Lua.compile(source, chunk_name)
          a.ret(vm.load(proto, a.size >= 4 ? a[4] : vm.globals))
        rescue ex : SyntaxError
          a.ret(nil, ex.message)
        end
      end

      list
    end
  end
end
