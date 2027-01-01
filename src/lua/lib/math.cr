module Lua
  module Lib
    private def self.rotl(x : UInt64, n : Int32) : UInt64
      (x << n) | (x >> (64 - n))
    end

    # xoshiro256**, as in Lua 5.4. The state lives in the VM, so every execution
    # starts from the same seed and scripts stay deterministic.
    private def self.random_next(vm : VM) : UInt64
      state = vm.rng_state
      s0, s1, s2, s3 = state[0], state[1], state[2], state[3]
      result = rotl(s1 &* 5, 7) &* 9
      shifted = s1 << 17
      s2 ^= s0
      s3 ^= s1
      s1 ^= s2
      s0 ^= s3
      s2 ^= shifted
      s3 = rotl(s3, 45)
      vm.rng_state = StaticArray[s0, s1, s2, s3]
      result
    end

    private def self.random_seed(vm : VM, first : UInt64, second : UInt64) : Nil
      vm.rng_state = StaticArray[first, 0xff_u64, second, 0_u64]
      16.times { random_next(vm) }
    end

    # A uniform integer in 0..limit.
    private def self.random_project(vm : VM, random : UInt64, limit : UInt64) : UInt64
      return random & limit if limit & (limit &+ 1) == 0
      mask = limit
      mask |= mask >> 1
      mask |= mask >> 2
      mask |= mask >> 4
      mask |= mask >> 8
      mask |= mask >> 16
      mask |= mask >> 32
      while (random &= mask) > limit
        random = random_next(vm)
      end
      random
    end

    private def self.float_to_value(float : Float64) : Value
      Num.float_to_int?(float) || float
    end

    MATH = begin
      t = Table.new
      t.set_str("pi", Math::PI)
      t.set_str("huge", Float64::INFINITY)
      t.set_str("maxinteger", Int64::MAX)
      t.set_str("mininteger", Int64::MIN)

      fn(t, "abs") do |a|
        case value = a.num(1)
        in Int64   then a.ret(value < 0 ? 0_i64 &- value : value)
        in Float64 then a.ret(value.abs)
        end
      end

      fn(t, "floor") do |a|
        case value = a.num(1)
        in Int64   then a.ret(value)
        in Float64 then a.ret(float_to_value(value.floor))
        end
      end

      fn(t, "ceil") do |a|
        case value = a.num(1)
        in Int64   then a.ret(value)
        in Float64 then a.ret(float_to_value(value.ceil))
        end
      end

      fn(t, "sqrt") { |a| a.ret(Math.sqrt(a.float(1))) }
      fn(t, "sin") { |a| a.ret(Math.sin(a.float(1))) }
      fn(t, "cos") { |a| a.ret(Math.cos(a.float(1))) }
      fn(t, "tan") { |a| a.ret(Math.tan(a.float(1))) }
      fn(t, "asin") { |a| a.ret(Math.asin(a.float(1))) }
      fn(t, "acos") { |a| a.ret(Math.acos(a.float(1))) }
      fn(t, "exp") { |a| a.ret(Math.exp(a.float(1))) }

      fn(t, "atan") do |a|
        y = a.float(1)
        x = a[2].nil? ? 1.0 : a.float(2)
        a.ret(Math.atan2(y, x))
      end

      fn(t, "log") do |a|
        x = a.float(1)
        if a[2].nil?
          a.ret(Math.log(x))
        else
          base = a.float(2)
          if base == 2.0
            a.ret(Math.log2(x))
          elsif base == 10.0
            a.ret(Math.log10(x))
          else
            a.ret(Math.log(x) / Math.log(base))
          end
        end
      end

      fn(t, "fmod") do |a|
        x = a.num(1)
        y = a.num(2)
        if x.is_a?(Int64) && y.is_a?(Int64)
          a.arg_error(2, "zero") if y == 0
          a.ret(y == -1 ? 0_i64 : x.remainder(y))
        else
          a.ret(LibLuaMath.fmod(x.to_f64, y.to_f64))
        end
      end

      fn(t, "modf") do |a|
        value = a.float(1)
        if value.infinite?
          a.ret(value, 0.0)
        elsif value.nan?
          a.ret(value, value)
        else
          whole = value < 0 ? value.ceil : value.floor
          a.ret(float_to_value(whole), value - whole)
        end
      end

      fn(t, "tointeger") do |a|
        value = a.any(1)
        a.ret(Num.to_int?(value))
      end

      fn(t, "type") do |a|
        case a.any(1)
        when Int64   then a.ret("integer")
        when Float64 then a.ret("float")
        else              a.ret(nil)
        end
      end

      fn(t, "ult") do |a|
        a.ret(a.int(1).to_u64! < a.int(2).to_u64!)
      end

      fn(t, "min") do |a|
        best = a.num(1).as(Value)
        (2..a.size).each do |index|
          candidate = a.num(index).as(Value)
          best = candidate if a.vm.less_than(candidate, best)
        end
        a.ret(best)
      end

      fn(t, "max") do |a|
        best = a.num(1).as(Value)
        (2..a.size).each do |index|
          candidate = a.num(index).as(Value)
          best = candidate if a.vm.less_than(best, candidate)
        end
        a.ret(best)
      end

      fn(t, "random") do |a|
        vm = a.vm
        random = random_next(vm)
        case a.size
        when 0
          next a.ret((random >> 11).to_f64 * (0.5 / (1_u64 << 52)))
        when 1
          low = 1_i64
          high = a.int(1)
          next a.ret(random.to_i64!) if high == 0
        when 2
          low = a.int(1)
          high = a.int(2)
        else
          a.error("wrong number of arguments")
        end
        a.arg_error(a.size, "interval is empty") unless low <= high
        a.ret((random_project(vm, random, high.to_u64! &- low.to_u64!) &+ low.to_u64!).to_i64!)
      end

      fn(t, "randomseed") do |a|
        if a.size == 0
          random_seed(a.vm, 0_u64, 0_u64)
        else
          first = a.num(1)
          seed = first.is_a?(Int64) ? first.to_u64! : first.unsafe_as(UInt64)
          random_seed(a.vm, seed, a.opt_int(2, 0_i64).to_u64!)
        end
        a.ret
      end

      t.freeze
    end
  end
end
