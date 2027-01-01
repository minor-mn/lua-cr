module Lua
  # Recursive-descent parser for Lua 5.4. Produces an `AST::FuncDef` for the chunk.
  class Parser
    include AST

    MAX_LEVELS = 200
    MAX_DEPTH  = 800
    MAX_LOCALS = 200
    MAX_UPVALS = 255

    private class FuncState
      getter parent : FuncState?
      getter func : FuncDef
      getter active = [] of LocalVar
      # Deepest expression tree of the function, nested functions included.
      property max_depth : Int32 = 0

      def initialize(@parent : FuncState?, @func : FuncDef)
      end

      def find_local(name : String) : LocalVar?
        index = @active.size - 1
        while index >= 0
          var = @active.unsafe_fetch(index)
          return var if var.name == name
          index -= 1
        end
        nil
      end
    end

    SYMBOLS = {
      T::Plus => "+", T::Minus => "-", T::Star => "*", T::Slash => "/", T::DSlash => "//",
      T::Percent => "%", T::Caret => "^", T::Hash => "#", T::Amp => "&", T::Tilde => "~",
      T::Pipe => "|", T::Shl => "<<", T::Shr => ">>", T::Eq => "==", T::Ne => "~=", T::Le => "<=",
      T::Ge => ">=", T::Lt => "<", T::Gt => ">", T::Assign => "=", T::LParen => "(", T::RParen => ")",
      T::LBrace => "{", T::RBrace => "}", T::LBracket => "[", T::RBracket => "]", T::DColon => "::",
      T::Semi => ";", T::Colon => ":", T::Comma => ",", T::Dot => ".", T::Concat => "..", T::Dots => "...",
    }

    @tok : Token
    @ahead : Token = Token.new(T::None, 0)
    @fs : FuncState

    def initialize(source : String, @chunk : String)
      @lexer = Lexer.new(source, @chunk)
      main = FuncDef.new
      main.vararg = true
      main.name = "main chunk"
      main.upvals << UpvalDesc.new("_ENV", nil, 0, false)
      @fs = FuncState.new(nil, main)
      @levels = 0
      @tok = @lexer.next_token
    end

    def parse : FuncDef
      func = @fs.func
      func.body = block
      error("'<eof>' expected") unless @tok.kind.eof?
      func.last_line = @tok.line
      func
    end

    # --- token helpers -------------------------------------------------------------

    private def advance : Token
      current = @tok
      if @ahead.kind.none?
        @tok = @lexer.next_token
      else
        @tok = @ahead
        @ahead = Token.new(T::None, 0)
      end
      current
    end

    private def peek_kind : T
      @ahead = @lexer.next_token if @ahead.kind.none?
      @ahead.kind
    end

    private def token_text(token : Token) : String
      case token.kind
      when .eof?                  then "<eof>"
      when .name?, .int?, .float? then "'#{token.text}'"
      when .string?               then "'#{token.text.inspect_unquoted}'"
      else
        "'#{SYMBOLS[token.kind]? || token.text}'"
      end
    end

    private def error(message : String, token : Token = @tok) : NoReturn
      @lexer.error(message, token_text(token), token.line)
    end

    private def error_at(message : String, line : Int32) : NoReturn
      @lexer.error(message, nil, line)
    end

    private def accept(kind : T) : Bool
      return false unless @tok.kind == kind
      advance
      true
    end

    private def kind_text(kind : T) : String
      SYMBOLS[kind]? || kind.to_s.downcase
    end

    private def expect(kind : T) : Token
      error("'#{kind_text(kind)}' expected") unless @tok.kind == kind
      advance
    end

    private def expect_match(what : T, who : T, line : Int32) : Nil
      return if accept(what)
      if line == @tok.line
        error("'#{kind_text(what)}' expected")
      else
        error("'#{kind_text(what)}' expected (to close '#{kind_text(who)}' at line #{line})")
      end
    end

    private def expect_name : String
      error("<name> expected") unless @tok.kind.name?
      advance.text
    end

    private def enter_level : Nil
      @levels += 1
      error("chunk has too many syntax levels") if @levels > MAX_LEVELS
    end

    private def leave_level : Nil
      @levels -= 1
    end

    # Finishes a node that has no, one or two child expressions.
    private def node(expr : Expr, line : Int32) : Expr
      expr.line = line
      set_depth(expr, 1)
      expr
    end

    private def node(expr : Expr, line : Int32, child : Expr) : Expr
      expr.line = line
      set_depth(expr, child.depth + 1)
      expr
    end

    private def node(expr : Expr, line : Int32, first : Expr, second : Expr) : Expr
      expr.line = line
      set_depth(expr, Math.max(first.depth, second.depth) + 1)
      expr
    end

    private def set_depth(expr : Expr, depth : Int32) : Nil
      error("chunk has too many syntax levels") if depth > MAX_DEPTH
      @fs.max_depth = depth if depth > @fs.max_depth
      expr.depth = depth
    end

    private def max_depth(exprs : Array(Expr)) : Int32
      depth = 0
      exprs.each { |expr| depth = expr.depth if expr.depth > depth }
      depth
    end

    # --- scopes --------------------------------------------------------------------

    private def declare(name : String) : LocalVar
      LocalVar.new(name)
    end

    private def activate(var : LocalVar) : Nil
      error("too many local variables in function") if @fs.active.size >= MAX_LOCALS
      @fs.active << var
    end

    private def resolve(name : String, line : Int32) : Expr
      if var = @fs.find_local(name)
        node(LocalRef.new(var), line)
      elsif (index = upval_index(@fs, name)) >= 0
        node(UpvalRef.new(index, name), line)
      else
        env = resolve("_ENV", line)
        node(Index.new(env, node(Const.new(name), line)), line, env)
      end
    end

    # Index of the upvalue `name` of a function (added when an enclosing
    # function has such a variable), or -1 when the name is a global.
    private def upval_index(fs : FuncState, name : String) : Int32
      upvals = fs.func.upvals
      upvals.each_with_index do |upval, index|
        return index if upval.name == name
      end
      parent = fs.parent
      return -1 unless parent
      if var = parent.find_local(name)
        var.captured = true
        desc = UpvalDesc.new(name, var, -1, var.const?)
      elsif (index = upval_index(parent, name)) >= 0
        desc = UpvalDesc.new(name, nil, index, parent.func.upvals[index].const?)
      else
        return -1
      end
      error("too many upvalues") if upvals.size >= MAX_UPVALS
      upvals << desc
      upvals.size - 1
    end

    # --- statements ----------------------------------------------------------------

    private def block_end? : Bool
      case @tok.kind
      when .eof?, .end?, .else?, .elseif?, .until? then true
      else                                              false
      end
    end

    # Parses statements up to the end of the block; the locals declared are dropped afterwards.
    private def block(vars : Array(LocalVar)? = nil) : Array(Stmt)
      enter_level
      saved = @fs.active.size
      vars.try &.each { |var| activate(var) }
      stmts = statements
      @fs.active.truncate(0, saved)
      leave_level
      stmts
    end

    private def statements : Array(Stmt)
      stmts = [] of Stmt
      until block_end?
        if @tok.kind.return?
          stmts << return_stmt
          break
        end
        if stmt = statement
          stmts << stmt
        end
      end
      stmts
    end

    private def statement : Stmt?
      line = @tok.line
      stmt = case @tok.kind
             when .semi?
               advance
               return nil
             when .if? then if_stmt
             when .while?
               advance
               cond = expression
               expect(T::Do)
               body = block
               expect_match(T::End, T::While, line)
               WhileStmt.new(cond, body)
             when .do?
               advance
               body = block
               expect_match(T::End, T::Do, line)
               DoStmt.new(body)
             when .for? then for_stmt
             when .repeat?
               advance
               enter_level
               saved = @fs.active.size
               body = statements
               expect_match(T::Until, T::Repeat, line)
               cond = expression
               @fs.active.truncate(0, saved)
               leave_level
               RepeatStmt.new(body, cond)
             when .function? then function_stmt
             when .local?
               advance
               @tok.kind.function? ? local_function : local_stmt
             when .d_colon?
               advance
               name = expect_name
               expect(T::DColon)
               LabelStmt.new(name)
             when .break?
               advance
               BreakStmt.new
             when .goto?
               advance
               GotoStmt.new(expect_name)
             else
               expr_stmt
             end
      stmt.line = line
      stmt
    end

    private def return_stmt : Stmt
      line = advance.line
      exprs = [] of Expr
      unless block_end? || @tok.kind.semi?
        exprs = expression_list
      end
      accept(T::Semi)
      error("'<eof>' expected") unless block_end?
      stmt = ReturnStmt.new(exprs)
      stmt.line = line
      stmt
    end

    private def if_stmt : Stmt
      line = @tok.line
      clauses = [] of {Expr, Array(Stmt)}
      else_body = nil
      advance
      cond = expression
      expect(T::Then)
      clauses << {cond, block}
      loop do
        if accept(T::Elseif)
          cond = expression
          expect(T::Then)
          clauses << {cond, block}
        elsif accept(T::Else)
          else_body = block
          expect_match(T::End, T::If, line)
          break
        else
          expect_match(T::End, T::If, line)
          break
        end
      end
      IfStmt.new(clauses, else_body)
    end

    private def for_stmt : Stmt
      line = advance.line
      first = expect_name
      if accept(T::Assign)
        start = expression
        expect(T::Comma)
        limit = expression
        step = accept(T::Comma) ? expression : nil
        expect(T::Do)
        var = declare(first)
        body = block([var])
        expect_match(T::End, T::For, line)
        NumForStmt.new(var, start, limit, step, body)
      else
        names = [first]
        while accept(T::Comma)
          names << expect_name
        end
        expect(T::In)
        exprs = expression_list
        expect(T::Do)
        vars = names.map { |name| declare(name) }
        body = block(vars)
        expect_match(T::End, T::For, line)
        GenForStmt.new(vars, exprs, body)
      end
    end

    private def function_stmt : Stmt
      line = advance.line
      name = expect_name
      target = resolve(name, line)
      full_name = name
      method = false
      loop do
        if accept(T::Dot)
          key = expect_name
          full_name = "#{full_name}.#{key}"
          target = node(Index.new(target, node(Const.new(key), line)), line, target)
        elsif accept(T::Colon)
          key = expect_name
          full_name = "#{full_name}:#{key}"
          target = node(Index.new(target, node(Const.new(key), line)), line, target)
          method = true
          break
        else
          break
        end
      end
      check_assignable(target)
      func = function_body(line, method, full_name)
      AssignStmt.new([target] of Expr, [func] of Expr)
    end

    private def local_function : Stmt
      line = advance.line
      name = expect_name
      var = declare(name)
      activate(var)
      func = function_body(line, false, name)
      LocalFuncStmt.new(var, func)
    end

    private def local_stmt : Stmt
      vars = [] of LocalVar
      loop do
        var = declare(expect_name)
        if accept(T::Lt)
          attrib = expect_name
          case attrib
          when "const" then var.const = true
          when "close" then error_at("to-be-closed variables are not supported", @tok.line)
          else              error("unknown attribute '#{attrib}'")
          end
          expect(T::Gt)
        end
        vars << var
        break unless accept(T::Comma)
      end
      exprs = accept(T::Assign) ? expression_list : [] of Expr
      vars.each { |var| activate(var) }
      LocalStmt.new(vars, exprs)
    end

    private def check_assignable(target : Expr) : Nil
      case target
      when LocalRef
        error_at("attempt to assign to const variable '#{target.var.name}'", target.line) if target.var.const?
      when UpvalRef
        if @fs.func.upvals[target.index].const?
          error_at("attempt to assign to const variable '#{target.name}'", target.line)
        end
      when Index
        # always assignable
      else
        error("syntax error")
      end
    end

    private def expr_stmt : Stmt
      first = suffixed_expression
      if @tok.kind.assign? || @tok.kind.comma?
        targets = [first] of Expr
        check_assignable(first)
        while accept(T::Comma)
          target = suffixed_expression
          check_assignable(target)
          targets << target
        end
        expect(T::Assign)
        AssignStmt.new(targets, expression_list)
      else
        error("syntax error") unless first.is_a?(Call) || first.is_a?(MethodCall)
        CallStmt.new(first)
      end
    end

    # --- expressions ---------------------------------------------------------------

    private def expression_list : Array(Expr)
      exprs = [expression] of Expr
      while accept(T::Comma)
        exprs << expression
      end
      exprs
    end

    private def expression : Expr
      sub_expression(0)
    end

    # A binary operator with its left and right binding power. A token that is
    # no operator has binding power 0, which never binds.
    private record Operator, op : BinOp, left : Int32, right : Int32

    private def binary_op(kind : T) : Operator
      case kind
      when .or?      then Operator.new(BinOp::Or, 1, 1)
      when .and?     then Operator.new(BinOp::And, 2, 2)
      when .lt?      then Operator.new(BinOp::Lt, 3, 3)
      when .gt?      then Operator.new(BinOp::Gt, 3, 3)
      when .le?      then Operator.new(BinOp::Le, 3, 3)
      when .ge?      then Operator.new(BinOp::Ge, 3, 3)
      when .ne?      then Operator.new(BinOp::Ne, 3, 3)
      when .eq?      then Operator.new(BinOp::Eq, 3, 3)
      when .pipe?    then Operator.new(BinOp::BOr, 4, 4)
      when .tilde?   then Operator.new(BinOp::BXor, 5, 5)
      when .amp?     then Operator.new(BinOp::BAnd, 6, 6)
      when .shl?     then Operator.new(BinOp::Shl, 7, 7)
      when .shr?     then Operator.new(BinOp::Shr, 7, 7)
      when .concat?  then Operator.new(BinOp::Concat, 9, 8)
      when .plus?    then Operator.new(BinOp::Add, 10, 10)
      when .minus?   then Operator.new(BinOp::Sub, 10, 10)
      when .star?    then Operator.new(BinOp::Mul, 11, 11)
      when .slash?   then Operator.new(BinOp::Div, 11, 11)
      when .d_slash? then Operator.new(BinOp::IDiv, 11, 11)
      when .percent? then Operator.new(BinOp::Mod, 11, 11)
      when .caret?   then Operator.new(BinOp::Pow, 14, 13)
      else                Operator.new(BinOp::Or, 0, 0)
      end
    end

    UNARY_PRIORITY = 12

    private def sub_expression(limit : Int32) : Expr
      enter_level
      line = @tok.line
      unary = case @tok.kind
              when .not?   then UnOp::Not
              when .minus? then UnOp::Neg
              when .tilde? then UnOp::BNot
              when .hash?  then UnOp::Len
              end
      if unary
        advance
        operand = sub_expression(UNARY_PRIORITY)
        left = fold_unary(unary, operand, line)
      else
        left = simple_expression
      end
      while (info = binary_op(@tok.kind)).left > limit
        op_line = advance.line
        right = sub_expression(info.right)
        op = info.op
        if op.and? || op.or?
          left = node(Logical.new(op.and?, left, right), op_line, left, right)
        else
          left = fold_binary(op, left, right, op_line)
        end
      end
      leave_level
      left
    end

    private def fold_unary(op : UnOp, operand : Expr, line : Int32) : Expr
      if operand.is_a?(Const)
        value = operand.value
        case op
        when .neg?
          return node(Const.new(0_i64 &- value), line) if value.is_a?(Int64)
          return node(Const.new(-value), line) if value.is_a?(Float64)
        when .not?
          return node(Const.new(value.nil? || value == false), line)
        end
      end
      node(Unop.new(op, operand), line, operand)
    end

    private def fold_binary(op : BinOp, left : Expr, right : Expr, line : Int32) : Expr
      if left.is_a?(Const) && right.is_a?(Const)
        a = left.value
        b = right.value
        folded = if a.is_a?(Int64) && b.is_a?(Int64)
                   case op
                   when .add? then a &+ b
                   when .sub? then a &- b
                   when .mul? then a &* b
                   end
                 elsif (a.is_a?(Int64) || a.is_a?(Float64)) && (b.is_a?(Int64) || b.is_a?(Float64))
                   x = a.to_f64
                   y = b.to_f64
                   result = case op
                            when .add? then x + y
                            when .sub? then x - y
                            when .mul? then x * y
                            when .div? then x / y
                            end
                   result if result && !result.nan? && result != 0.0
                 end
        return node(Const.new(folded), line) unless folded.nil?
      end
      node(Binop.new(op, left, right), line, left, right)
    end

    private def simple_expression : Expr
      token = @tok
      line = token.line
      case token.kind
      when .int?
        advance
        node(Const.new(token.int), line)
      when .float?
        advance
        node(Const.new(token.float), line)
      when .string?
        advance
        node(Const.new(token.text), line)
      when .k_nil?
        advance
        node(Const.new(nil), line)
      when .true?
        advance
        node(Const.new(true), line)
      when .false?
        advance
        node(Const.new(false), line)
      when .dots?
        advance
        error_at("cannot use '...' outside a vararg function", line) unless @fs.func.vararg?
        node(Vararg.new, line)
      when .l_brace?
        table_constructor
      when .function?
        advance
        function_body(line, false, "anonymous")
      else
        suffixed_expression
      end
    end

    private def primary_expression : Expr
      line = @tok.line
      case @tok.kind
      when .name?
        resolve(advance.text, line)
      when .l_paren?
        advance
        inner = expression
        expect_match(T::RParen, T::LParen, line)
        if inner.is_a?(Call) || inner.is_a?(MethodCall) || inner.is_a?(Vararg)
          node(Paren.new(inner), line, inner)
        else
          inner
        end
      else
        error("unexpected symbol")
      end
    end

    private def suffixed_expression : Expr
      expr = primary_expression
      loop do
        line = @tok.line
        case @tok.kind
        when .dot?
          advance
          key = node(Const.new(expect_name), line)
          expr = node(Index.new(expr, key), line, expr)
        when .l_bracket?
          advance
          key = expression
          expect(T::RBracket)
          expr = node(Index.new(expr, key), line, expr, key)
        when .colon?
          advance
          name = expect_name
          args = call_arguments
          call = MethodCall.new(expr, name, args)
          call.line = line
          set_depth(call, Math.max(expr.depth, max_depth(args)) + 1)
          expr = call
        when .l_paren?, .string?, .l_brace?
          args = call_arguments
          call = Call.new(expr, args)
          call.line = line
          set_depth(call, Math.max(expr.depth, max_depth(args)) + 1)
          expr = call
        else
          return expr
        end
      end
    end

    private def call_arguments : Array(Expr)
      line = @tok.line
      case @tok.kind
      when .string?
        [node(Const.new(advance.text), line)] of Expr
      when .l_brace?
        [table_constructor] of Expr
      when .l_paren?
        advance
        args = @tok.kind.r_paren? ? [] of Expr : expression_list
        expect_match(T::RParen, T::LParen, line)
        args
      else
        error("function arguments expected")
      end
    end

    private def table_constructor : Expr
      line = @tok.line
      expect(T::LBrace)
      enter_level
      items = [] of TableItem
      depth = 0
      until @tok.kind.r_brace?
        item_line = @tok.line
        if @tok.kind.name? && peek_kind.assign?
          key = node(Const.new(advance.text), item_line)
          advance
          value = expression
          items << TableItem.new(key, value)
        elsif @tok.kind.l_bracket?
          advance
          key = expression
          expect(T::RBracket)
          expect(T::Assign)
          value = expression
          depth = key.depth if key.depth > depth
          items << TableItem.new(key, value)
        else
          value = expression
          items << TableItem.new(nil, value)
        end
        depth = value.depth if value.depth > depth
        break unless accept(T::Comma) || accept(T::Semi)
      end
      expect_match(T::RBrace, T::LBrace, line)
      leave_level
      table = TableCons.new(items)
      table.line = line
      set_depth(table, depth + 1)
      table
    end

    private def function_body(line : Int32, method : Bool, name : String) : FuncExpr
      func = FuncDef.new
      func.line = line
      func.name = name
      fs = FuncState.new(@fs, func)
      @fs = fs
      saved_levels = @levels
      enter_level
      if method
        var = declare("self")
        func.params << var
        activate(var)
      end
      expect(T::LParen)
      unless @tok.kind.r_paren?
        loop do
          if accept(T::Dots)
            func.vararg = true
            break
          end
          var = declare(expect_name)
          func.params << var
          activate(var)
          break unless accept(T::Comma)
        end
      end
      expect(T::RParen)
      func.body = statements
      func.last_line = @tok.line
      expect_match(T::End, T::Function, line)
      @levels = saved_levels
      @fs = fs.parent.not_nil!
      expr = FuncExpr.new(func)
      expr.line = line
      # The compiler recurses into the body, so its depth counts here too.
      set_depth(expr, fs.max_depth + 1)
      expr
    end
  end
end
