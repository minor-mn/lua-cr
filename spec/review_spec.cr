require "./spec_helper"

private KIB = 1024_i64
private MIB = 1024 * KIB

private def limits(memory : Int64 = 67_108_864_i64, time : Time::Span = 10.seconds) : Lua::Limits
  Lua::Limits.new(time_limit: time, memory: memory)
end

# Runs a script that must hit the memory limit, and returns how far over the
# limit the counter went: what was created before the script was stopped.
private def overshoot(source : String, memory : Int64) : Int64
  vm = Lua::VM.new(limits(memory))
  expect_raises(Lua::MemoryLimitError) { vm.run(Lua.compile(source, "@spec")) }
  vm.budget.used - memory
end

describe "Lua hardening" do
  describe "integer arguments at the limits" do
    it "raises Lua errors, not host exceptions" do
      lua_error("return select(math.mininteger, 1)").should contain("index out of range")
      lua("return select(-1, 1, 2), select(math.maxinteger, 1)").should eq([2_i64] of V)
      lua("return ('hello'):gmatch('.', math.maxinteger)()").should eq([nil] of V)
      lua("return ('hello'):gmatch('.', math.mininteger)()").should eq(["h"] of V)
      lua_error("return table.remove({}, math.mininteger)").should contain("position out of bounds")
      lua_error("return table.remove({1, 2}, math.maxinteger)").should contain("position out of bounds")
      lua("return #string.rep('', math.maxinteger), #string.rep('', math.maxinteger, '')").should eq([0_i64, 0_i64] of V)
    end
  end

  describe "memory budget" do
    it "counts the extra arguments of vararg functions" do
      source = <<-LUA
        local args = {}
        for i = 1, 10000 do args[i] = i end
        local function f(n, ...)
          if n == 0 then return 0 end
          return 1 + f(n - 1, ...)
        end
        return f(15000, table.unpack(args))
        LUA
      overshoot(source, 64 * MIB).should be < MIB
    end

    it "does not count varargs again once their function returned" do
      source = "local function f(...) return select('#', ...) end local n = 0 for i = 1, 2000000 do n = n + f(i, i, i) end return n"
      lua(source, limits(256 * KIB)).should eq([6_000_000_i64] of V)
    end

    it "counts the stack and the captured locals" do
      expect_raises(Lua::MemoryLimitError) do
        lua("local function f(n) local a, b, c, d, e, g, h, i = n if n == 0 then return 0 end return 1 + f(n - 1) end return f(19000)", limits(256 * KIB))
      end
    end

    it "counts the array part a table constructor reserves" do
      constructor = "{" + "nil," * 4096 + "}"
      overshoot("local keep = {} for i = 1, 100000 do keep[i] = #{constructor} end", 8 * MIB).should be < MIB
    end

    it "does not count a slot that is pushed and popped again" do
      lua("local t = {} for i = 1, 3000000 do t[1] = i t[1] = nil end return #t", limits(256 * KIB)).should eq([0_i64] of V)
      lua("local t = {} for i = 1, 300000 do t[#t + 1] = i t[#t + 1] = i t[#t] = nil t[#t] = nil end return #t", limits(256 * KIB)).should eq([0_i64] of V)
    end

    it "reuses the hash part when keys come and go" do
      lua("local t = {} for i = 1, 1000000 do t[i + 0.5] = true t[i + 0.5] = nil end return next(t)", limits(256 * KIB)).should eq([nil] of V)
      source = <<-LUA
        local t, order = {}, {}
        for i = 1, 100 do t['k' .. i] = i end
        for i = 1, 100, 2 do t['k' .. i] = nil end
        for i = 101, 400 do t['k' .. i] = i end
        for i = 101, 400, 3 do t['k' .. i] = nil end
        local count, sum = 0, 0
        for k, v in pairs(t) do
          count, sum = count + 1, sum + v
          if t[k] ~= v or k ~= 'k' .. v then return false end
          order[count] = v
        end
        for i = 2, count do if order[i] <= order[i - 1] then return 'unordered' end end
        return count, sum
        LUA
      expected = ((2..100).step(2).to_a + (101..400).reject { |i| (i - 101) % 3 == 0 })
      lua(source).should eq([expected.size.to_i64, expected.sum.to_i64] of V)
    end

    it "stops string.format, string.pack and string.gsub while they build their result" do
      piece = "local s = string.rep('x', 4 * 1024 * 1024) "
      twenty = (["s"] * 20).join(", ")
      overshoot(piece + "return string.format(string.rep('%s', 20), #{twenty})", 32 * MIB).should be < 5 * MIB
      overshoot(piece + "return string.format(string.rep('%q', 20), #{twenty})", 32 * MIB).should be < 17 * MIB
      overshoot(piece + "return string.pack(string.rep('s', 20), #{twenty})", 32 * MIB).should be < 5 * MIB
      overshoot(piece + "return string.pack(string.rep('z', 20), #{twenty})", 32 * MIB).should be < 5 * MIB
      overshoot(piece + "return string.gsub(string.rep('a', 20), 'a', s)", 32 * MIB).should be < 5 * MIB
      overshoot(piece + "return string.gsub(string.rep('a', 20), 'a', function() return s end)", 32 * MIB).should be < 5 * MIB
    end

    it "stops load as soon as a reader function returned too much" do
      source = <<-LUA
        local calls = 0
        local piece = string.rep(' ', 64 * 1024)
        local f, message = load(function() calls = calls + 1 return piece end)
        return f, message, calls
        LUA
      lua(source).should eq([nil, "script exceeds maximum allowed size (1048576 bytes)", 17_i64] of V)
      lua("return load(string.rep(' ', 1024 * 1024 + 1))").should eq([nil, "script exceeds maximum allowed size (1048576 bytes)"] of V)
    end
  end

  describe "time limit" do
    it "cannot be outrun by keys made to collide in a table" do
      # These collide in a table whose hash is a plain multiplication.
      source = <<-LUA
        local t, u = {}, {}
        for i = 1, 200000 do t[(i << 46) * 0xF1DE83E19937733D] = i end
        for i = 1, 200000 do u[i << 40] = i end
        local n = 0
        for k, v in pairs(t) do n = n + 1 end
        for k, v in pairs(u) do n = n + 1 end
        return n
        LUA
      started = Time.instant
      lua(source).should eq([400_000_i64] of V)
      (Time.instant - started).should be < 2.seconds
    end

    it "keeps the order of pairs independent of the hash" do
      lua("local t, s = {}, '' for i = 1, 9 do t[i * 1000003] = i end for k, v in pairs(t) do s = s .. v end return s").should eq(["123456789"] of V)
    end

    {
      "string.byte"   => "local s = string.rep('x', 400000) while true do string.byte(s, 1, 400000) end",
      "varargs"       => "local s = string.rep('x', 400000) local function f(...) return ... end while true do f(string.byte(s, 1, 400000)) end",
      "select"        => "local s = string.rep('x', 400000) local function f(...) while true do select(2, ...) end end f(string.byte(s, 1, 400000))",
      "table.pack"    => "local s = string.rep('x', 400000) local function f(...) while true do pcall(select, 2, ...) end end f(string.byte(s, 1, 400000))",
      "string.rep ''" => "while true do string.rep('', math.maxinteger) end",
    }.each do |name, source|
      it "stops a loop around #{name} in time" do
        started = Time.instant
        expect_raises(Lua::TimeoutError) { lua(source, limits(time: 50.milliseconds)) }
        (Time.instant - started).should be < 500.milliseconds
      end
    end
  end

  describe "compatibility" do
    it "reports an invalid key to next as Lua does" do
      lua_error("next({}, 'x')").should eq("invalid key to 'next'")
      lua_error("for k in next, {}, 'x' do end").should eq("invalid key to 'next'")
    end

    it "refuses a label that is visible from an enclosing block" do
      expect_raises(Lua::SyntaxError, "label 'a' already defined on line 1") { Lua.compile("do ::a:: do ::a:: end end") }
      Lua.compile("do ::a:: end do ::a:: end")
    end

    it "reads hexadecimal floats with very many digits" do
      lua("return 0x1#{"0" * 300}p-1200, 0x#{"0" * 400}1p4, 0x.#{"0" * 300}1p1204, tonumber('0x1#{"0" * 300}p-1200')").should eq([2.0**0, 16.0, 1.0, 1.0] of V)
      lua("return 0x1#{"f" * 40}p0 == 0x2p160, 0x.8p1, 0xA.8p0").should eq([true, 1.0, 10.5] of V)
    end

    it "checks the message handler of xpcall before the call" do
      lua_error("return xpcall(function() return 1 end, nil)").should contain("bad argument #2 to 'xpcall' (function expected, got nil)")
      lua_error("return xpcall(function() return 1 end)").should contain("bad argument #2 to 'xpcall' (function expected, got no value)")
      lua("return xpcall(function() error('x', 0) end, function(m) return m .. '!' end)").should eq([false, "x!"] of V)
    end
  end

  describe "defense in depth" do
    it "does not show heap addresses" do
      vm = Lua::VM.new
      table = vm.new_table
      vm.globals.set_str("t", table)
      shown = vm.run(Lua.compile("return tostring(t), tostring(t), tostring({}), tostring(print or type)")).map(&.as(String))
      shown[0].should match(/\Atable: 0x[0-9a-f]{16}\z/)
      shown[0].should eq(shown[1])
      shown[0].should_not eq(shown[2])
      shown[3].should match(/\Afunction: 0x[0-9a-f]{16}\z/)
      shown[0].should_not contain(table.object_id.to_s(16))
      other = Lua::VM.new
      other.globals.set_str("t", table)
      other.run(Lua.compile("return tostring(t)")).should_not eq([shown[0]] of V)
    end

    it "does not keep a chunk larger than the cache" do
      proto = Lua.compile("return 1")
      cache = Lua::Cache.new(max_bytes: proto.bytes - 1)
      cache["a"] = proto
      cache.size.should eq(0)
      cache.bytes.should eq(0)
      limited = Lua::Cache.new(max_entries: 2)
      %w(a b c).each { |key| limited.fetch(key, "return 1") }
      limited.size.should eq(2)
      limited.has_key?("a").should be_false
    end
  end
end
