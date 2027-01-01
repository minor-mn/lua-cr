# lua-cr

Pure Crystal Lua 5.4 interpreter for sandboxed scripting, with cooperative fiber yielding, time limits, and per-VM memory budgets.

## Installation

```yaml
dependencies:
  lua:
    github: minor-mn/lua-cr
```

## Usage

```crystal
require "lua"

Lua.run("return 1 + 2") # => [3_i64]

proto = Lua.compile("return 1 + ...", "@script")
limits = Lua::Limits.new(
  time_limit: 5.seconds,
  memory: 64_i64 << 20,
  yield_every: 1.millisecond,
)
vm = Lua::VM.new(limits)
vm.run(proto, [41_i64] of Lua::Value) # => [42_i64]
```

Registering a host function and caching compiled chunks:

```crystal
Lua::Lib.fn(vm.globals, "add") do |args|
  args.ret(args.int(1) + args.int(2))
end

cache = Lua::Cache.new(max_bytes: 64_i64 << 20, max_entries: 4096)
cached = cache.fetch("add_example", "return add(20, 22)", "@cached")
vm.run(cached) # => [42_i64]
```

### Redis scripting

```crystal
vm = Lua::VM.new(Lua::Limits.new(time_limit: 5.seconds))
Lua::Redis.install(vm) do |command|
  Lua::Redis::Status.new("OK")
end
vm.globals.set_str("KEYS", Lua::Redis.string_table(vm, ["k1"]))
vm.globals.set_str("ARGV", Lua::Redis.string_table(vm, ["v1"]))

reply = begin
  Lua::Redis.to_reply(vm, vm.run(Lua.compile("return redis.call('SET', KEYS[1], ARGV[1])", "@user_script"))[0]?)
rescue ex : Lua::ScriptError
  Lua::Redis.error_reply(ex)
end
```
