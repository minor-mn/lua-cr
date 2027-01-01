module Lua
  # Lua 5.4 pattern matching (a port of lstrlib.c) that can be interrupted.
  #
  # The matcher in Lua's string library runs entirely in C, where the count hook never
  # fires, so one pathological pattern would stop the whole server past the time limit.
  # This one calls `on_tick` every TICK_STEPS steps; when that returns true it gives up.
  class Pattern
    class Error < Exception
    end

    class Aborted < Exception
    end

    MAX_CAPTURES   =     32
    MAX_DEPTH      =    200
    TICK_STEPS     = 10_000
    CAP_UNFINISHED =     -1
    CAP_POSITION   =     -2
    ESC            = '%'.ord.to_u8
    SPECIALS       = "^$*+?.([%-".to_slice

    getter level : Int32 = 0

    def initialize(@src : Bytes, @pat : Bytes, @on_tick : -> Bool)
      @cap_init = StaticArray(Int32, MAX_CAPTURES).new(0)
      @cap_len = StaticArray(Int32, MAX_CAPTURES).new(0)
      @depth = 0
      @steps = 0
    end

    def self.plain?(pattern : Bytes) : Bool
      pattern.none? { |byte| SPECIALS.includes?(byte) }
    end

    # A position that stands for "no match".
    NONE = -1

    # First match starting at or after `from` whose end is not `last_end`, as
    # {start, end} offsets; {NONE, NONE} when there is none.
    def search(from : Int32, last_end : Int32, anchors : Bool) : {Int32, Int32}
      anchored = anchors && at(0) == '^'.ord
      start = from
      while start <= @src.size
        @level = 0
        @depth = 0
        finish = match(start, anchored ? 1 : 0)
        return {start, finish} if finish >= 0 && finish != last_end
        break if anchored
        start += 1
      end
      {NONE, NONE}
    end

    def search_plain(from : Int32) : {Int32, Int32}
      return {from, from} if @pat.empty?
      start = from
      while start <= @src.size - @pat.size
        length = 0
        while length < @pat.size && @src.unsafe_fetch(start + length) == @pat.unsafe_fetch(length)
          length += 1
          tick
        end
        return {start, start + length} if length == @pat.size
        start += 1
        tick
      end
      {NONE, NONE}
    end

    # Whether capture `index` is a position capture `()`.
    def position_capture?(index : Int32) : Bool
      @cap_len[index] == CAP_POSITION
    end

    # The 1-based position a position capture stands for.
    def capture_position(index : Int32) : Int64
      @cap_init[index].to_i64 + 1
    end

    # The captured substring.
    def capture_bytes(index : Int32) : Bytes
      length = @cap_len[index]
      raise Error.new("unfinished capture") if length == CAP_UNFINISHED
      @src[@cap_init[index], length]
    end

    private def tick(steps : Int32 = 1) : Nil
      @steps += steps
      return if @steps < TICK_STEPS
      @steps = 0
      raise Aborted.new if @on_tick.call
    end

    # Pattern byte, or 0 past the end (Lua strings are NUL-terminated).
    private def at(p : Int32) : UInt8
      p < @pat.size ? @pat.unsafe_fetch(p) : 0_u8
    end

    private def match(s : Int32, p : Int32) : Int32
      @depth += 1
      raise Error.new("pattern too complex") if @depth > MAX_DEPTH
      result = match_here(s, p)
      @depth -= 1
      result
    end

    private def match_here(s : Int32, p : Int32) : Int32
      loop do
        tick
        return s if p >= @pat.size
        case at(p)
        when '('.ord
          return at(p + 1) == ')'.ord ? start_capture(s, p + 2, CAP_POSITION) : start_capture(s, p + 1, CAP_UNFINISHED)
        when ')'.ord
          return end_capture(s, p + 1)
        when '$'.ord
          return(s == @src.size ? s : NONE) if p + 1 == @pat.size
        when ESC
          case kind = at(p + 1)
          when 'b'.ord
            s = match_balance(s, p + 2)
            return NONE if s < 0
            p += 4
            next
          when 'f'.ord
            p += 2
            raise Error.new("missing '[' after '%f' in pattern") unless at(p) == '['.ord
            ep = class_end(p)
            previous = s == 0 ? 0_u8 : @src[s - 1]
            current = s < @src.size ? @src[s] : 0_u8
            return NONE if bracket_class?(previous, p, ep - 1) || !bracket_class?(current, p, ep - 1)
            p = ep
            next
          when '0'.ord..'9'.ord
            s = match_capture(s, kind)
            return NONE if s < 0
            p += 2
            next
          end
        end

        ep = class_end(p)
        suffix = at(ep)
        if single_match?(s, p, ep)
          case suffix
          when '?'.ord
            found = match(s + 1, ep + 1)
            return found if found >= 0
            p = ep + 1
          when '+'.ord then return max_expand(s + 1, p, ep)
          when '*'.ord then return max_expand(s, p, ep)
          when '-'.ord then return min_expand(s, p, ep)
          else
            s += 1
            p = ep
          end
        else
          return NONE unless suffix == '*'.ord || suffix == '?'.ord || suffix == '-'.ord
          p = ep + 1
        end
      end
    end

    private def class_end(p : Int32) : Int32
      c = at(p)
      p += 1
      if c == ESC
        raise Error.new("malformed pattern (ends with '%')") if p >= @pat.size
        return p + 1
      end
      return p unless c == '['.ord

      p += 1 if at(p) == '^'.ord
      loop do
        raise Error.new("malformed pattern (missing ']')") if p >= @pat.size
        escaped = at(p) == ESC
        p += 1
        p += 1 if escaped && p < @pat.size
        tick
        break if at(p) == ']'.ord
      end
      p + 1
    end

    private def single_match?(s : Int32, p : Int32, ep : Int32) : Bool
      return false if s >= @src.size
      c = @src.unsafe_fetch(s)
      case at(p)
      when '.'.ord then true
      when ESC     then char_class?(c, at(p + 1))
      when '['.ord then bracket_class?(c, p, ep - 1)
      else              at(p) == c
      end
    end

    # `p` is at '[' and `last` at the closing ']'.
    private def bracket_class?(c : UInt8, p : Int32, last : Int32) : Bool
      found = true
      if at(p + 1) == '^'.ord
        found = false
        p += 1
      end
      while (p += 1) < last
        tick
        if at(p) == ESC
          p += 1
          return found if char_class?(c, at(p))
        elsif at(p + 1) == '-'.ord && p + 2 < last
          p += 2
          return found if at(p - 2) <= c <= at(p)
        elsif at(p) == c
          return found
        end
      end
      !found
    end

    private def char_class?(c : UInt8, name : UInt8) : Bool
      char = c.unsafe_chr
      ascii = c < 0x80
      result = case (name | 0x20).unsafe_chr
               when 'a' then ascii && char.ascii_letter?
               when 'c' then c < 0x20 || c == 0x7f
               when 'd' then ascii && char.ascii_number?
               when 'g' then 0x20 < c < 0x7f
               when 'l' then ascii && char.ascii_lowercase?
               when 'p' then 0x20 < c < 0x7f && !char.ascii_alphanumeric?
               when 's' then c == 0x20 || 0x09 <= c <= 0x0d
               when 'u' then ascii && char.ascii_uppercase?
               when 'w' then ascii && char.ascii_alphanumeric?
               when 'x' then ascii && char.hex?
               when 'z' then c == 0
               else          return name == c
               end
      return name == c unless name.unsafe_chr.ascii_letter?
      name.unsafe_chr.ascii_uppercase? ? !result : result
    end

    private def match_balance(s : Int32, p : Int32) : Int32
      raise Error.new("malformed pattern (missing arguments to '%b')") if p >= @pat.size - 1
      return NONE if s >= @src.size || @src[s] != at(p)
      opening, closing = at(p), at(p + 1)
      nesting = 1
      while (s += 1) < @src.size
        tick
        c = @src.unsafe_fetch(s)
        if c == closing
          nesting -= 1
          return s + 1 if nesting == 0
        elsif c == opening
          nesting += 1
        end
      end
      NONE
    end

    private def max_expand(s : Int32, p : Int32, ep : Int32) : Int32
      count = 0
      while single_match?(s + count, p, ep)
        count += 1
        tick
      end
      while count >= 0
        found = match(s + count, ep + 1)
        return found if found >= 0
        count -= 1
      end
      NONE
    end

    private def min_expand(s : Int32, p : Int32, ep : Int32) : Int32
      loop do
        found = match(s, ep + 1)
        return found if found >= 0
        return NONE unless single_match?(s, p, ep)
        s += 1
      end
    end

    private def start_capture(s : Int32, p : Int32, kind : Int32) : Int32
      raise Error.new("too many captures") if @level >= MAX_CAPTURES
      @cap_init[@level] = s
      @cap_len[@level] = kind
      @level += 1
      found = match(s, p)
      @level -= 1 if found < 0
      found
    end

    private def end_capture(s : Int32, p : Int32) : Int32
      index = @level - 1
      while index >= 0 && @cap_len[index] != CAP_UNFINISHED
        index -= 1
      end
      raise Error.new("invalid pattern capture") if index < 0
      @cap_len[index] = s - @cap_init[index]
      found = match(s, p)
      @cap_len[index] = CAP_UNFINISHED if found < 0
      found
    end

    private def match_capture(s : Int32, digit : UInt8) : Int32
      index = digit.to_i - '1'.ord
      if index < 0 || index >= @level || @cap_len[index] == CAP_UNFINISHED
        raise Error.new("invalid capture index %#{index + 1}")
      end
      # As in Lua, a position capture has no text and never matches a back-reference.
      length = @cap_len[index]
      return NONE if length < 0 || @src.size - s < length
      tick(length)
      @src[@cap_init[index], length] == @src[s, length] ? s + length : NONE
    end
  end
end
