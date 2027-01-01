require "./spec_helper"

private class Stop < Lua::Interrupt
end

# A VM prepared once, as a pool would keep it.
private def pooled(limits = Lua::Limits.new(time_limit: 10.seconds), &call : Array(String) -> Lua::Redis::Reply) : Lua::VM
  vm = Lua::VM.new(limits)
  Lua::Redis.install(vm, &call)
  vm.save_globals
  vm
end

private def pooled(limits = Lua::Limits.new(time_limit: 10.seconds)) : Lua::VM
  pooled(limits) { |command| command.size.to_i64.as(Lua::Redis::Reply) }
end

private def run(vm : Lua::VM, source : String) : Array(V)
  vm.reset
  vm.run(Lua.compile(source, "@spec"))
end

describe "Lua VM reuse" do
  it "needs save_globals" do
    expect_raises(ArgumentError) { Lua::VM.new.reset }
  end

  it "forgets globals, however they were written" do
    vm = pooled
    run(vm, "a = 1  _G.b = 2  rawset(_G, 'c', 3)  _ENV.d = 4  return a")
    run(vm, "return a, b, c, d, rawget(_G, 'b')").should eq [nil, nil, nil, nil, nil] of V
  end

  it "puts _G back as it was" do
    vm = pooled
    run(vm, "setmetatable(_G, {__index = function() return 'leak' end})  _G[1] = 'a'  _G[2] = 'b'")
    run(vm, "return _G._G == _G, _ENV == _G, getmetatable(_G), missing, _G[1], #_G").should eq(
      [true, true, nil, nil, nil, 0_i64] of V)
    vm.globals.get_str("_G").as(Lua::Table).same?(vm.globals).should be_true
  end

  it "does not keep a global table that grew" do
    vm = pooled
    run(vm, "for i = 1, 50000 do _G[i] = i  _G['k' .. i] = i end")
    vm.reset
    vm.budget.used.should be < 64 * 1024
    vm.globals.array_part.@capacity.should be < 64
    run(vm, "local n = 0 for k in pairs(_G) do n = n + 1 end return n, k1")[1].should be_nil
  end

  it "restores what a script removed or replaced" do
    vm = pooled
    run(vm, "pcall = nil  string = {}  redis = nil  tostring = function() return 'x' end  _G = 1")
    run(vm, "return type(pcall), string.len('abc'), type(redis.call), tostring(1), type(_G)").should eq(
      ["function", 3_i64, "function", "1", "table"] of V)
  end

  it "keeps the frozen tables frozen and shared" do
    vm = pooled
    run(vm, "return pcall(rawset, redis, 'x', 1)")[0].should eq false
    run(vm, "return pcall(rawset, getmetatable(''), 'x', 1)")[0].should eq false
    run(vm, "return redis.call('a', 'b')").should eq [2_i64] of V
  end

  it "starts the memory budget over" do
    vm = pooled(Lua::Limits.new(memory: 1_i64 * 1024 * 1024))
    fresh = Lua::VM.new(Lua::Limits.new(memory: 1_i64 * 1024 * 1024))
    Lua::Redis.install(fresh) { nil.as(Lua::Redis::Reply) }
    source = "local t = {} for i = 1, 20000 do t[i] = i end return #t"
    10.times { run(vm, source).should eq [20000_i64] of V }
    vm.reset
    (vm.budget.used - fresh.budget.used).abs.should be < 1024
  end

  it "applies limits changed between executions" do
    vm = pooled
    vm.limits.memory = 64_i64 * 1024
    expect_raises(Lua::MemoryLimitError) { run(vm, "local t = {} for i = 1, 100000 do t[i] = i end") }
    vm.limits.memory = 64_i64 * 1024 * 1024
    run(vm, "local t = {} for i = 1, 100000 do t[i] = i end return #t").should eq [100000_i64] of V
  end

  it "starts the clock over" do
    vm = pooled(Lua::Limits.new(time_limit: 50.milliseconds))
    expect_raises(Lua::TimeoutError) { run(vm, "while true do end") }
    sleep 60.milliseconds
    run(vm, "return 1").should eq [1_i64] of V
  end

  it "is usable after an interrupt deep inside pcall" do
    vm = pooled { |_command| raise Stop.new("stop") }
    source = "local function f(n, ...) if n == 0 then return pcall(redis.call, 'x') end return f(n - 1, ...) + 1 end return f(50, 1, 2, 3)"
    expect_raises(Stop) { run(vm, source) }
    vm.reset
    vm.run(Lua.compile("local function f(...) return select('#', ...) end return f(1, 2)", "@spec")).should eq [2_i64] of V
  end

  it "is usable after a memory abort and a stack overflow" do
    vm = pooled(Lua::Limits.new(memory: 256_i64 * 1024))
    expect_raises(Lua::MemoryLimitError) { run(vm, "local s = 'x' while true do s = s .. s end") }
    vm.limits.memory = 64_i64 * 1024 * 1024
    run(vm, "local function f() return 1 + f() end return pcall(f)")[0].should eq false
    run(vm, "return 1 + 1").should eq [2_i64] of V
  end

  it "repeats math.random" do
    vm = pooled
    first = run(vm, "return math.random(1000000), math.random(1000000)")
    run(vm, "math.randomseed(42) return math.random()")
    run(vm, "return math.random(1000000), math.random(1000000)").should eq first
  end

  it "gives a large stack back" do
    vm = pooled
    run(vm, "return select('#', table.unpack({}, 1, 200000))").should eq [200000_i64] of V
    vm.reset
    vm.budget.used.should be < 64 * 1024
    run(vm, "local function f(n) if n == 0 then return 0 end return 1 + f(n - 1) end return f(5000)").should eq [5000_i64] of V
  end

  it "lets the previous execution's objects be collected" do
    vm = pooled
    source = <<-LUA
      leak = setmetatable({}, {__name = 'leak'})
      local captured = leak
      local function deep(n, ...) if n == 0 then return function() return captured end end return (deep(n - 1, ...)) end
      return deep(40, leak, leak)
      LUA
    run(vm, source)
    vm.reset
    leaked = [] of String
    found = ->(value : V) do
      if value.is_a?(Lua::Table) && (meta = value.metatable) && meta.get_str("__name") == "leak"
        leaked << "table"
      end
    end
    vm.@stack_size.times { |index| found.call(vm.@stack[index]) }
    vm.@cells_size.times do |index|
      leaked << "cell" unless (vm.@cells + index).as(Pointer(Void*)).value.null?
    end
    vm.@frames.each do |frame|
      leaked << "closure" unless frame.closure.same?(Lua::VM::IDLE)
      leaked << "varargs" if frame.varargs
    end
    vm.globals.get_str("leak").should be_nil
    leaked.should be_empty
  end
end
