module Lua
  # The syntax tree the parser hands to the compiler. Names are already resolved:
  # a local is a `LocalVar`, a captured variable an upvalue index, and a global an
  # index into `_ENV`.
  module AST
    class LocalVar
      getter name : String
      property? captured : Bool = false
      property? const : Bool = false
      # Register of a plain local, or cell slot of a captured one; set by the compiler.
      property reg : Int32 = -1
      property cell : Int32 = -1

      def initialize(@name : String)
      end
    end

    # One upvalue of a function: a captured local of the enclosing function, or
    # one of the enclosing function's own upvalues.
    class UpvalDesc
      getter name : String
      getter local : LocalVar?
      getter index : Int32
      getter? const : Bool

      def initialize(@name : String, @local : LocalVar?, @index : Int32, @const : Bool)
      end
    end

    enum BinOp
      Add
      Sub
      Mul
      Div
      Mod
      Pow
      IDiv
      BAnd
      BOr
      BXor
      Shl
      Shr
      Concat
      # The logical operators: the parser turns them into `Logical` nodes, so a
      # `Binop` never has one.
      And
      Or
      Eq
      Ne
      Lt
      Le
      Gt
      Ge

      def comparison? : Bool
        value >= Eq.value
      end
    end

    enum UnOp
      Neg
      BNot
      Not
      Len
    end

    abstract class Expr
      property line : Int32 = 0
      # Height of the tree below this node; bounded so the compiler cannot overflow the stack.
      property depth : Int32 = 1
    end

    class Const < Expr
      getter value : Value

      def initialize(@value : Value)
      end
    end

    class Vararg < Expr
    end

    class LocalRef < Expr
      getter var : LocalVar

      def initialize(@var : LocalVar)
      end
    end

    class UpvalRef < Expr
      getter index : Int32
      getter name : String

      def initialize(@index : Int32, @name : String)
      end
    end

    class Index < Expr
      getter obj : Expr
      getter key : Expr

      def initialize(@obj : Expr, @key : Expr)
      end
    end

    class Call < Expr
      getter fn : Expr
      getter args : Array(Expr)

      def initialize(@fn : Expr, @args : Array(Expr))
      end
    end

    class MethodCall < Expr
      getter obj : Expr
      getter name : String
      getter args : Array(Expr)

      def initialize(@obj : Expr, @name : String, @args : Array(Expr))
      end
    end

    class Binop < Expr
      getter op : BinOp
      getter left : Expr
      getter right : Expr

      def initialize(@op : BinOp, @left : Expr, @right : Expr)
      end
    end

    class Unop < Expr
      getter op : UnOp
      getter operand : Expr

      def initialize(@op : UnOp, @operand : Expr)
      end
    end

    class Logical < Expr
      getter? and : Bool
      getter left : Expr
      getter right : Expr

      def initialize(@and : Bool, @left : Expr, @right : Expr)
      end
    end

    # A parenthesized expression: keeps only the first value of a call or `...`.
    class Paren < Expr
      getter inner : Expr

      def initialize(@inner : Expr)
      end
    end

    class FuncExpr < Expr
      getter func : FuncDef

      def initialize(@func : FuncDef)
      end
    end

    record TableItem, key : Expr?, value : Expr

    class TableCons < Expr
      getter items : Array(TableItem)

      def initialize(@items : Array(TableItem))
      end
    end

    class FuncDef
      property params = [] of LocalVar
      property? vararg : Bool = false
      property body = [] of Stmt
      property upvals = [] of UpvalDesc
      property line : Int32 = 0
      property last_line : Int32 = 0
      property name : String = "?"
    end

    abstract class Stmt
      property line : Int32 = 0
    end

    class LocalStmt < Stmt
      getter vars : Array(LocalVar)
      getter exprs : Array(Expr)

      def initialize(@vars : Array(LocalVar), @exprs : Array(Expr))
      end
    end

    class AssignStmt < Stmt
      getter targets : Array(Expr)
      getter exprs : Array(Expr)

      def initialize(@targets : Array(Expr), @exprs : Array(Expr))
      end
    end

    class CallStmt < Stmt
      getter call : Expr

      def initialize(@call : Expr)
      end
    end

    class DoStmt < Stmt
      getter body : Array(Stmt)

      def initialize(@body : Array(Stmt))
      end
    end

    class WhileStmt < Stmt
      getter cond : Expr
      getter body : Array(Stmt)

      def initialize(@cond : Expr, @body : Array(Stmt))
      end
    end

    class RepeatStmt < Stmt
      getter body : Array(Stmt)
      getter cond : Expr

      def initialize(@body : Array(Stmt), @cond : Expr)
      end
    end

    class IfStmt < Stmt
      getter clauses : Array({Expr, Array(Stmt)})
      getter else_body : Array(Stmt)?

      def initialize(@clauses : Array({Expr, Array(Stmt)}), @else_body : Array(Stmt)?)
      end
    end

    class NumForStmt < Stmt
      getter var : LocalVar
      getter start : Expr
      getter limit : Expr
      getter step : Expr?
      getter body : Array(Stmt)

      def initialize(@var : LocalVar, @start : Expr, @limit : Expr, @step : Expr?, @body : Array(Stmt))
      end
    end

    class GenForStmt < Stmt
      getter vars : Array(LocalVar)
      getter exprs : Array(Expr)
      getter body : Array(Stmt)

      def initialize(@vars : Array(LocalVar), @exprs : Array(Expr), @body : Array(Stmt))
      end
    end

    class LocalFuncStmt < Stmt
      getter var : LocalVar
      getter func : FuncExpr

      def initialize(@var : LocalVar, @func : FuncExpr)
      end
    end

    class ReturnStmt < Stmt
      getter exprs : Array(Expr)

      def initialize(@exprs : Array(Expr))
      end
    end

    class BreakStmt < Stmt
    end

    class GotoStmt < Stmt
      getter label : String

      def initialize(@label : String)
      end
    end

    class LabelStmt < Stmt
      getter name : String

      def initialize(@name : String)
      end
    end
  end
end
