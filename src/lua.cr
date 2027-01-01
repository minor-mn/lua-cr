require "./lua/value"
require "./lua/number"
require "./lua/table"
require "./lua/lexer"
require "./lua/ast"
require "./lua/parser"
require "./lua/bytecode"
require "./lua/compiler"
require "./lua/pattern"
require "./lua/vm"
require "./lua/lib/base"
require "./lua/lib/pack"
require "./lua/lib/string"
require "./lua/lib/table"
require "./lua/lib/math"
require "./lua/cache"
require "./lua/redis"

# A pure Crystal implementation of Lua 5.4 for sandboxed scripting.
#
# ```
# proto = Lua.compile("return 1 + ...", "@script")
# vm = Lua::VM.new(Lua::Limits.new(time_limit: 5.seconds))
# vm.run(proto, [41_i64] of Lua::Value) # => [42]
# ```
module Lua
  # Read from shard.yml at compile time.
  VERSION = {{ read_file("#{__DIR__}/../shard.yml").lines.find(&.starts_with?("version:")).split(":")[1].strip }}

  # Largest source `compile` accepts by default.
  MAX_SOURCE_BYTES = 1024 * 1024

  # Compiles Lua source to a prototype that any VM can run. `name` follows Lua's
  # convention: "@file" or "=name" is shown as is in messages. Only source text
  # is accepted; precompiled chunks are refused.
  def self.compile(source : String, name : String = "=(load)", max_bytes : Int32 = MAX_SOURCE_BYTES) : Prototype
    if source.bytesize > max_bytes
      raise SyntaxError.new("script exceeds maximum allowed size (#{max_bytes} bytes)")
    end
    if source.to_slice.first? == 0x1b_u8
      raise SyntaxError.new("attempt to load a binary chunk (mode is 't')")
    end
    Compiler.compile(source, name)
  end

  # Compiles and runs `source` in a fresh VM, returning its results.
  def self.run(source : String, limits : Limits = Limits.new) : Array(Value)
    VM.new(limits).run(compile(source))
  end
end
