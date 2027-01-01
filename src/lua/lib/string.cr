module Lua
  module Lib
    MAX_STRING = Int32::MAX.to_i64 - 64

    # Converts a 1-based, possibly negative start position to a 0-based offset clamp.
    private def self.start_position(init : Int64, length : Int64) : Int64
      if init > 0
        init
      elsif init == 0 || init < -length
        1_i64
      else
        length + init + 1
      end
    end

    private def self.new_string(vm : VM, size : Int32, & : Pointer(UInt8) ->) : String
      vm.charge_string(size.to_i64)
      String.new(size) do |buffer|
        yield buffer
        {size, 0}
      end
    end

    private def self.substring(vm : VM, source : String, start : Int32, count : Int32) : String
      return source if start == 0 && count == source.bytesize
      return "" if count == 0
      vm.charge_string(count.to_i64)
      String.new(source.to_slice[start, count])
    end

    private def self.matcher(vm : VM, subject : String, pattern : String) : Pattern
      vm.burn(2)
      Pattern.new(subject.to_slice, pattern.to_slice, -> { vm.burn(Pattern::TICK_STEPS // 4); false })
    end

    private def self.capture_value(vm : VM, matcher : Pattern, index : Int32) : Value
      return matcher.capture_position(index) if matcher.position_capture?(index)
      value = matcher.capture_bytes(index)
      vm.charge_string(value.size.to_i64)
      String.new(value)
    end

    # Pushes the captures of a match (or the whole match when there are none).
    private def self.push_captures(a : Args, matcher : Pattern, subject : String, first : Int32, last : Int32,
                                   offset : Int32, whole : Bool) : Int32
      vm = a.vm
      count = matcher.level
      if count == 0
        return offset unless whole
        vm.put(a.base + offset, substring(vm, subject, first, last - first))
        return offset + 1
      end
      vm.reserve(a.base + offset + count)
      count.times do |index|
        vm.put(a.base + offset + index, capture_value(vm, matcher, index))
      end
      offset + count
    end

    private def self.quote(io : IO, text : String) : Nil
      bytes = text.to_slice
      io.write_byte('"'.ord.to_u8)
      bytes.each_with_index do |byte, index|
        case byte
        when 0x22, 0x5c
          io.write_byte(0x5c_u8)
          io.write_byte(byte)
        when 0x0a
          io.write_byte(0x5c_u8)
          io.write_byte(0x0a_u8)
        when 0x0d
          io << "\\r"
        when 0
          following = bytes[index + 1]?
          io << (following && 0x30 <= following <= 0x39 ? "\\000" : "\\0")
        else
          if byte < 0x20 || byte == 0x7f
            following = bytes[index + 1]?
            if following && 0x30 <= following <= 0x39
              io << '\\' << byte.to_s.rjust(3, '0')
            else
              io << '\\' << byte
            end
          else
            io.write_byte(byte)
          end
        end
      end
      io.write_byte('"'.ord.to_u8)
    end

    private def self.format(a : Args) : String
      vm = a.vm
      format = a.str(1).to_slice
      io = IO::Memory.new
      arg = 1
      index = 0
      size = format.size
      buffer = uninitialized UInt8[512]
      while index < size
        byte = format[index]
        index += 1
        unless byte === '%'
          io.write_byte(byte)
          next
        end
        a.error("invalid conversion '%' to 'format'") if index >= size
        if format[index] === '%'
          io.write_byte(byte)
          index += 1
          next
        end
        start = index
        while index < size && (format[index] === '-' || format[index] === '+' || format[index] === ' ' ||
              format[index] === '#' || format[index] === '0')
          index += 1
        end
        flags = String.new(format[start, index - start])
        width_start = index
        while index < size && 0x30 <= format[index] <= 0x39
          index += 1
        end
        width_text = String.new(format[width_start, index - width_start])
        precision_text = nil
        if index < size && format[index] === '.'
          index += 1
          precision_start = index
          while index < size && 0x30 <= format[index] <= 0x39
            index += 1
          end
          precision_text = String.new(format[precision_start, index - precision_start])
        end
        spec = String.new(format[start - 1, Math.min(index, size - 1) - start + 2])
        if index >= size || flags.bytesize > 5 || width_text.bytesize > 2 || (precision_text && precision_text.bytesize > 2)
          a.error("invalid conversion '#{spec}' to 'format'")
        end
        conversion = format[index].unsafe_chr
        index += 1
        arg += 1
        prefix = "%#{flags}#{width_text}#{precision_text ? ".#{precision_text}" : ""}"
        case conversion
        when 'd', 'i'
          length = LibC.snprintf(buffer, 512, "#{prefix}lld", a.int(arg))
          io.write(buffer.to_slice[0, length])
        when 'x', 'X', 'o'
          length = LibC.snprintf(buffer, 512, "#{prefix}ll#{conversion}", a.int(arg))
          io.write(buffer.to_slice[0, length])
        when 'c'
          io.write_byte(a.int(arg).to_u8!)
        when 'a', 'A', 'e', 'E', 'f', 'F', 'g', 'G'
          length = LibC.snprintf(buffer, 512, "#{prefix}#{conversion}", a.float(arg))
          a.error("number too large to format") if length >= 512
          io.write(buffer.to_slice[0, length])
        when 'q'
          a.error("specifier '%q' cannot have modifiers") unless prefix == "%"
          case value = a.any(arg)
          when String
            vm.charge(value.bytesize.to_i64 * 4 + 2)
            quote(io, value)
          when Int64
            io << (value == Int64::MIN ? "0x8000000000000000" : value.to_s)
          when Float64
            if value.nan?
              io << "(0/0)"
            elsif value.infinite?
              io << (value > 0 ? "1e9999" : "-1e9999")
            else
              length = LibC.snprintf(buffer, 512, "%a", value)
              io.write(buffer.to_slice[0, length])
            end
          when Nil, Bool
            io << VM.raw_tostring(value)
          else
            a.arg_error(arg, "value has no literal form")
          end
        when 's'
          text = vm.tostring(a.any(arg))
          if precision_text
            limit = precision_text.empty? ? 0 : precision_text.to_i
            text = text.byte_slice(0, limit) if limit < text.bytesize
          end
          width = width_text.empty? ? 0 : width_text.to_i
          vm.charge(text.bytesize.to_i64)
          padding = width - text.bytesize
          if padding > 0 && !flags.includes?('-')
            padding.times { io.write_byte(0x20_u8) }
          end
          io.write(text.to_slice)
          if padding > 0 && flags.includes?('-')
            padding.times { io.write_byte(0x20_u8) }
          end
        else
          a.error("invalid conversion '#{spec}' to 'format'")
        end
        vm.charge(64)
        vm.burn_bytes(io.pos.to_i64)
        a.error("resulting string too large") if io.pos > MAX_STRING
      end
      vm.charge_string(io.pos.to_i64)
      String.new(io.to_slice)
    end

    # A piece of a gsub replacement string: literal text, or capture `capture`
    # (0 = the whole match) when that is not negative.
    private record ReplPart, text : String, capture : Int32

    # Appends to a result under construction, charging the bytes first.
    @[AlwaysInline]
    private def self.emit(vm : VM, io : IO::Memory, bytes : Bytes) : Nil
      vm.charge(bytes.size.to_i64)
      io.write(bytes)
    end

    # Parses a gsub replacement string into literal pieces and capture indexes.
    private def self.parse_replacement(a : Args, replacement : String) : Array(ReplPart)
      parts = [] of ReplPart
      bytes = replacement.to_slice
      literal = IO::Memory.new
      index = 0
      while index < bytes.size
        byte = bytes[index]
        index += 1
        if byte === '%'
          following = bytes[index]?
          index += 1
          if following === '%'
            literal.write_byte(0x25_u8)
          elsif following && 0x30 <= following <= 0x39
            unless literal.empty?
              parts << ReplPart.new(String.new(literal.to_slice), -1)
              literal = IO::Memory.new
            end
            parts << ReplPart.new("", (following - 0x30).to_i32)
          else
            a.error("invalid use of '%' in replacement string")
          end
        else
          literal.write_byte(byte)
        end
      end
      parts << ReplPart.new(String.new(literal.to_slice), -1) unless literal.empty?
      parts
    end

    private def self.gsub(a : Args) : Int32
      vm = a.vm
      subject = a.str(1)
      pattern = a.str(2)
      replacement = a[3]
      replacement = VM.raw_tostring(replacement) if replacement.is_a?(Int64) || replacement.is_a?(Float64)
      unless replacement.is_a?(String) || replacement.is_a?(Table) || replacement.is_a?(Function)
        a.type_error(3, "string/function/table")
      end
      limit = a.opt_int(4, subject.bytesize.to_i64 + 1)
      anchored = pattern.to_slice.first? == '^'.ord
      parts = replacement.is_a?(String) ? parse_replacement(a, replacement) : [] of ReplPart
      matcher = matcher(vm, subject, pattern)
      source = subject.to_slice
      io = IO::Memory.new
      count = 0_i64
      position = 0
      last_end = -1
      burned = 0
      while count < limit
        vm.burn(4)
        first, last = matcher.search(position, last_end, anchors: true)
        break if first < 0
        count += 1
        emit(vm, io, source[position, first - position])
        whole = source[first, last - first]
        case replacement
        when String
          parts.each do |part|
            index = part.capture
            if index < 0
              emit(vm, io, part.text.to_slice)
            elsif index == 0 || (index == 1 && matcher.level == 0)
              emit(vm, io, whole)
            elsif index > matcher.level
              a.error("invalid capture index %#{index}")
            elsif matcher.position_capture?(index - 1)
              io << matcher.capture_position(index - 1)
            else
              emit(vm, io, matcher.capture_bytes(index - 1))
            end
          end
        else
          key = matcher.level == 0 ? String.new(whole).as(Value) : capture_value(vm, matcher, 0)
          value = if replacement.is_a?(Table)
                    vm.index(replacement, key)
                  else
                    args = if matcher.level == 0
                             [key] of Value
                           else
                             Array(Value).new(matcher.level) { |index| capture_value(vm, matcher, index) }
                           end
                    vm.call(replacement, args)[0]?
                  end
          case value
          when String         then emit(vm, io, value.to_slice)
          when Int64, Float64 then io << VM.raw_tostring(value)
          when Nil, false     then emit(vm, io, whole)
          else
            a.error("invalid replacement value (a #{Lua.type_name(value)})")
          end
        end
        a.error("resulting string too large") if io.pos > MAX_STRING
        vm.charge(32)
        vm.burn_bytes((io.pos - burned).to_i64)
        burned = io.pos
        position = last_end = last
        break if anchored
      end
      emit(vm, io, source[position, source.size - position])
      vm.charge_string(io.pos.to_i64)
      a.ret(String.new(io.to_slice), count)
    end

    STRING = begin
      t = Table.new

      fn(t, "len") { |a| a.ret(a.str(1).bytesize.to_i64) }

      fn(t, "sub") do |a|
        text = a.str(1)
        length = text.bytesize.to_i64
        first = start_position(a.opt_int(2, 1_i64), length)
        last = a.opt_int(3, -1_i64)
        if last < 0
          last = length + last + 1
        elsif last > length
          last = length
        end
        next a.ret("") if first > last
        a.ret(substring(a.vm, text, (first - 1).to_i32, (last - first + 1).to_i32))
      end

      fn(t, "upper") do |a|
        source = a.str(1).to_slice
        result = new_string(a.vm, source.size) do |buffer|
          source.each_with_index do |byte, index|
            buffer[index] = 0x61 <= byte <= 0x7a ? byte - 0x20 : byte
          end
        end
        a.ret(result)
      end

      fn(t, "lower") do |a|
        source = a.str(1).to_slice
        result = new_string(a.vm, source.size) do |buffer|
          source.each_with_index do |byte, index|
            buffer[index] = 0x41 <= byte <= 0x5a ? byte + 0x20 : byte
          end
        end
        a.ret(result)
      end

      fn(t, "reverse") do |a|
        source = a.str(1).to_slice
        size = source.size
        result = new_string(a.vm, size) do |buffer|
          size.times { |index| buffer[index] = source[size - 1 - index] }
        end
        a.ret(result)
      end

      fn(t, "rep") do |a|
        text = a.str(1)
        count = a.int(2)
        separator = a.opt_str(3, "")
        unit = text.bytesize.to_i64 + separator.bytesize
        next a.ret("") if count <= 0 || unit == 0
        if count > MAX_STRING // unit
          a.error("resulting string too large")
        end
        total = (text.bytesize.to_i64 * count + separator.bytesize.to_i64 * (count - 1)).to_i32
        result = new_string(a.vm, total) do |buffer|
          offset = 0
          count.times do |index|
            if index > 0 && separator.bytesize > 0
              separator.to_slice.copy_to(buffer + offset, separator.bytesize)
              offset += separator.bytesize
            end
            text.to_slice.copy_to(buffer + offset, text.bytesize)
            offset += text.bytesize
          end
        end
        a.ret(result)
      end

      fn(t, "byte") do |a|
        text = a.str(1)
        length = text.bytesize.to_i64
        first = start_position(a.opt_int(2, 1_i64), length)
        last = a.opt_int(3, first)
        if last < 0
          last = length + last + 1
        elsif last > length
          last = length
        end
        next a.ret if first > last
        count = last - first + 1
        a.error("string slice too long") if count >= MAX_UNPACK
        a.vm.reserve(a.base + count.to_i32 + VM::NATIVE_ROOM)
        a.vm.burn(count >> 4)
        bytes = text.to_slice
        count.times do |offset|
          a.vm.put(a.base + offset.to_i32, bytes[first - 1 + offset].to_i64)
        end
        count.to_i32
      end

      fn(t, "char") do |a|
        size = a.size
        values = Array(UInt8).new(size) do |index|
          code = a.int(index + 1)
          a.arg_error(index + 1, "value out of range") unless 0 <= code <= 255
          code.to_u8
        end
        result = new_string(a.vm, size) do |buffer|
          values.each_with_index { |byte, index| buffer[index] = byte }
        end
        a.ret(result)
      end

      fn(t, "format") { |a| a.ret(format(a)) }

      fn(t, "find") do |a|
        subject = a.str(1)
        pattern = a.str(2)
        init = start_position(a.opt_int(3, 1_i64), subject.bytesize.to_i64)
        next a.ret(nil) if init > subject.bytesize.to_i64 + 1
        matcher = matcher(a.vm, subject, pattern)
        begin
          plain = a.vm.truthy?(a[4]) || Pattern.plain?(pattern.to_slice)
          found = if plain
                    matcher.search_plain((init - 1).to_i32)
                  else
                    matcher.search((init - 1).to_i32, -1, anchors: true)
                  end
          first, last = found
          next a.ret(nil) if first < 0
          a.vm.put(a.base, first.to_i64 + 1)
          a.vm.put(a.base + 1, last.to_i64)
          plain ? 2 : push_captures(a, matcher, subject, first, last, 2, false)
        rescue ex : Pattern::Error
          a.error(ex.message || "malformed pattern")
        end
      end

      fn(t, "match") do |a|
        subject = a.str(1)
        pattern = a.str(2)
        init = start_position(a.opt_int(3, 1_i64), subject.bytesize.to_i64)
        next a.ret(nil) if init > subject.bytesize.to_i64 + 1
        matcher = matcher(a.vm, subject, pattern)
        begin
          first, last = matcher.search((init - 1).to_i32, -1, anchors: true)
          next a.ret(nil) if first < 0
          push_captures(a, matcher, subject, first, last, 0, true)
        rescue ex : Pattern::Error
          a.error(ex.message || "malformed pattern")
        end
      end

      fn(t, "gmatch") do |a|
        subject = a.str(1)
        pattern = a.str(2)
        length = subject.bytesize.to_i64
        position = Math.min(start_position(a.opt_int(3, 1_i64), length), length + 1).to_i32 - 1
        last_end = -1
        a.vm.charge(96)
        iterator = Native.new("gmatch_iterator") do |b|
          next b.ret(nil) if position > subject.bytesize
          matcher = matcher(b.vm, subject, pattern)
          begin
            first, last = matcher.search(position, last_end, anchors: false)
            if first >= 0
              position = last_end = last
              push_captures(b, matcher, subject, first, last, 0, true)
            else
              position = subject.bytesize + 1
              b.ret(nil)
            end
          rescue ex : Pattern::Error
            b.error(ex.message || "malformed pattern")
          end
        end
        a.ret(iterator)
      end

      fn(t, "pack") { |a| pack(a) }
      fn(t, "unpack") { |a| unpack(a) }
      fn(t, "packsize") { |a| packsize(a) }
      fn(t, "gsub") do |a|
        begin
          gsub(a)
        rescue ex : Pattern::Error
          a.error(ex.message || "malformed pattern")
        end
      end

      t.freeze
    end

    STRING_META = begin
      meta = Table.new
      meta.set_str("__index", STRING)
      meta.freeze
    end
  end
end
