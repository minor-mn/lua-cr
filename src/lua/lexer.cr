module Lua
  enum T
    EOF
    Name
    String
    Int
    Float
    # keywords
    And
    Break
    Do
    Else
    Elseif
    End
    False
    For
    Function
    Goto
    If
    In
    Local
    KNil
    Not
    Or
    Repeat
    Return
    Then
    True
    Until
    While
    # symbols
    Plus
    Minus
    Star
    Slash
    DSlash
    Percent
    Caret
    Hash
    Amp
    Tilde
    Pipe
    Shl
    Shr
    Eq
    Ne
    Le
    Ge
    Lt
    Gt
    Assign
    LParen
    RParen
    LBrace
    RBrace
    LBracket
    RBracket
    DColon
    Semi
    Colon
    Comma
    Dot
    Concat
    Dots
    # Not a token: stands for "no token read ahead" in the parser.
    None
  end

  record Token, kind : T, line : Int32, text : String = "", int : Int64 = 0_i64, float : Float64 = 0.0

  # Turns Lua source into tokens. Works on bytes, so any encoding passes through.
  class Lexer
    KEYWORDS = {
      "and" => T::And, "break" => T::Break, "do" => T::Do, "else" => T::Else, "elseif" => T::Elseif,
      "end" => T::End, "false" => T::False, "for" => T::For, "function" => T::Function, "goto" => T::Goto,
      "if" => T::If, "in" => T::In, "local" => T::Local, "nil" => T::KNil, "not" => T::Not, "or" => T::Or,
      "repeat" => T::Repeat, "return" => T::Return, "then" => T::Then, "true" => T::True,
      "until" => T::Until, "while" => T::While,
    }

    getter line : Int32 = 1
    @string_start = 0

    def initialize(source : String, @chunk : String)
      @src = source.to_slice
      @pos = 0
      # A first line starting with '#' is skipped, as in the reference implementation.
      if peek === '#'
        while @pos < @src.size && !(peek === '\n')
          @pos += 1
        end
      end
    end

    def error(message : String, near : String? = nil, line : Int32 = @line) : NoReturn
      message = "#{message} near #{near}" if near
      raise SyntaxError.new("#{@chunk}:#{line}: #{message}")
    end

    @[AlwaysInline]
    private def peek(offset : Int32 = 0) : UInt8
      position = @pos + offset
      position < @src.size ? @src.unsafe_fetch(position) : 0_u8
    end

    private def eof? : Bool
      @pos >= @src.size
    end

    private def digit?(byte : UInt8) : Bool
      0x30 <= byte <= 0x39
    end

    private def name_start?(byte : UInt8) : Bool
      (0x61 <= byte <= 0x7a) || (0x41 <= byte <= 0x5a) || byte == 0x5f
    end

    private def hex_value(byte : UInt8) : Int32
      case byte
      when 0x30..0x39 then byte.to_i32 - 0x30
      when 0x41..0x46 then byte.to_i32 - 0x41 + 10
      when 0x61..0x66 then byte.to_i32 - 0x61 + 10
      else                 -1
      end
    end

    private def newline : Nil
      first = peek
      @pos += 1
      @pos += 1 if (peek === '\n' || peek === '\r') && peek != first
      @line += 1
    end

    def next_token : Token
      loop do
        return Token.new(T::EOF, @line) if eof?
        byte = peek
        case byte
        when 0x0a, 0x0d
          newline
        when 0x20, 0x09, 0x0b, 0x0c
          @pos += 1
        when 0x2d # -
          unless peek(1) === '-'
            @pos += 1
            return Token.new(T::Minus, @line)
          end
          @pos += 2
          if peek === '[' && (level = long_bracket_level) >= 0
            read_long(level, comment: true)
          else
            while !eof? && !(peek === '\n') && !(peek === '\r')
              @pos += 1
            end
          end
        else
          return scan(byte)
        end
      end
    end

    private def symbol(kind : T, width : Int32) : Token
      @pos += width
      Token.new(kind, @line)
    end

    private def scan(byte : UInt8) : Token
      case byte.unsafe_chr
      when '+' then symbol(T::Plus, 1)
      when '*' then symbol(T::Star, 1)
      when '/' then peek(1) === '/' ? symbol(T::DSlash, 2) : symbol(T::Slash, 1)
      when '%' then symbol(T::Percent, 1)
      when '^' then symbol(T::Caret, 1)
      when '#' then symbol(T::Hash, 1)
      when '&' then symbol(T::Amp, 1)
      when '|' then symbol(T::Pipe, 1)
      when '~' then peek(1) === '=' ? symbol(T::Ne, 2) : symbol(T::Tilde, 1)
      when '<'
        if peek(1) === '<'
          symbol(T::Shl, 2)
        elsif peek(1) === '='
          symbol(T::Le, 2)
        else
          symbol(T::Lt, 1)
        end
      when '>'
        if peek(1) === '>'
          symbol(T::Shr, 2)
        elsif peek(1) === '='
          symbol(T::Ge, 2)
        else
          symbol(T::Gt, 1)
        end
      when '=' then peek(1) === '=' ? symbol(T::Eq, 2) : symbol(T::Assign, 1)
      when '(' then symbol(T::LParen, 1)
      when ')' then symbol(T::RParen, 1)
      when '{' then symbol(T::LBrace, 1)
      when '}' then symbol(T::RBrace, 1)
      when ']' then symbol(T::RBracket, 1)
      when ';' then symbol(T::Semi, 1)
      when ',' then symbol(T::Comma, 1)
      when ':' then peek(1) === ':' ? symbol(T::DColon, 2) : symbol(T::Colon, 1)
      when '['
        level = long_bracket_level
        if level >= 0
          line = @line
          Token.new(T::String, line, read_long(level, comment: false))
        else
          symbol(T::LBracket, 1)
        end
      when '.'
        if peek(1) === '.'
          peek(2) === '.' ? symbol(T::Dots, 3) : symbol(T::Concat, 2)
        elsif digit?(peek(1))
          read_number
        else
          symbol(T::Dot, 1)
        end
      when '"', '\''
        read_string(byte)
      else
        if digit?(byte)
          read_number
        elsif name_start?(byte)
          start = @pos
          while name_start?(peek) || digit?(peek)
            @pos += 1
          end
          text = String.new(@src[start, @pos - start])
          if keyword = KEYWORDS[text]?
            Token.new(keyword, @line, text)
          else
            Token.new(T::Name, @line, text)
          end
        else
          error("unexpected symbol", quote_byte(byte))
        end
      end
    end

    private def quote_byte(byte : UInt8) : String
      0x20 <= byte < 0x7f ? "'#{byte.unsafe_chr}'" : "'<\\#{byte}>'"
    end

    # At '[': the level of a long bracket opening here ("[[" is 0, "[=[" is 1), or -1.
    private def long_bracket_level : Int32
      level = 0
      while peek(1 + level) === '='
        level += 1
      end
      peek(1 + level) === '[' ? level : -1
    end

    private def read_long(level : Int32, comment : Bool) : String
      start_line = @line
      @pos += level + 2
      newline if peek === '\n' || peek === '\r'
      buffer = IO::Memory.new
      loop do
        if eof?
          what = comment ? "comment" : "string"
          error("unfinished long #{what} (starting at line #{start_line})", "<eof>")
        end
        byte = peek
        if byte === ']'
          count = 0
          while peek(1 + count) === '='
            count += 1
          end
          if count == level && peek(1 + count) === ']'
            @pos += level + 2
            break
          end
          buffer.write_byte(byte) unless comment
          @pos += 1
        elsif byte === '\n' || byte === '\r'
          newline
          buffer.write_byte(0x0a_u8) unless comment
        else
          buffer.write_byte(byte) unless comment
          @pos += 1
        end
      end
      comment ? "" : String.new(buffer.to_slice)
    end

    private def read_number : Token
      start = @pos
      exponent = 'e'
      if peek === '0' && (peek(1) | 0x20) === 'x'
        exponent = 'p'
        @pos += 2
      end
      loop do
        byte = peek
        if (byte | 0x20) === exponent && (peek(1) === '+' || peek(1) === '-')
          @pos += 2
        elsif hex_value(byte) >= 0 || byte === '.' || (byte | 0x20) === exponent
          @pos += 1
        else
          break
        end
      end
      # A numeral directly followed by a letter is malformed.
      while name_start?(peek) || digit?(peek)
        @pos += 1
      end
      text = String.new(@src[start, @pos - start])
      case value = Num.parse(text)
      when Int64   then Token.new(T::Int, @line, text, int: value)
      when Float64 then Token.new(T::Float, @line, text, float: value)
      else              error("malformed number", "'#{text}'")
      end
    end

    private def read_string(quote : UInt8) : Token
      line = @line
      @string_start = @pos
      @pos += 1
      buffer = IO::Memory.new
      loop do
        error("unfinished string", "<eof>") if eof?
        byte = peek
        if byte == quote
          @pos += 1
          break
        elsif byte === '\n' || byte === '\r'
          error("unfinished string", "'#{raw_string}'")
        elsif byte === '\\'
          @pos += 1
          read_escape(buffer)
        else
          buffer.write_byte(byte)
          @pos += 1
        end
      end
      Token.new(T::String, line, String.new(buffer.to_slice))
    end

    # The source text of the string being read, for messages.
    private def raw_string : String
      String.new(@src[@string_start, Math.min(@pos, @src.size) - @string_start])
    end

    private def read_escape(buffer : IO::Memory) : Nil
      error("unfinished string", "<eof>") if eof?
      byte = peek
      @pos += 1
      case byte.unsafe_chr
      when 'n'  then buffer.write_byte(0x0a_u8)
      when 't'  then buffer.write_byte(0x09_u8)
      when 'r'  then buffer.write_byte(0x0d_u8)
      when 'a'  then buffer.write_byte(0x07_u8)
      when 'b'  then buffer.write_byte(0x08_u8)
      when 'f'  then buffer.write_byte(0x0c_u8)
      when 'v'  then buffer.write_byte(0x0b_u8)
      when '\\' then buffer.write_byte(0x5c_u8)
      when '"'  then buffer.write_byte(0x22_u8)
      when '\'' then buffer.write_byte(0x27_u8)
      when '\n', '\r'
        @pos -= 1
        newline
        buffer.write_byte(0x0a_u8)
      when 'x'
        high = hex_value(peek)
        low = hex_value(peek(1))
        error("hexadecimal digit expected", "'#{raw_string}'") if high < 0 || low < 0
        @pos += 2
        buffer.write_byte((high * 16 + low).to_u8)
      when 'z'
        loop do
          current = peek
          if current === '\n' || current === '\r'
            newline
          elsif current == 0x20 || (0x09 <= current <= 0x0c)
            @pos += 1
          else
            break
          end
          break if eof?
        end
      when 'u'
        error("missing '{' in \\u{xxxx}", "'#{raw_string}'") unless peek === '{'
        @pos += 1
        code = 0_u64
        digits = 0
        while (digit = hex_value(peek)) >= 0
          code = code * 16 + digit
          error("UTF-8 value too large", "'#{raw_string}'") if code > 0x7FFFFFFF_u64
          digits += 1
          @pos += 1
        end
        error("hexadecimal digit expected", "'#{raw_string}'") if digits == 0
        error("missing '}' in \\u{xxxx}", "'#{raw_string}'") unless peek === '}'
        @pos += 1
        Lexer.utf8_encode(code.to_u32, buffer)
      else
        if digit?(byte)
          value = byte.to_i32 - 0x30
          2.times do
            break unless digit?(peek)
            value = value * 10 + (peek.to_i32 - 0x30)
            @pos += 1
          end
          error("decimal escape too large", "'#{raw_string}'") if value > 255
          buffer.write_byte(value.to_u8)
        else
          error("invalid escape sequence", "'#{raw_string}'")
        end
      end
    end

    # UTF-8 as Lua writes it: up to six bytes, for code points up to 2^31.
    def self.utf8_encode(code : UInt32, io : IO) : Nil
      if code < 0x80
        io.write_byte(code.to_u8)
      elsif code < 0x800
        io.write_byte((0xC0 | (code >> 6)).to_u8)
        io.write_byte((0x80 | (code & 0x3F)).to_u8)
      elsif code < 0x10000
        io.write_byte((0xE0 | (code >> 12)).to_u8)
        io.write_byte((0x80 | ((code >> 6) & 0x3F)).to_u8)
        io.write_byte((0x80 | (code & 0x3F)).to_u8)
      elsif code < 0x200000
        io.write_byte((0xF0 | (code >> 18)).to_u8)
        io.write_byte((0x80 | ((code >> 12) & 0x3F)).to_u8)
        io.write_byte((0x80 | ((code >> 6) & 0x3F)).to_u8)
        io.write_byte((0x80 | (code & 0x3F)).to_u8)
      elsif code < 0x4000000
        io.write_byte((0xF8 | (code >> 24)).to_u8)
        io.write_byte((0x80 | ((code >> 18) & 0x3F)).to_u8)
        io.write_byte((0x80 | ((code >> 12) & 0x3F)).to_u8)
        io.write_byte((0x80 | ((code >> 6) & 0x3F)).to_u8)
        io.write_byte((0x80 | (code & 0x3F)).to_u8)
      else
        io.write_byte((0xFC | (code >> 30)).to_u8)
        io.write_byte((0x80 | ((code >> 24) & 0x3F)).to_u8)
        io.write_byte((0x80 | ((code >> 18) & 0x3F)).to_u8)
        io.write_byte((0x80 | ((code >> 12) & 0x3F)).to_u8)
        io.write_byte((0x80 | ((code >> 6) & 0x3F)).to_u8)
        io.write_byte((0x80 | (code & 0x3F)).to_u8)
      end
    end
  end
end
