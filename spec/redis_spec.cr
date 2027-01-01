require "./spec_helper"

private class Busy < Lua::Interrupt
end

private def list(values : Array(String)) : Lua::Redis::Reply
  replies = [] of Lua::Redis::Reply
  values.each { |value| replies << value }
  replies
end

# Runs a script against a tiny key-value store and returns its reply.
private def redis(source : String, keys = [] of String, argv = [] of String, store = {} of String => String,
                  limits = Lua::Limits.new(time_limit: 10.seconds)) : Lua::Redis::Reply
  vm = Lua::VM.new(limits)
  Lua::Redis.install(vm) do |command|
    case command[0].upcase
    when "SET"
      store[command[1]] = command[2]
      Lua::Redis::Status.new("OK").as(Lua::Redis::Reply)
    when "GET"  then store[command[1]]?.as(Lua::Redis::Reply)
    when "INCR" then (store[command[1]] = ((store[command[1]]? || "0").to_i64 + 1).to_s).to_i64.as(Lua::Redis::Reply)
    when "KEYS" then list(store.keys)
    when "ECHO" then list(command[1..])
    when "BUSY" then raise Busy.new("busy")
    else             Lua::Redis::ErrorReply.new("ERR Unknown Redis command called from script").as(Lua::Redis::Reply)
    end
  end
  vm.globals.set_str("KEYS", Lua::Redis.string_table(vm, keys))
  vm.globals.set_str("ARGV", Lua::Redis.string_table(vm, argv))
  begin
    Lua::Redis.to_reply(vm, vm.run(Lua.compile(source, "@user_script"))[0]?)
  rescue ex : Lua::ScriptError
    Lua::Redis.error_reply(ex)
  end
end

describe Lua::Redis do
  it "converts replies to Lua and back" do
    reply = redis("return {1, 'a', {2}, redis.status_reply('FINE'), false, 3.7, true}").as(Array)
    reply.should eq([1_i64, "a", ([2_i64] of Lua::Redis::Reply).as(Lua::Redis::Reply), Lua::Redis::Status.new("FINE"), nil, 3_i64, 1_i64] of Lua::Redis::Reply)
    redis("return redis.call('GET', KEYS[1])", ["missing"]).should be_nil
    redis("return redis.call('GET', KEYS[1]) == false", ["missing"]).should eq(1)
    redis("return redis.call('SET', KEYS[1], ARGV[1]).ok", ["k"], ["v"]).should eq("OK")
    redis("redis.call('SET', 'a', '1') redis.call('SET', 'b', '2') return redis.call('KEYS')").should eq(["a", "b"] of Lua::Redis::Reply)
    redis("return {1, 2, nil, 4}").should eq([1_i64, 2_i64] of Lua::Redis::Reply)
    redis("return nil").should be_nil
    redis("return 'x'").should eq("x")
    redis("return {err = 'MY failure'}").should eq(Lua::Redis::ErrorReply.new("MY failure"))
    redis("return redis.error_reply('E1')").should eq(Lua::Redis::ErrorReply.new("E1"))
  end

  it "passes numbers as Redis does" do
    redis("return redis.call('ECHO', 1, 1.5, 10 / 2, -0.25, 'x')").should eq(["1", "1.5", "5", "-0.25", "x"] of Lua::Redis::Reply)
    redis("return redis.pcall('ECHO', {})").should eq(Lua::Redis::ErrorReply.new("ERR Lua redis lib command arguments must be strings or integers"))
    redis("return redis.pcall()").as(Lua::Redis::ErrorReply).message.should contain("at least one argument")
  end

  it "raises command errors from call and returns them from pcall" do
    redis("return redis.call('NOPE')").should eq(Lua::Redis::ErrorReply.new("ERR Unknown Redis command called from script"))
    redis("local r = redis.pcall('NOPE') return r.err").should eq("ERR Unknown Redis command called from script")
    redis("local ok, e = pcall(redis.call, 'NOPE') return {tostring(ok), e.err}").should eq(["false", "ERR Unknown Redis command called from script"] of Lua::Redis::Reply)
    redis("error('boom')").should eq(Lua::Redis::ErrorReply.new("ERR user_script:1: boom"))
    redis("return nothere.x").as(Lua::Redis::ErrorReply).message.should contain("attempt to index a nil value (global 'nothere')")
  end

  it "keeps writes and state per call" do
    store = {} of String => String
    redis("return redis.call('INCR', KEYS[1])", ["n"], store: store).should eq(1)
    redis("return redis.call('INCR', KEYS[1])", ["n"], store: store).should eq(2)
    redis("leaked = ARGV[1] return leaked", argv: ["s"]).should eq("s")
    redis("return leaked").should be_nil
  end

  it "freezes the redis table" do
    redis("redis.call = nil").as(Lua::Redis::ErrorReply).message.should contain("readonly")
    redis("rawset(redis, 'call', function() end)").as(Lua::Redis::ErrorReply).message.should contain("readonly")
    redis("return {redis.LOG_DEBUG, redis.LOG_VERBOSE, redis.LOG_NOTICE, redis.LOG_WARNING, redis.log(redis.LOG_NOTICE, 'x')}").should eq([0_i64, 1_i64, 2_i64, 3_i64] of Lua::Redis::Reply)
  end

  it "lets the host stop the script through pcall" do
    expect_raises(Busy) { redis("return pcall(redis.call, 'BUSY')") }
    expect_raises(Busy) { redis("return redis.pcall('BUSY')") }
    expect_raises(Lua::TimeoutError) do
      redis("while true do redis.pcall('GET', 'k') end", limits: Lua::Limits.new(time_limit: 30.milliseconds))
    end
  end

  it "reads the returned table raw" do
    redis("return setmetatable({10, 20}, {__index = function() error('boom') end})").should eq([10_i64, 20_i64] of Lua::Redis::Reply)
    redis("error(setmetatable({}, {__index = function() error('boom2') end}))").should be_a(Lua::Redis::ErrorReply)
  end

  it "bounds the conversion of the result" do
    expect_raises(Lua::Redis::ConversionError, "circular") { redis("local t = {} t[1] = t return t") }
    expect_raises(Lua::Redis::ConversionError, "nesting too deep") { redis("local t = {1} for i = 1, 80 do t = {t} end return t") }
    redis("local a = {'ok'} return {a, a}").should eq([(["ok"] of Lua::Redis::Reply).as(Lua::Redis::Reply), (["ok"] of Lua::Redis::Reply).as(Lua::Redis::Reply)] of Lua::Redis::Reply)
    expect_raises(Lua::Redis::ConversionError, "exceeds maximum element count") do
      redis("local t = {1, 1} for i = 1, 25 do t = {t, t} end return t")
    end
    expect_raises(Lua::Redis::ConversionError, "exceeds maximum byte size") do
      redis("local s = string.rep('x', 8 * 1024 * 1024) local t = {} for i = 1, 10 do t[i] = s end return t")
    end
    expect_raises(Lua::Redis::ConversionError, "exceeds maximum byte size") do
      redis("local s = string.rep('x', 8 * 1024 * 1024) local item = {ok = s} local t = {} for i = 1, 10 do t[i] = item end return t")
    end
  end

  it "charges KEYS and ARGV to the memory budget" do
    huge = "x" * (65 * 1024 * 1024)
    expect_raises(Lua::MemoryLimitError, "not enough memory") { redis("return 1", argv: [huge]) }
    redis("return #ARGV[1]", argv: ["small"]).should eq(5)
  end
end
