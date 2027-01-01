require "spec"
require "../src/lua"

alias V = Lua::Value

# Runs a chunk in a fresh VM and returns its results.
def lua(source : String, limits : Lua::Limits = Lua::Limits.new(time_limit: 10.seconds)) : Array(V)
  Lua::VM.new(limits).run(Lua.compile(source, "@spec"))
end

# The first result of a chunk.
def lua1(source : String) : V
  lua(source)[0]?
end

# The message of the error a chunk raises.
def lua_error(source : String) : String
  lua(source)
  fail "expected an error"
rescue ex : Lua::ScriptError | Lua::SyntaxError
  ex.message.to_s
end
