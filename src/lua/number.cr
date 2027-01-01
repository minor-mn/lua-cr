@[Link("m")]
lib LibLuaMath
  fun fmod(x : Float64, y : Float64) : Float64
end

module Lua
  # Number conversions and arithmetic that follow the Lua 5.4 rules.
  module Num
    extend self

    TWO63 = 9223372036854775808.0
    # Significant digits of a hexadecimal float that are read (as in Lua).
    MAX_HEX_DIGITS = 30

    # The integer a float stands for, when it has an exact one.
    @[AlwaysInline]
    def float_to_int?(f : Float64) : Int64?
      f.to_i64! if f >= -TWO63 && f < TWO63 && f == f.floor
    end

    # A number, or a string that reads as one, as a number.
    # The result is an Int64, a Float64 or nil.
    def to_number?(value : Value) : Value
      case value
      when Int64, Float64 then value
      when String         then parse(value)
      end
    end

    # A number from `to_number?` as a float.
    @[AlwaysInline]
    def as_float(number : Value) : Float64
      number.is_a?(Float64) ? number : number.as(Int64).to_f64
    end

    def to_int?(value : Value) : Int64?
      case value
      when Int64   then value
      when Float64 then float_to_int?(value)
      when String
        case number = parse(value)
        when Int64   then number
        when Float64 then float_to_int?(number)
        end
      end
    end

    def to_float?(value : Value) : Float64?
      case value
      when Float64 then value
      when Int64   then value.to_f64
      when String
        case number = parse(value)
        when Float64 then number
        when Int64   then number.to_f64
        end
      end
    end

    def fmt_float(f : Float64) : String
      return f.sign_bit < 0 ? "-nan" : "nan" if f.nan?
      return f > 0 ? "inf" : "-inf" if f.infinite?
      buffer = uninitialized UInt8[40]
      length = LibC.snprintf(buffer, 40, "%.14g", f)
      text = String.new(buffer.to_slice[0, length])
      text.each_byte do |byte|
        return text unless byte === '-' || ('0'.ord <= byte <= '9'.ord)
      end
      text + ".0"
    end

    private def space?(byte : UInt8) : Bool
      byte == 0x20 || (0x09 <= byte <= 0x0d)
    end

    private def hex_digit(byte : UInt8) : Int32
      case byte
      when 0x30..0x39 then byte.to_i32 - 0x30
      when 0x41..0x46 then byte.to_i32 - 0x41 + 10
      when 0x61..0x66 then byte.to_i32 - 0x61 + 10
      else                 -1
      end
    end

    # Reads a whole string as a Lua numeral (as `tonumber` does): an Int64, a
    # Float64, or nil when it is not one.
    def parse(text : String) : Value
      s = text.to_slice
      i = 0
      n = s.size
      while i < n && space?(s.unsafe_fetch(i))
        i += 1
      end
      while n > i && space?(s.unsafe_fetch(n - 1))
        n -= 1
      end
      return nil if i >= n
      negative = false
      if s.unsafe_fetch(i) === '-'
        negative = true
        i += 1
      elsif s.unsafe_fetch(i) === '+'
        i += 1
      end
      return nil if i >= n
      if s.unsafe_fetch(i) === '0' && i + 1 < n && (s.unsafe_fetch(i + 1) | 0x20) === 'x'
        parse_hex(s, i + 2, n, negative)
      else
        parse_decimal(s, i, n, negative)
      end
    end

    private def parse_hex(s : Bytes, i : Int32, n : Int32, negative : Bool) : Value
      integer = 0_u64
      mantissa = 0.0
      exponent = 0
      digits = 0
      significant = 0
      dot = false
      while i < n
        byte = s.unsafe_fetch(i)
        if byte === '.'
          return nil if dot
          dot = true
        elsif (digit = hex_digit(byte)) >= 0
          integer = (integer &* 16) &+ digit.to_u64
          # As in Lua, only the first significant digits go into the mantissa;
          # the rest only scale it, so a long numeral cannot overflow it.
          if significant == 0 && digit == 0
            # a leading zero
          elsif (significant += 1) <= MAX_HEX_DIGITS
            mantissa = mantissa * 16.0 + digit
          else
            exponent += 4
          end
          exponent -= 4 if dot
          digits += 1
        else
          break
        end
        i += 1
      end
      return nil if digits == 0
      has_exponent = false
      if i < n && (s.unsafe_fetch(i) | 0x20) === 'p'
        has_exponent = true
        i += 1
        sign = 1
        if i < n && (s.unsafe_fetch(i) === '-' || s.unsafe_fetch(i) === '+')
          sign = -1 if s.unsafe_fetch(i) === '-'
          i += 1
        end
        return nil if i >= n
        value = 0
        while i < n && '0'.ord <= s.unsafe_fetch(i) <= '9'.ord
          value = value * 10 + (s.unsafe_fetch(i) - 0x30) if value < 100_000
          i += 1
        end
        exponent += sign * value
      end
      return nil unless i == n
      unless dot || has_exponent
        result = integer.to_i64!
        return negative ? 0_i64 &- result : result
      end
      result = Math.ldexp(mantissa, exponent.clamp(-100_000, 100_000))
      negative ? -result : result
    end

    private def parse_decimal(s : Bytes, start : Int32, n : Int32, negative : Bool) : Value
      i = start
      digits = 0
      integer = 0_u64
      overflow = false
      while i < n && '0'.ord <= s.unsafe_fetch(i) <= '9'.ord
        digit = (s.unsafe_fetch(i) - 0x30).to_u64
        if integer > (UInt64::MAX - digit) // 10
          overflow = true
        else
          integer = integer * 10 + digit
        end
        digits += 1
        i += 1
      end
      float = false
      if i < n && s.unsafe_fetch(i) === '.'
        float = true
        i += 1
        while i < n && '0'.ord <= s.unsafe_fetch(i) <= '9'.ord
          digits += 1
          i += 1
        end
      end
      return nil if digits == 0
      if i < n && (s.unsafe_fetch(i) | 0x20) === 'e'
        float = true
        i += 1
        i += 1 if i < n && (s.unsafe_fetch(i) === '-' || s.unsafe_fetch(i) === '+')
        return nil unless i < n && '0'.ord <= s.unsafe_fetch(i) <= '9'.ord
        while i < n && '0'.ord <= s.unsafe_fetch(i) <= '9'.ord
          i += 1
        end
      end
      return nil unless i == n
      unless float || overflow
        if negative
          return 0_i64 &- integer.to_i64! if integer <= 9223372036854775808_u64
        elsif integer <= Int64::MAX.to_u64
          return integer.to_i64
        end
      end
      value = LibC.strtod(String.new(s[start, n - start]), nil)
      negative ? -value : value
    end

    # --- arithmetic on two numbers -------------------------------------------------

    def idiv(a : Int64, b : Int64) : Int64
      return 0_i64 &- a if b == -1
      a // b
    end

    def mod(a : Int64, b : Int64) : Int64
      return 0_i64 if b == -1
      a % b
    end

    def mod(a : Float64, b : Float64) : Float64
      m = LibLuaMath.fmod(a, b)
      if m > 0 ? b < 0 : (m < 0 && b != m)
        m += b
      end
      m
    end

    def idiv(a : Float64, b : Float64) : Float64
      (a / b).floor
    end

    def shift_left(a : Int64, count : Int64) : Int64
      if count <= -64 || count >= 64
        0_i64
      elsif count >= 0
        (a.to_u64! << count).to_i64!
      else
        (a.to_u64! >> (-count)).to_i64!
      end
    end

    # --- comparisons between an integer and a float, without losing precision --------

    def eq(i : Int64, f : Float64) : Bool
      if converted = float_to_int?(f)
        converted == i
      else
        false
      end
    end

    def lt(i : Int64, f : Float64) : Bool
      if -9007199254740992_i64 <= i <= 9007199254740992_i64
        i.to_f64 < f
      elsif f >= TWO63
        true
      elsif f >= -TWO63
        i < f.ceil.to_i64!
      else
        false
      end
    end

    def le(i : Int64, f : Float64) : Bool
      if -9007199254740992_i64 <= i <= 9007199254740992_i64
        i.to_f64 <= f
      elsif f >= TWO63
        true
      elsif f >= -TWO63
        i <= f.floor.to_i64!
      else
        false
      end
    end

    def lt(f : Float64, i : Int64) : Bool
      return false if f.nan?
      !le(i, f)
    end

    def le(f : Float64, i : Int64) : Bool
      return false if f.nan?
      !lt(i, f)
    end
  end
end
