module Lua
  module Lib
    # string.pack, string.unpack and string.packsize (a port of lstrlib.c).
    private enum PackKind
      Int
      Uint
      Float
      Double
      Char
      String
      Zstr
      Padding
      PaddingAlign
      Nop
    end

    private class PackFormat
      MAX_INT_SIZE = 16
      NATIVE_ALIGN =  8

      property? little : Bool = true
      property max_align : Int32 = 1

      def initialize(@args : Args, format : String)
        @format = format.to_slice
        @pos = 0
      end

      def more? : Bool
        @pos < @format.size
      end

      private def digit? : Bool
        @pos < @format.size && 0x30 <= @format[@pos] <= 0x39
      end

      private def number(default : Int32) : Int32
        return default unless digit?
        value = 0_i64
        while digit? && value <= (Int32::MAX - 9) // 10
          value = value * 10 + (@format[@pos] - 0x30)
          @pos += 1
        end
        value.to_i32
      end

      private def int_size(default : Int32) : Int32
        size = number(default)
        unless 1 <= size <= MAX_INT_SIZE
          @args.error("integral size (#{size}) out of limits [1,#{MAX_INT_SIZE}]")
        end
        size
      end

      private def option : {PackKind, Int32}
        byte = @format[@pos]
        @pos += 1
        case byte.unsafe_chr
        when 'b' then {PackKind::Int, 1}
        when 'B' then {PackKind::Uint, 1}
        when 'h' then {PackKind::Int, 2}
        when 'H' then {PackKind::Uint, 2}
        when 'l' then {PackKind::Int, 8}
        when 'L' then {PackKind::Uint, 8}
        when 'j' then {PackKind::Int, 8}
        when 'J' then {PackKind::Uint, 8}
        when 'T' then {PackKind::Uint, 8}
        when 'f' then {PackKind::Float, 4}
        when 'n' then {PackKind::Double, 8}
        when 'd' then {PackKind::Double, 8}
        when 'i' then {PackKind::Int, int_size(4)}
        when 'I' then {PackKind::Uint, int_size(4)}
        when 's' then {PackKind::String, int_size(8)}
        when 'c'
          size = number(-1)
          @args.error("missing size for format option 'c'") if size == -1
          {PackKind::Char, size}
        when 'z' then {PackKind::Zstr, 0}
        when 'x' then {PackKind::Padding, 1}
        when 'X' then {PackKind::PaddingAlign, 0}
        when ' ' then {PackKind::Nop, 0}
        when '<', '='
          @little = true
          {PackKind::Nop, 0}
        when '>'
          @little = false
          {PackKind::Nop, 0}
        when '!'
          @max_align = int_size(NATIVE_ALIGN)
          {PackKind::Nop, 0}
        else
          @args.error("invalid format option '#{byte.unsafe_chr}'")
        end
      end

      # The next option: its kind, its size, and the padding needed before it
      # when `total` bytes came before.
      def details(total : Int64) : {PackKind, Int32, Int32}
        kind, size = option
        align = size
        if kind.padding_align?
          if !more? || @format[@pos] === ' '
            @args.arg_error(1, "invalid next option for option 'X'")
          end
          next_kind, align = option
          @args.arg_error(1, "invalid next option for option 'X'") if next_kind.char? || align == 0
        end
        padding = 0
        if align > 1 && !kind.char?
          align = @max_align if align > @max_align
          @args.arg_error(1, "format asks for alignment not power of 2") unless align & (align - 1) == 0
          padding = ((align - (total & (align - 1))) & (align - 1)).to_i32
        end
        {kind, size, padding}
      end
    end

    private def self.pack_int(io : IO::Memory, value : UInt64, little : Bool, size : Int32, negative : Bool) : Nil
      bytes = uninitialized UInt8[16]
      size.times do |index|
        byte = index < 8 ? (value >> (index * 8)).to_u8! : (negative ? 0xff_u8 : 0_u8)
        bytes[little ? index : size - 1 - index] = byte
      end
      io.write(bytes.to_slice[0, size])
    end

    private def self.unpack_int(a : Args, data : Bytes, little : Bool, size : Int32, signed : Bool) : Int64
      result = 0_u64
      limit = size <= 8 ? size : 8
      (limit - 1).downto(0) do |index|
        result = (result << 8) | data[little ? index : size - 1 - index]
      end
      if size < 8
        if signed
          mask = 1_u64 << (size * 8 - 1)
          result = (result ^ mask) &- mask
        end
      elsif size > 8
        expected = !signed || result.to_i64! >= 0 ? 0_u8 : 0xff_u8
        (limit...size).each do |index|
          if data[little ? index : size - 1 - index] != expected
            a.error("#{size}-byte integer does not fit into Lua Integer")
          end
        end
      end
      result.to_i64!
    end

    protected def self.pack(a : Args) : Int32
      vm = a.vm
      format = PackFormat.new(a, a.str(1))
      io = IO::Memory.new
      arg = 1
      while format.more?
        kind, size, padding = format.details(io.pos.to_i64)
        padding.times { io.write_byte(0_u8) }
        case kind
        in .int?
          arg += 1
          value = a.int(arg)
          if size < 8
            limit = 1_i64 << (size * 8 - 1)
            a.arg_error(arg, "integer overflow") unless -limit <= value < limit
          end
          pack_int(io, value.to_u64!, format.little?, size, value < 0)
        in .uint?
          arg += 1
          value = a.int(arg)
          if size < 8
            a.arg_error(arg, "unsigned overflow") unless value.to_u64! < (1_u64 << (size * 8))
          end
          pack_int(io, value.to_u64!, format.little?, size, false)
        in .float?
          arg += 1
          pack_int(io, a.float(arg).to_f32.unsafe_as(UInt32).to_u64, format.little?, 4, false)
        in .double?
          arg += 1
          pack_int(io, a.float(arg).unsafe_as(UInt64), format.little?, 8, false)
        in .char?
          arg += 1
          text = a.str(arg)
          a.arg_error(arg, "string longer than given size") if text.bytesize > size
          vm.charge(size.to_i64)
          io.write(text.to_slice)
          (size - text.bytesize).times { io.write_byte(0_u8) }
        in .string?
          arg += 1
          text = a.str(arg)
          if size < 8 && text.bytesize.to_u64 >= (1_u64 << (size * 8))
            a.arg_error(arg, "string length does not fit in given size")
          end
          pack_int(io, text.bytesize.to_u64, format.little?, size, false)
          vm.charge(text.bytesize.to_i64)
          io.write(text.to_slice)
        in .zstr?
          arg += 1
          text = a.str(arg)
          a.arg_error(arg, "string contains zeros") if text.to_slice.includes?(0_u8)
          vm.charge(text.bytesize.to_i64)
          io.write(text.to_slice)
          io.write_byte(0_u8)
        in .padding?
          io.write_byte(0_u8)
        in .padding_align?, .nop?
        end
        vm.charge(padding.to_i64 + 32)
        vm.burn(1)
        a.error("resulting string too large") if io.pos > MAX_STRING
      end
      vm.charge_string(io.pos.to_i64)
      a.ret(String.new(io.to_slice))
    end

    protected def self.packsize(a : Args) : Int32
      format = PackFormat.new(a, a.str(1))
      total = 0_i64
      while format.more?
        kind, size, padding = format.details(total)
        a.arg_error(1, "variable-length format") if kind.string? || kind.zstr?
        total += size + padding
        a.arg_error(1, "format result too large") if total > MAX_STRING
        a.vm.burn(1)
      end
      a.ret(total)
    end

    protected def self.unpack(a : Args) : Int32
      vm = a.vm
      format = PackFormat.new(a, a.str(1))
      text = a.str(2)
      data = text.to_slice
      length = data.size.to_i64
      init = a.opt_int(3, 1_i64)
      if init < 0
        init = init < -length ? 1_i64 : length + init + 1
      end
      pos = init - 1
      a.arg_error(3, "initial position out of string") unless 0 <= pos <= length
      results = [] of Value
      while format.more?
        kind, size, padding = format.details(pos)
        if padding.to_i64 + size > length - pos
          a.arg_error(2, "data string too short")
        end
        pos += padding
        a.error("too many results to unpack") if results.size >= MAX_UNPACK
        vm.burn(1)
        offset = pos.to_i32
        case kind
        in .int?
          results << unpack_int(a, data[offset, size], format.little?, size, true)
        in .uint?
          results << unpack_int(a, data[offset, size], format.little?, size, false)
        in .float?
          bits = unpack_int(a, data[offset, 4], format.little?, 4, false)
          results << bits.to_u32!.unsafe_as(Float32).to_f64
        in .double?
          results << unpack_int(a, data[offset, 8], format.little?, 8, false).unsafe_as(Float64)
        in .char?
          vm.charge_string(size.to_i64)
          results << String.new(data[offset, size])
        in .string?
          count = unpack_int(a, data[offset, size], format.little?, size, false)
          a.arg_error(2, "data string too short") unless 0 <= count <= length - pos - size
          vm.charge_string(count)
          results << String.new(data[offset + size, count.to_i32])
          pos += count
        in .zstr?
          finish = offset
          while finish < data.size && data[finish] != 0
            finish += 1
          end
          a.arg_error(2, "unfinished string for format 'z'") if finish >= data.size
          vm.charge_string((finish - offset).to_i64)
          results << String.new(data[offset, finish - offset])
          pos += finish - offset + 1
        in .padding?, .padding_align?, .nop?
        end
        pos += size
      end
      results << pos + 1
      a.ret_all(results)
    end
  end
end
