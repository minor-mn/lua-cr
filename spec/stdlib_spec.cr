require "./spec_helper"

describe "Lua standard library" do
  describe "base" do
    it "exposes only the sandboxed globals" do
      lua("return _VERSION, type(unpack), type(load), _G._G == _G").should eq(["Lua 5.4", "function", "function", true] of V)
      lua("return io, os, debug, require, dofile, loadfile, print, collectgarbage, coroutine, package, string.dump").should eq([nil] * 11)
    end

    it "has select, unpack and the raw functions" do
      lua("return select('#', 1, nil), select(-1, 1, 2, 3), unpack({1, 2, 3}, 2)").should eq([2_i64, 3_i64, 2_i64, 3_i64] of V)
      lua("local t = setmetatable({}, {__index = function() return 1 end, __len = function() return 5 end}) return rawget(t, 'x'), rawlen(t), rawequal(t, t), rawset(t, 'k', 2).k").should eq([nil, 0_i64, true, 2_i64] of V)
      lua("local t = setmetatable({}, {__len = function() return 3 end, __index = function(_, i) return i * 10 end}) return table.unpack(t)").should eq([10_i64, 20_i64, 30_i64] of V)
    end

    it "iterates with pairs, ipairs and next" do
      lua("local s = 0 for i, v in ipairs({1, 2, nil, 4}) do s = s + v end return s").should eq([3_i64] of V)
      lua("local s = 0 for k, v in pairs({a = 1, b = 2, 10}) do s = s + v end return s, next({})").should eq([13_i64, nil] of V)
    end

    it "loads only source text" do
      lua("return load('return 1 + 1')()").should eq([2_i64] of V)
      lua("local env = {} load('x = 5', 'c', 't', env)() return env.x, x").should eq([5_i64, nil] of V)
      lua("return load('return 1 +')").should eq([nil, "[string \"return 1 +\"]:1: unexpected symbol near <eof>"] of V)
      lua("return load('\\27Lua')").should eq([nil, "attempt to load a binary chunk (mode is 't')"] of V)
      lua("local parts, i = {'return ', '42'}, 0 return load(function() i = i + 1 return parts[i] end)()").should eq([42_i64] of V)
    end

    it "converts with tostring and tonumber" do
      lua("return tostring(nil), tostring(true), tostring(setmetatable({}, {__tostring = function() return 'T' end}))").should eq(["nil", "true", "T"] of V)
      lua("return tonumber('ff', 16), tonumber('8', 8), tonumber('1e1', 10), tonumber({})").should eq([255_i64, nil, nil, nil] of V)
    end
  end

  describe "string" do
    it "has the basic functions" do
      lua("return ('hello'):sub(2, -2), ('hello'):sub(-3), ('Hi'):upper(), ('Hi'):lower(), ('abc'):reverse(), ('ab'):rep(3, '-'), ('A'):byte(), string.char(72, 105)").should eq(["ell", "llo", "HI", "hi", "cba", "ab-ab-ab", 65_i64, "Hi"] of V)
    end

    it "formats" do
      lua("return string.format('%5.2f|%d|%s|%x|%5s|%-5s|%05d|%c|%%', 3.14159, 42, 'hi', 255, 'a', 'b', 42, 65)").should eq([" 3.14|42|hi|ff|    a|b    |00042|A|%"] of V)
      lua("return string.format('%q', 'a\"b\\n'), string.format('%s %s', 1, 1.0), string.format('%g', 1e20)").should eq(["\"a\\\"b\\\n\"", "1 1.0", "1e+20"] of V)
      lua_error("return string.format('%d', 1.5)").should contain("number has no integer representation")
    end

    it "matches patterns" do
      lua("return ('hello world'):find('o w'), ('a.b'):find('.', 1, true), ('hello'):match('(h)(e)'), ('  x  '):match('^%s*(.-)%s*$')").should eq([5_i64, 2_i64, "h", "x"] of V)
      lua("return ('2024-01-15'):match('(%d+)-(%d+)-(%d+)')").should eq(["2024", "01", "15"] of V)
      lua("return ('f(a(b)c)d'):match('%b()'), ('THE (quick) fox'):gsub('%f[%a]%a+', 'W')").should eq(["(a(b)c)", "W (W) W", 3_i64] of V)
      lua("local w = {} for x in ('one two  three'):gmatch('%S+') do w[#w + 1] = x end return #w, w[3]").should eq([3_i64, "three"] of V)
    end

    it "packs and unpacks binary data" do
      lua("return string.pack('<i4 >I2 z s1', -2, 258, 'ab', 'cd') == '\\254\\255\\255\\255\\1\\2ab\\0\\2cd'").should eq([true] of V)
      lua("return string.unpack('<i4 >I2 z s1', string.pack('<i4 >I2 z s1', -2, 258, 'ab', 'cd'))").should eq([-2_i64, 258_i64, "ab", "cd", 13_i64] of V)
      lua("return string.unpack('<d', string.pack('<d', 1.5)), string.packsize('<!8 b d'), #string.pack('<!4 b i4', 1, 2)").should eq([1.5, 16_i64, 8_i64] of V)
      lua_error("return string.pack('b', 200)").should contain("integer overflow")
      lua_error("return string.unpack('i4', 'abc')").should contain("data string too short")
      lua_error("return string.packsize('z')").should contain("variable-length format")
    end

    it "substitutes with gsub" do
      lua("return ('hello world'):gsub('o', '0')").should eq(["hell0 w0rld", 2_i64] of V)
      lua("return ('abc'):gsub('%w', '%0%0'), ('$a $b'):gsub('%$(%w+)', {a = 1}), ('abc'):gsub('.', function(c) return c:upper() end)").should eq(["aabbcc", "1 $b", "ABC", 3_i64] of V)
      lua("return ('abc'):gsub('', '-'), ('hello'):gsub('l', 'L', 1)").should eq(["-a-b-c-", "heLlo", 1_i64] of V)
      lua_error("return ('abc'):find('(')").should contain("unfinished capture")
      lua_error("return ('abc'):gsub('b', '%2')").should contain("invalid capture index %2")
    end
  end

  describe "table" do
    it "inserts, removes and moves" do
      lua("local t = {1, 2, 3} table.insert(t, 4) table.insert(t, 1, 0) return table.concat(t, ','), table.remove(t), table.remove(t, 1), #t").should eq(["0,1,2,3,4", 4_i64, 0_i64, 3_i64] of V)
      lua("return table.concat(table.move({1, 2, 3}, 2, 3, 1), ','), table.concat({1, 2.5, 'x'}), table.pack(1, nil).n").should eq(["2,3,3", "12.5x", 2_i64] of V)
      lua_error("table.insert({}, 5, 1)").should contain("position out of bounds")
    end

    it "sorts" do
      lua("local t = {5, 2, 8, 1} table.sort(t) local a = table.concat(t, ' ') table.sort(t, function(x, y) return x > y end) return a, table.concat(t, ' ')").should eq(["1 2 5 8", "8 5 2 1"] of V)
      lua_error("table.sort({3, 'a', 1})").should contain("attempt to compare")
      # A comparison function that lies must not hang or crash.
      lua("local t = {} for i = 1, 100 do t[i] = i end table.sort(t, function() return true end) return #t").should eq([100_i64] of V)
    end
  end

  describe "math" do
    it "has the numeric functions" do
      lua("return math.floor(3.7), math.ceil(3.2), math.max(1, 5, 3), math.min(2, 0.5), math.abs(-3), math.sqrt(16), math.fmod(-7, 3), math.tointeger(3.0), math.ult(1, -1)").should eq([3_i64, 4_i64, 5_i64, 0.5, 3_i64, 4.0, -1_i64, 3_i64, true] of V)
      lua("return math.huge, math.maxinteger, math.mininteger, math.pi > 3.14").should eq([Float64::INFINITY, Int64::MAX, Int64::MIN, true] of V)
    end

    it "has a random generator that starts the same in every VM" do
      first = lua("return math.random(), math.random(10), math.random(5, 7)")
      first.should eq(lua("return math.random(), math.random(10), math.random(5, 7)"))
      lua("for i = 1, 1000 do local r = math.random(3, 5) if r < 3 or r > 5 then return false end end return true").should eq([true] of V)
      lua("math.randomseed(42) local a = math.random(1000) math.randomseed(42) return a == math.random(1000)").should eq([true] of V)
    end
  end

  describe "frozen library tables" do
    it "cannot be modified" do
      lua_error("string.sub = nil").should contain("readonly")
      lua_error("rawset(table, 'insert', 1)").should contain("readonly")
      lua_error("math.pi = 3").should contain("readonly")
      lua_error("getmetatable('').__index = {}").should contain("readonly")
      lua_error("setmetatable(string, {})").should contain("readonly")
      lua("return ('hello'):sub(1, 2)").should eq(["he"] of V)
    end

    it "keeps globals of one VM away from the next" do
      lua("leaked = 1 pcall = nil return leaked").should eq([1_i64] of V)
      lua("return leaked, type(pcall)").should eq([nil, "function"] of V)
    end
  end
end
