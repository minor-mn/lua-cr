module Lua
  # Instructions of the register machine. "RK" operands name a register when they
  # are >= 0 and the constant `~operand` otherwise. Jump targets are absolute and
  # always in `a`.
  enum Op : UInt8
    MOVE     # R[a] = R[b]
    LOADK    # R[a] = K[b]
    LOADNIL  # R[a], ..., R[a+b-1] = nil
    LOADBOOL # R[a] = (b != 0)
    GETUPVAL # R[a] = U[b]
    SETUPVAL # U[a] = RK[b]
    NEWCELL  # C[a] = new cell holding R[b] (nil when b < 0)
    GETCELL  # R[a] = C[b]
    SETCELL  # C[a] = RK[b]
    GETTABUP # R[a] = U[b][K[c]]
    SETTABUP # U[a][K[b]] = RK[c]
    GETTABLE # R[a] = R[b][RK[c]]
    GETFIELD # R[a] = R[b][K[c]]
    SETTABLE # R[a][RK[b]] = RK[c]
    SETFIELD # R[a][K[b]] = RK[c]
    NEWTABLE # R[a] = {} (b array slots, c hash slots)
    SELF     # R[a+1] = R[b]; R[a] = R[b][K[c]]
    ADD      # R[a] = RK[b] op RK[c]
    SUB
    MUL
    DIV
    MOD
    POW
    IDIV
    BAND
    BOR
    BXOR
    SHL
    SHR
    UNM # R[a] = op R[b]
    BNOT
    NOT
    LEN
    CONCAT   # R[a] = R[b] .. ... .. R[c]
    JMP      # pc = a
    JMPIF    # if R[b] then pc = a
    JMPIFNOT # if not R[b] then pc = a
    JEQ      # if RK[b] == RK[c] then pc = a
    JNE
    JLT  # if RK[b] < RK[c] then pc = a
    JNLT # if not (RK[b] < RK[c]) then pc = a
    JLE
    JNLE
    CALL     # R[a], ... = R[a](R[a+1], ..., R[a+b-1]); b = 0: arguments up to top; c - 1 results, c = 0: all
    TAILCALL # return R[a](R[a+1], ..., R[a+b-1])
    RETURN   # return R[a], ..., R[a+b-2]; b = 0: up to top
    FORPREP  # prepare the loop at R[b]; pc = a when it does not run
    FORLOOP  # next iteration of the loop at R[b]; pc = a while it runs
    TFORCALL # R[b+3], ..., R[b+2+c] = R[b](R[b+1], R[b+2])
    TFORLOOP # if R[b+3] ~= nil then R[b+2] = R[b+3]; pc = a
    SETLIST  # R[a][c+i] = R[a+i] for 1 <= i <= b; b = 0: up to top
    CLOSURE  # R[a] = closure of P[b]
    VARARG   # R[a], ..., R[a+b-2] = ...; b = 0: all
  end

  struct Ins
    getter op : Op
    getter a : Int32
    getter b : Int32
    getter c : Int32

    def initialize(@op : Op, @a : Int32 = 0, @b : Int32 = 0, @c : Int32 = 0)
    end
  end

  # Where a closure finds one of its upvalues when it is created.
  record UpvalSpec, name : String, from_cell : Bool, index : Int32

  # Debug information about a local variable: its register or cell slot, and the
  # instructions for which it is in scope.
  class LocalInfo
    getter name : String
    getter? cell : Bool
    getter slot : Int32
    getter start_pc : Int32
    property end_pc : Int32 = Int32::MAX

    def initialize(@name : String, @cell : Bool, @slot : Int32, @start_pc : Int32)
    end
  end

  # A compiled function. Immutable, so it can be cached and run by many VMs.
  class Prototype
    getter code : Array(Ins)
    getter lines : Array(Int32)
    getter consts : Array(Value)
    # Hashes of the string constants, so field access need not hash again.
    getter const_hashes : Array(UInt64)
    getter protos : Array(Prototype)
    getter upvals : Array(UpvalSpec)
    getter locals : Array(LocalInfo)
    getter num_params : Int32
    getter? vararg : Bool
    getter max_stack : Int32
    getter num_cells : Int32
    getter source : String
    getter name : String
    getter line_defined : Int32
    # Rough size in memory, for byte-bounded caches.
    getter bytes : Int64

    def initialize(@code, @lines, @consts, @protos, @upvals, @locals, @num_params, @vararg,
                   @max_stack, @num_cells, @source, @name, @line_defined)
      @const_hashes = @consts.map { |value| value.is_a?(String) ? value.hash : 0_u64 }
      bytes = 160_i64 + @code.size.to_i64 * 20 + @consts.size.to_i64 * 24 + @locals.size.to_i64 * 48
      @consts.each { |value| bytes += value.bytesize + 24 if value.is_a?(String) }
      @protos.each { |proto| bytes += proto.bytes }
      @bytes = bytes
    end
  end

  # The name of a chunk as it appears in messages ("@file" and "=name" are shown as is).
  def self.chunk_id(name : String) : String
    if name.starts_with?('=')
      name.byte_slice(1, Math.min(name.bytesize - 1, 59))
    elsif name.starts_with?('@')
      name.bytesize <= 60 ? name.byte_slice(1) : "..." + name.byte_slice(name.bytesize - 56)
    else
      line_end = name.byte_index('\n'.ord)
      if line_end.nil? && name.bytesize < 45
        "[string \"#{name}\"]"
      else
        "[string \"#{name.byte_slice(0, Math.min(line_end || name.bytesize, 45))}...\"]"
      end
    end
  end
end
