require "./spec_helper"

describe "Lua language" do
  describe "numbers" do
    it "keeps integers and floats apart" do
      lua("return 1 + 2, 1 + 2.0, 7 / 2, 7 // 2, 7.0 // 2, 2 ^ 2, 3 % 2").should eq([3_i64, 3.0, 3.5, 3_i64, 3.0, 4.0, 1_i64] of V)
      lua("return math.type(1), math.type(1.0), math.type('1')").should eq(["integer", "float", nil] of V)
      lua("return 1 == 1.0, math.maxinteger + 1 == math.mininteger, 2^53 == 2^53 + 1").should eq([true, true, true] of V)
    end

    it "floors integer division and modulo" do
      lua("return -7 // 2, -7 % 3, 7 % -3, -7.5 % 2, 5 // 0.0, math.mininteger // -1").should eq([-4_i64, 2_i64, -2_i64, 0.5, Float64::INFINITY, Int64::MIN] of V)
      lua_error("return 1 // 0").should eq("spec:1: attempt to divide by zero")
      lua_error("return 1 % 0").should eq("spec:1: attempt to perform 'n%0'")
    end

    it "has the bitwise operators" do
      lua("return 3 & 5, 3 | 5, 3 ~ 5, ~5, 1 << 63, 1 << 64, -1 >> 63, 2.0 | 1").should eq([1_i64, 7_i64, 6_i64, -6_i64, Int64::MIN, 0_i64, 1_i64, 3_i64] of V)
      lua_error("return 1.5 | 1").should contain("number has no integer representation")
      lua_error("return '3' | 1").should contain("attempt to perform bitwise operation on a string value")
    end

    it "compares integers and floats exactly" do
      lua("return 9007199254740993 < 9007199254740992.0, math.maxinteger < 2^63, math.mininteger <= -2^63, 1 < 0/0").should eq([false, true, true, false] of V)
    end

    it "converts between strings and numbers" do
      lua("return '10' + 5, '3' * '4', 10 .. 20, 1.5 .. '', -'2'").should eq([15_i64, 12_i64, "1020", "1.5", -2_i64] of V)
      lua("return tonumber('0x10'), tonumber(' 12 '), tonumber('1e2'), tonumber('abc'), tonumber('z', 36), tonumber('0x1p4')").should eq([16_i64, 12_i64, 100.0, nil, 35_i64, 16.0] of V)
      lua("return tostring(1e15), tostring(2^63), tostring(-0.0), tostring(1/0), tostring(3.0), tostring(0.1)").should eq(["1e+15", "9.2233720368548e+18", "-0.0", "inf", "3.0", "0.1"] of V)
      lua_error("return 'a' + 1").should eq("spec:1: attempt to add a 'string' with a 'number'")
    end
  end

  describe "strings" do
    it "are binary safe" do
      lua("return #'a\\0b', ('a\\0b'):byte(2), '\\xff\\x00' .. '\\65', '\\u{20AC}'").should eq([3_i64, 0_i64, "\xFF\u0000A", "€"] of V)
      bytes = lua1("return string.char(255, 0, 254)").as(String).to_slice
      bytes.should eq(Bytes[255, 0, 254])
    end

    it "reads long strings and escapes" do
      lua("return [[\na]], [==[x]]y]==], 'a\\z\n   b', \"a\\\nb\"").should eq(["a", "x]]y", "ab", "a\nb"] of V)
    end
  end

  describe "tables" do
    it "has an array part and a hash part" do
      lua("local t = {1, 2, 3, x = 'y', [10] = 10, [1.0] = 'one'} return #t, t[1], t.x, t[10], t[2^53], t[2.0]").should eq([3_i64, 1_i64, "y", 10_i64, nil, 2_i64] of V)
      lua("local t = {} for i = 10, 1, -1 do t[i] = i end t[#t + 1] = 11 t[#t] = nil return #t").should eq([10_i64] of V)
      lua_error("local t = {} t[nil] = 1").should eq("spec:1: table index is nil")
      lua_error("local t = {} t[0/0] = 1").should eq("spec:1: table index is NaN")
    end

    it "can clear fields during a traversal" do
      lua("local t = {1, 2, 3, a = 1, b = 2} local n = 0 for k in pairs(t) do t[k] = nil n = n + 1 end return n, next(t)").should eq([5_i64, nil] of V)
    end

    it "builds large constructors" do
      items = (1..130).join(", ")
      lua("local t = {#{items}, n = 1} return #t, t[51], t[130], t.n").should eq([130_i64, 51_i64, 130_i64, 1_i64] of V)
    end
  end

  describe "functions" do
    it "returns and adjusts multiple values" do
      lua("local function f() return 1, 2, 3 end local a, b, c, d = f() return a, b, c, d").should eq([1_i64, 2_i64, 3_i64, nil] of V)
      lua("local function f() return 1, 2, 3 end return (f())").should eq([1_i64] of V)
      lua("local function f() return 1, 2, 3 end return \#{f(), f()}, \#{f(), 10}").should eq([4_i64, 2_i64] of V)
      lua("local function v(...) return select('#', ...), ... end return v(nil, nil)").should eq([2_i64, nil, nil] of V)
    end

    it "captures variables per iteration" do
      lua("local f = {} for i = 1, 3 do f[i] = function() return i end end return f[1](), f[2](), f[3]()").should eq([1_i64, 2_i64, 3_i64] of V)
      lua("local function c() local n = 0 return function() n = n + 1 return n end end local a, b = c(), c() return a(), a(), b()").should eq([1_i64, 2_i64, 1_i64] of V)
      lua("local f = {} local i = 0 while i < 2 do i = i + 1 local j = i f[i] = function() j = j + 10 return j end end return f[1](), f[1](), f[2]()").should eq([11_i64, 21_i64, 12_i64] of V)
    end

    it "does not grow the stack for tail calls" do
      lua("local function loop(n) if n == 0 then return 'done' end return loop(n - 1) end return loop(2000000)").should eq(["done"] of V)
    end

    it "limits the depth of ordinary recursion" do
      lua_error("local function f(n) return 1 + f(n + 1) end return f(1)").should contain("stack overflow")
      lua("local function f() return pcall(f) end return (f())").should eq([true] of V)
      lua("local t = setmetatable({}, {__index = function(t, k) return t[k] end}) return pcall(function() return t.x end)")[0].should eq(false)
    end

    it "supports methods and string methods" do
      lua("local o = {n = 1} function o:add(x) self.n = self.n + x return self end return o:add(2):add(3).n, ('abc'):upper(), #('x'):rep(3)").should eq([6_i64, "ABC", 3_i64] of V)
    end
  end

  describe "control flow" do
    it "runs numeric for loops without overflow" do
      lua("local n = 0 for i = math.maxinteger - 2, math.maxinteger do n = n + 1 end return n").should eq([3_i64] of V)
      lua("local s = '' for i = 1, 2, 0.5 do s = s .. i .. ' ' end return s").should eq(["1.0 1.5 2.0 "] of V)
      lua("local n = 0 for i = 10, 1, -3 do n = n + i end for i = 1, 0 do n = 0 end return n").should eq([22_i64] of V)
      lua_error("for i = 1, 10, 0 do end").should eq("spec:1: 'for' step is zero")
    end

    it "supports goto and labels" do
      lua("local s = 0 for i = 1, 10 do if i % 2 == 0 then goto continue end s = s + i ::continue:: end return s").should eq([25_i64] of V)
      lua("local i = 1 ::top:: if i < 5 then i = i + 1 goto top end return i").should eq([5_i64] of V)
      lua_error("goto nowhere").should contain("no visible label 'nowhere'")
      lua_error("do goto skip; local y; ::skip:: y = 1 end").should contain("jumps into the scope of local 'y'")
    end

    it "evaluates and/or lazily" do
      lua("local x = nil return x and x.y or 'd', false or nil, 1 and 2, nil == false").should eq(["d", nil, 2_i64, false] of V)
      lua("local a = 1 a = a == 1 and 'one' or 'other' local b = 5 b = b and b + 1 return a, b").should eq(["one", 6_i64] of V)
    end

    it "swaps in multiple assignment" do
      lua("local a, b = 1, 2 a, b = b, a local t = {1, 2} t[1], t[2] = t[2], t[1] return a, b, t[1], t[2]").should eq([2_i64, 1_i64, 2_i64, 1_i64] of V)
      lua("local i, t = 1, {} i, t[i] = i + 1, 20 return i, t[1]").should eq([2_i64, 20_i64] of V)
    end
  end

  describe "_ENV" do
    it "is the table of globals" do
      lua("x = 1 local _ENV = {y = 2} return x, y").should eq([nil, 2_i64] of V)
      lua("local function f() local _ENV <const> = {z = 7} return z end return f(), _ENV == _G").should eq([7_i64, true] of V)
    end
  end

  describe "metatables" do
    it "dispatches the operator metamethods" do
      source = <<-LUA
        local V = {}
        V.__index = V
        local function new(x) return setmetatable({x = x}, V) end
        V.__add = function(a, b) return new(a.x + b.x) end
        V.__eq = function(a, b) return a.x == b.x end
        V.__lt = function(a, b) return a.x < b.x end
        V.__le = function(a, b) return a.x <= b.x end
        V.__len = function() return 9 end
        V.__concat = function() return "cat" end
        V.__call = function(self, y) return self.x + y end
        V.__tostring = function(self) return "V" .. self.x end
        V.__unm = function(a) return new(-a.x) end
        function V:double() return self.x * 2 end
        local a, b = new(1), new(2)
        return (a + b).x, a == new(1), a < b, a >= b, #a, a .. "s", 1 .. a, a(10), tostring(a), (-a).x, a:double()
      LUA
      lua(source).should eq([3_i64, true, true, false, 9_i64, "cat", "cat", 11_i64, "V1", -1_i64, 2_i64] of V)
    end

    it "follows __index and __newindex chains" do
      lua("local base = {greet = 'hi'} local leaf = setmetatable({}, {__index = setmetatable({}, {__index = base})}) return leaf.greet, leaf.nope").should eq(["hi", nil] of V)
      lua("local store = {} local p = setmetatable({}, {__newindex = store}) p.k = 'v' return rawget(p, 'k'), store.k").should eq([nil, "v"] of V)
      lua("local t = setmetatable({}, {__index = function(t, k) return k .. '!' end}) return t.a, t[1]").should eq(["a!", "1!"] of V)
    end

    it "honours __pairs and __metatable" do
      lua("local t = setmetatable({}, {__pairs = function(t) return function(_, k) if not k then return 1, 'one' end end, t, nil end}) for k, v in pairs(t) do return k, v end").should eq([1_i64, "one"] of V)
      lua("local t = setmetatable({}, {__metatable = 'locked'}) return getmetatable(t), pcall(setmetatable, t, {})").should eq(["locked", false, "cannot change a protected metatable"] of V)
    end

    it "refuses __gc" do
      lua_error("return setmetatable({}, {__gc = function() end})").should contain("__gc metamethod is not allowed")
    end
  end

  describe "errors" do
    it "names the variable in the message" do
      lua_error("local x return x.y").should eq("spec:1: attempt to index a nil value (local 'x')")
      lua_error("return undefined()").should eq("spec:1: attempt to call a nil value (global 'undefined')")
      lua_error("local t = {} return t.a.b").should eq("spec:1: attempt to index a nil value (field 'a')")
      lua_error("local t = {} t:nope()").should eq("spec:1: attempt to call a nil value (method 'nope')")
      lua_error("return 1 < {}").should eq("spec:1: attempt to compare number with table")
      lua_error("return {} .. 'x'").should eq("spec:1: attempt to concatenate a table value")
    end

    it "reports the line" do
      lua_error("local a = 1\nlocal b = 2\nerror('here')").should eq("spec:3: here")
      lua_error("local function f() error('up', 2) end\nf()").should eq("spec:2: up")
      lua_error("error('plain', 0)").should eq("plain")
    end

    it "catches errors with pcall and xpcall" do
      lua("return pcall(error, 'x')").should eq([false, "x"] of V)
      lua("return select(2, pcall(error, {code = 42})).code").should eq([42_i64] of V)
      lua("return xpcall(function() error('x', 0) end, function(m) return 'handled ' .. m end)").should eq([false, "handled x"] of V)
      lua("return pcall(function(a, b) return a + b end, 1, 2)").should eq([true, 3_i64] of V)
    end

    it "rejects malformed source" do
      lua_error("return 1 +").should eq("spec:1: unexpected symbol near <eof>")
      lua_error("x = = 1").should eq("spec:1: unexpected symbol near '='")
      lua_error("local x <const> = 1 x = 2").should contain("attempt to assign to const variable 'x'")
      lua_error("break").should contain("break outside loop")
      lua_error("return " + "(" * 300 + "1" + ")" * 300).should contain("too many syntax levels")
      lua_error("return " + "1 + " * 5000 + "1 .. x" + ".y" * 5000).should contain("too many syntax levels")
    end
  end
end
