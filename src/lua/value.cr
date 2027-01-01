module Lua
  # A Lua value. Strings are Crystal Strings used as plain byte strings: they may
  # hold NUL bytes and invalid UTF-8, and only their bytes are ever looked at.
  alias Value = Nil | Bool | Int64 | Float64 | String | Table | Function

  # Base class of everything this library raises.
  class Error < Exception
  end

  # The source could not be compiled.
  class SyntaxError < Error
  end

  # An error raised by a script (`error(...)`, a failed operation, ...).
  # `pcall` and `xpcall` catch it; `value` is the Lua error value.
  class ScriptError < Error
    getter value : Value

    def initialize(@value : Value)
      super(ScriptError.describe(@value))
    end

    def self.describe(value : Value) : String
      case value
      when String  then value
      when Int64   then value.to_s
      when Float64 then Num.fmt_float(value)
      else              "(error object is a #{Lua.type_name(value)} value)"
      end
    end
  end

  # Stops a script from the outside. `pcall` and `xpcall` do not catch it, so it
  # always reaches the host. A host function may raise its own subclass.
  class Interrupt < Error
  end

  class TimeoutError < Interrupt
    def initialize(message = "script exceeded the time limit")
      super(message)
    end
  end

  class MemoryLimitError < Interrupt
    def initialize(message = "not enough memory")
      super(message)
    end
  end

  # Counts the bytes of the objects a script creates. Objects are freed by
  # Crystal's GC, which this counter cannot see, so it only ever grows.
  class Budget
    property used : Int64 = 0_i64
    property limit : Int64

    # For tables that belong to no VM (the shared library tables).
    UNLIMITED = new(Int64::MAX)

    def initialize(@limit : Int64)
    end

    @[AlwaysInline]
    def charge(bytes : Int64) : Nil
      @used &+= bytes
      raise MemoryLimitError.new if @used > @limit
    end
  end

  # A captured local variable, shared by the closures that refer to it.
  class Cell
    property value : Value

    def initialize(@value : Value = nil)
    end
  end

  abstract class Function
  end

  # A Lua function together with its upvalues.
  class Closure < Function
    getter proto : Prototype
    getter upvals : Array(Cell)

    def initialize(@proto : Prototype, @upvals : Array(Cell))
    end
  end

  # A function implemented in Crystal. The proc reads its arguments from `Args`
  # and returns how many results it wrote with `Args#ret`.
  class Native < Function
    getter name : String
    getter proc : Proc(Args, Int32)

    def initialize(@name : String, @proc : Proc(Args, Int32))
    end

    def self.new(name : String, &block : Args -> Int32) : Native
      new(name, block)
    end
  end

  def self.type_name(value : Value) : String
    case value
    in Nil            then "nil"
    in Bool           then "boolean"
    in Int64, Float64 then "number"
    in String         then "string"
    in Table          then "table"
    in Function       then "function"
    end
  end

  @[AlwaysInline]
  def self.truthy?(value : Value) : Bool
    value.is_a?(Bool) ? value : !value.nil?
  end
end
