module Lua
  # The `redis` table of Redis scripting and the conversions between Redis
  # replies and Lua values. The commands themselves are the host's: it passes a
  # block that executes one command.
  module Redis
    record Status, message : String
    record ErrorReply, message : String

    alias Reply = Nil | Int64 | String | Status | ErrorReply | Array(Reply)

    # A script's return value cannot be turned into a reply.
    class ConversionError < Error
    end

    MAX_DEPTH       = 64
    MAX_REPLY_ITEMS = 2 * 1024 * 1024
    MAX_REPLY_BYTES = 64_i64 * 1024 * 1024

    LOG_DEBUG   = 0_i64
    LOG_VERBOSE = 1_i64
    LOG_NOTICE  = 2_i64
    LOG_WARNING = 3_i64

    H_ERR = "err".hash
    H_OK  = "ok".hash

    # Formats a float argument of redis.call as Redis does ("%.14g").
    def self.format_float(value : Float64) : String
      return "nan" if value.nan?
      return value > 0 ? "inf" : "-inf" if value.infinite?
      buffer = uninitialized UInt8[40]
      length = LibC.snprintf(buffer, 40, "%.14g", value)
      String.new(buffer.to_slice[0, length])
    end

    # Adds the frozen global `redis` to a VM. The block runs one command and
    # returns its reply; an `ErrorReply` becomes a Lua error for `redis.call` and
    # a `{err = ...}` table for `redis.pcall`. To stop the script from inside the
    # block (for example to retry it later), raise a `Lua::Interrupt`.
    def self.install(vm : VM, log : Proc(Int64, String, Nil)? = nil,
                     format_float : Proc(Float64, String) = ->Redis.format_float(Float64),
                     &call : Array(String) -> Reply) : Table
      run = ->(a : Args) : Reply do
        count = a.size
        if count == 0
          return ErrorReply.new("ERR Please specify at least one argument for this redis lib call").as(Reply)
        end
        command = Array(String).new(count)
        (1..count).each do |index|
          case value = a[index]
          when String  then command << value
          when Int64   then command << value.to_s
          when Float64 then command << format_float.call(value)
          else
            return ErrorReply.new("ERR Lua redis lib command arguments must be strings or integers").as(Reply)
          end
        end
        call.call(command)
      end

      redis = Table.new(vm.budget, 0, 10)

      Lib.fn(redis, "call") do |a|
        reply = run.call(a)
        a.vm.tick
        if reply.is_a?(ErrorReply)
          error = a.vm.new_table(0, 1)
          error.set_str("err", H_ERR, reply.message)
          raise ScriptError.new(error)
        end
        a.ret(to_lua(a.vm, reply))
      end

      Lib.fn(redis, "pcall") do |a|
        reply = run.call(a)
        a.vm.tick
        a.ret(to_lua(a.vm, reply))
      end

      Lib.fn(redis, "status_reply") do |a|
        table = a.vm.new_table(0, 1)
        table.set_str("ok", H_OK, a.any(1))
        a.ret(table)
      end

      Lib.fn(redis, "error_reply") do |a|
        table = a.vm.new_table(0, 1)
        table.set_str("err", H_ERR, a.any(1))
        a.ret(table)
      end

      Lib.fn(redis, "log") do |a|
        if log
          level = a.int(1)
          pieces = (2..a.size).map { |index| a.str(index) }
          log.call(level, pieces.join(" "))
        end
        a.ret
      end

      redis.set_str("LOG_DEBUG", LOG_DEBUG)
      redis.set_str("LOG_VERBOSE", LOG_VERBOSE)
      redis.set_str("LOG_NOTICE", LOG_NOTICE)
      redis.set_str("LOG_WARNING", LOG_WARNING)
      redis.freeze
      vm.globals.set_str("redis", redis)
      redis
    end

    # A table of strings (KEYS or ARGV), charged to the VM's memory budget.
    def self.string_table(vm : VM, values : Array(String)) : Table
      table = vm.new_table(values.size, 0)
      values.each do |value|
        vm.charge_string(value.bytesize)
        table.push(value)
      end
      table
    end

    # Reply -> Lua: nil is false, an array is a 1-based table, a status is
    # `{ok = ...}` and an error `{err = ...}`.
    def self.to_lua(vm : VM, reply : Reply, depth : Int32 = 0) : Value
      raise ScriptError.new("ERR reply nesting too deep") if depth > MAX_DEPTH
      case reply
      in Nil   then false
      in Int64 then reply
      in String
        vm.charge_string(reply.bytesize)
        reply
      in Status
        table = vm.new_table(0, 1)
        vm.charge_string(reply.message.bytesize)
        table.set_str("ok", H_OK, reply.message)
        table
      in ErrorReply
        table = vm.new_table(0, 1)
        vm.charge_string(reply.message.bytesize)
        table.set_str("err", H_ERR, reply.message)
        table
      in Array(Reply)
        table = vm.new_table(reply.size, 0)
        reply.each_with_index do |item, index|
          vm.burn(1)
          table.set_int(index.to_i64 + 1, to_lua(vm, item, depth + 1))
        end
        table
      end
    end

    # Lua -> Reply: false and nil are nil, true is 1, a float is truncated to an
    # integer, and a table gives its elements from 1 up to the first nil. Tables
    # are read raw, so no metamethod runs here.
    def self.to_reply(vm : VM, value : Value) : Reply
      Converter.new(vm).convert(value, 0)
    end

    # The reply for a script that ended with an error.
    def self.error_reply(error : ScriptError) : ErrorReply
      value = error.value
      if value.is_a?(Table) && (message = value.get_str("err", H_ERR)).is_a?(String)
        ErrorReply.new(message)
      else
        ErrorReply.new("ERR #{ScriptError.describe(value)}")
      end
    end

    def self.float_to_i64(value : Float64) : Int64
      return 0_i64 if value.nan?
      return Int64::MAX if value >= 9.223372036854775807e18
      return Int64::MIN if value <= -9.223372036854775808e18
      value.to_i64!
    end

    private class Converter
      def initialize(@vm : VM)
        @items = 0
        @bytes = 0_i64
        @visiting = Set(UInt64).new
      end

      private def string(value : String) : String
        @bytes += value.bytesize
        if @bytes > MAX_REPLY_BYTES
          raise ConversionError.new("Lua reply exceeds maximum byte size (#{MAX_REPLY_BYTES} bytes)")
        end
        @vm.burn_bytes(value.bytesize)
        value
      end

      def convert(value : Value, depth : Int32) : Reply
        @items += 1
        if @items > MAX_REPLY_ITEMS
          raise ConversionError.new("Lua reply exceeds maximum element count (#{MAX_REPLY_ITEMS})")
        end
        @vm.burn(1)
        raise ConversionError.new("Lua reply table nesting too deep") if depth > MAX_DEPTH
        case value
        in Nil      then nil
        in Bool     then value ? 1_i64 : nil
        in Int64    then value
        in Float64  then Redis.float_to_i64(value)
        in String   then string(value)
        in Function then nil
        in Table
          unless @visiting.add?(value.object_id)
            raise ConversionError.new("Lua reply table contains a circular reference")
          end
          begin
            if (message = value.get_str("err", H_ERR)).is_a?(String)
              return ErrorReply.new(string(message))
            end
            if (message = value.get_str("ok", H_OK)).is_a?(String)
              return Status.new(string(message))
            end
            items = [] of Reply
            position = 1_i64
            loop do
              item = value.get_int(position)
              break if item.nil?
              items << convert(item, depth + 1)
              position += 1
            end
            items
          ensure
            @visiting.delete(value.object_id)
          end
        end
      end
    end
  end
end
