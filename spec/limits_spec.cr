require "./spec_helper"

private def limited(time : Time::Span = Time::Span::ZERO, memory : Int64 = 64_i64 * 1024 * 1024) : Lua::Limits
  Lua::Limits.new(time_limit: time, memory: memory)
end

describe "Lua resource limits" do
  describe "time limit" do
    it "stops a loop" do
      started = Time.instant
      expect_raises(Lua::TimeoutError) { lua("while true do end", limited(30.milliseconds)) }
      (Time.instant - started).should be < 1.second
    end

    it "goes through pcall and xpcall" do
      expect_raises(Lua::TimeoutError) do
        lua("while true do pcall(function() while true do end end) end", limited(30.milliseconds))
      end
      expect_raises(Lua::TimeoutError) do
        lua("return xpcall(function() while true do end end, function() return 'caught' end)", limited(30.milliseconds))
      end
    end

    it "stops long library calls" do
      expect_raises(Lua::TimeoutError) do
        lua("local s = string.rep('a', 1000000) while true do s:find('a*a*a*a*a*b') end", limited(30.milliseconds))
      end
      expect_raises(Lua::TimeoutError) do
        lua("local a = string.rep('x', 4000000) local b = a .. '' local n = 0 while true do if a == b then n = n + 1 end end", limited(30.milliseconds))
      end
      expect_raises(Lua::TimeoutError) do
        lua("local t = setmetatable({}, {__len = function() return math.maxinteger end, __index = function() return '' end}) table.concat(t)", limited(30.milliseconds))
      end
    end

    it "lets other fibers run meanwhile" do
      ticks = 0
      done = false
      spawn do
        until done
          ticks += 1
          sleep 1.millisecond
        end
      end
      expect_raises(Lua::TimeoutError) { lua("while true do end", limited(100.milliseconds)) }
      done = true
      ticks.should be > 10
    end
  end

  describe "memory limit" do
    it "stops a script that creates too much" do
      expect_raises(Lua::MemoryLimitError, "not enough memory") do
        lua("local s = string.rep('a', 1024 * 1024) return string.rep(s, 100)")
      end
      expect_raises(Lua::MemoryLimitError) do
        lua("local t = {} for i = 1, 1e9 do t[i] = i end", limited(10.seconds, 1024_i64 * 1024))
      end
      expect_raises(Lua::MemoryLimitError) do
        lua("local s = 'x' while true do s = s .. s end", limited(10.seconds, 1024_i64 * 1024))
      end
      expect_raises(Lua::MemoryLimitError) do
        lua("return pcall(string.rep, 'x', 1e9)", limited(10.seconds, 1024_i64 * 1024))
      end
    end

    it "does not count work that creates nothing" do
      lua("local n = 0 for i = 1, 3000000 do n = n + 1 end return n", limited(10.seconds, 64_i64 * 1024)).should eq([3_000_000_i64] of V)
    end
  end

  describe "source" do
    it "refuses oversized and binary chunks" do
      expect_raises(Lua::SyntaxError, "exceeds maximum allowed size") { Lua.compile("return '" + "a" * (1024 * 1024) + "'") }
      expect_raises(Lua::SyntaxError, "binary chunk") { Lua.compile("\eLua") }
    end
  end

  describe Lua::Cache do
    it "evicts the least recently used chunks by size" do
      one = Lua.compile("return 1")
      cache = Lua::Cache.new(max_bytes: one.bytes * 2 + 10)
      cache.fetch("a", "return 1")
      cache.fetch("b", "return 2")
      cache["a"]?.should_not be_nil
      cache.fetch("c", "return 3")
      cache.has_key?("a").should be_true
      cache.has_key?("b").should be_false
      cache.has_key?("c").should be_true
      cache.bytes.should be <= cache.max_bytes
      expect_raises(Lua::SyntaxError) { cache.fetch("bad", "return +") }
      cache.has_key?("bad").should be_false
    end

    it "shares one prototype between VMs" do
      proto = Lua::Cache.new.fetch("k", "counter = (counter or 0) + 1 return counter")
      Lua::VM.new.run(proto).should eq([1_i64] of V)
      Lua::VM.new.run(proto).should eq([1_i64] of V)
    end
  end
end
