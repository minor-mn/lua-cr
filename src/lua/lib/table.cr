module Lua
  module Lib
    # `t[i]` and `t[i] = v` as the table functions see them: raw for a plain
    # table, through the metamethods otherwise.
    @[AlwaysInline]
    private def self.geti(vm : VM, table : Table, index : Int64) : Value
      vm.burn(1)
      table.metatable.nil? ? table.get_int(index) : vm.index(table, index)
    end

    @[AlwaysInline]
    private def self.seti(vm : VM, table : Table, index : Int64, value : Value) : Nil
      table.plain? ? table.set_int(index, value) : vm.setindex(table, index, value)
    end

    private def self.table_length(vm : VM, table : Table) : Int64
      table.metatable.nil? ? table.length : vm.length_int(table)
    end

    # A stable merge sort: it ends after a bounded number of comparisons whatever
    # the comparison function answers.
    private def self.merge_sort(vm : VM, items : Array(Value), compare : Value) : Nil
      size = items.size
      return if size < 2
      less = ->(x : Value, y : Value) do
        vm.burn(1)
        compare.nil? ? vm.less_than(x, y) : vm.truthy?(vm.call1(compare, x, y))
      end
      source = items
      target = Array(Value).new(size, nil)
      width = 1
      while width < size
        start = 0
        while start < size
          middle = Math.min(start + width, size)
          finish = Math.min(start + 2 * width, size)
          left = start
          right = middle
          dest = start
          while left < middle && right < finish
            if less.call(source.unsafe_fetch(right), source.unsafe_fetch(left))
              target.unsafe_put(dest, source.unsafe_fetch(right))
              right += 1
            else
              target.unsafe_put(dest, source.unsafe_fetch(left))
              left += 1
            end
            dest += 1
          end
          while left < middle
            target.unsafe_put(dest, source.unsafe_fetch(left))
            left += 1
            dest += 1
          end
          while right < finish
            target.unsafe_put(dest, source.unsafe_fetch(right))
            right += 1
            dest += 1
          end
          start += 2 * width
        end
        source, target = target, source
        width *= 2
      end
      unless source.same?(items)
        size.times { |index| items.unsafe_put(index, source.unsafe_fetch(index)) }
      end
    end

    TABLE = begin
      t = Table.new

      fn(t, "insert") do |a|
        vm = a.vm
        table = a.table(1)
        size = table_length(vm, table) &+ 1
        case a.size
        when 2
          seti(vm, table, size, a[2])
        when 3
          position = a.int(2)
          a.arg_error(2, "position out of bounds") unless 1 <= position <= size
          index = size
          while index > position
            seti(vm, table, index, geti(vm, table, index - 1))
            index -= 1
          end
          seti(vm, table, position, a[3])
        else
          a.error("wrong number of arguments to 'insert'")
        end
        a.ret
      end

      fn(t, "remove") do |a|
        vm = a.vm
        table = a.table(1)
        size = table_length(vm, table)
        position = a.opt_int(2, size)
        if a.size >= 2 && position != size
          # Unsigned, as in Lua, so that no position can overflow.
          a.arg_error(2, "position out of bounds") unless (position &- 1).to_u64! <= size.to_u64!
        end
        value = geti(vm, table, position)
        while position < size
          seti(vm, table, position, geti(vm, table, position + 1))
          position += 1
        end
        seti(vm, table, position, nil)
        a.ret(value)
      end

      fn(t, "move") do |a|
        vm = a.vm
        source = a.table(1)
        first = a.int(2)
        last = a.int(3)
        to = a.int(4)
        target = a[5].nil? ? source : a.table(5)
        if last >= first
          a.arg_error(3, "too many elements to move") unless first > 0 || last < Int64::MAX + first
          count = last - first + 1
          a.arg_error(4, "destination wrap around") unless to <= Int64::MAX - count + 1
          if to > last || to <= first || !target.same?(source)
            count.times do |offset|
              seti(vm, target, to + offset, geti(vm, source, first + offset))
            end
          else
            offset = count - 1
            while offset >= 0
              seti(vm, target, to + offset, geti(vm, source, first + offset))
              offset -= 1
            end
          end
        end
        a.ret(target)
      end

      fn(t, "concat") do |a|
        vm = a.vm
        table = a.table(1)
        separator = a.opt_str(2, "")
        first = a.opt_int(3, 1_i64)
        last = a[4].nil? ? table_length(vm, table) : a.int(4)
        next a.ret("") if first > last
        pieces = [] of String
        total = 0_i64
        index = first
        loop do
          piece = case value = geti(vm, table, index)
                  when String  then value
                  when Int64   then value.to_s
                  when Float64 then Num.fmt_float(value)
                  else
                    a.error("invalid value (#{Lua.type_name(value)}) at index #{index} in table for 'concat'")
                  end
          unless pieces.empty? || separator.empty?
            pieces << separator
            total += separator.bytesize
          end
          pieces << piece
          total += piece.bytesize
          vm.charge(16)
          a.error("resulting string too large") if total > MAX_STRING
          break if index == last
          index += 1
        end
        a.ret(vm.join(pieces, total.to_i32))
      end

      fn(t, "sort") do |a|
        vm = a.vm
        table = a.table(1)
        compare = a[2]
        a.type_error(2, "function") unless compare.nil? || compare.is_a?(Function)
        size = table_length(vm, table)
        a.arg_error(1, "array too big") if size >= Int32::MAX
        if size > 1
          vm.charge(size * 32)
          items = Array(Value).new(size.to_i32) { |index| geti(vm, table, index.to_i64 + 1) }
          merge_sort(vm, items, compare)
          items.each_with_index { |value, index| seti(vm, table, index.to_i64 + 1, value) }
        end
        a.ret
      end

      fn(t, "pack") do |a|
        vm = a.vm
        table = vm.new_table(a.size, 1)
        vm.burn(a.size.to_i64 >> 4)
        a.size.times { |index| table.set_int(index.to_i64 + 1, a[index + 1]) }
        table.set_str("n", a.size.to_i64)
        a.ret(table)
      end

      t.set_str("unpack", UNPACK)
      t.freeze
    end
  end
end
