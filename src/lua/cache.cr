module Lua
  # A least-recently-used cache of compiled chunks, bounded by their size in
  # bytes. Prototypes are immutable, so one cache can serve every VM.
  class Cache
    DEFAULT_MAX_BYTES = 64_i64 * 1024 * 1024

    getter max_bytes : Int64
    # Largest number of chunks kept; 0 = no limit.
    getter max_entries : Int32
    getter bytes : Int64 = 0_i64

    def initialize(@max_bytes : Int64 = DEFAULT_MAX_BYTES, @max_entries : Int32 = 0)
      @entries = {} of String => Prototype
    end

    def size : Int32
      @entries.size
    end

    def has_key?(key : String) : Bool
      @entries.has_key?(key)
    end

    # The cached chunk, which becomes the most recently used one.
    def []?(key : String) : Prototype?
      return nil unless proto = @entries.delete(key)
      @entries[key] = proto
      proto
    end

    # Caches a chunk, evicting the least recently used ones to make room. A
    # chunk that is larger than the whole cache is not kept.
    def []=(key : String, proto : Prototype) : Prototype
      delete(key)
      return proto if proto.bytes > @max_bytes
      @entries[key] = proto
      @bytes += proto.bytes
      while @bytes > @max_bytes || (@max_entries > 0 && @entries.size > @max_entries)
        delete(@entries.first_key)
      end
      proto
    end

    # The cached chunk for `key`, compiling `source` when it is not there yet.
    # Raises `SyntaxError` (and caches nothing) when the source does not compile.
    def fetch(key : String, source : String, name : String = "=(load)") : Prototype
      self[key]? || (self[key] = Lua.compile(source, name))
    end

    def delete(key : String) : Prototype?
      if proto = @entries.delete(key)
        @bytes -= proto.bytes
        proto
      end
    end

    def clear : Nil
      @entries.clear
      @bytes = 0_i64
    end
  end
end
