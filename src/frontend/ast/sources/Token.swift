import support
// Tokens — the lexer's output, the interface between lex and parse. Kept in the `ast` module
// (the syntactic interface) so `parse` (Lexer, Parser) depends on the format, not vice versa.

public enum TokenKind: Hashable {
    // Literals
    case intLit(Int)
    case doubleLit(Double)
    case boolLit(Bool)
    case stringLit(String)

    // Identifiers
    case ident(String)

    // Keywords
    case kwStruct, kwEnum, kwClass, kwActor
    case kwInterface
    case kwExtension
    case kwFunc, kwLet, kwVar
    case kwStatic
    case kwOn, kwFiber, kwTask, kwSelect
    case kwSwitch, kwCase, kwReturn
    case kwIf, kwElse
    case kwIn
    case kwWhile, kwFor, kwBreak, kwContinue
    case kwType, kwWhere   // associated types and their constraints (task 118)

    // Punctuation
    case lBrace, rBrace       // { }
    case lParen, rParen       // ( )
    case lBracket, rBracket   // [ ] — array literals and subscripts
    case colon                // :
    case arrow                // ->
    case dot                  // .
    case dotDotLt             // ..< — the half-open range
    case comma                // ,

    // Operators
    case eq                   // =
    case plusEq, minusEq, starEq, slashEq, percentEq   // += -= *= /= %=
    case ampEq, pipeEq, caretEq                         // &= |= ^= (`<<=` and `>>=` are recombined in the parser)
    case ampPlus, ampMinus, ampStar                     // &+ &- &* — wrapping arithmetic (`&<<` `&>>` are recombined)
    case ampPlusEq, ampMinusEq, ampStarEq               // &+= &-= &*=
    case plus, minus, star, slash, percent
    case eqEq, bangEq
    case lt, gt, ltEq, gtEq
    case amp                  // & — interface composition (type position) / bitwise-and (expression)
    case pipe                 // | — bitwise-or
    case ampAmp               // && — logical-and (short-circuit)
    case pipePipe             // || — logical-or (short-circuit)
    case caret                // ^ — bitwise-xor
    case tilde                // ~ — bitwise-not
    case bang                 // ! — logical-not

    case eof
}

public struct Token {
    public let kind: TokenKind
    public let span: Span
    // Convenience for call sites that only need the start line.
    public var line: Int { span.begin.line }

    public init(kind: TokenKind, span: Span) {
        self.kind = kind
        self.span = span
    }
}

extension TokenKind {
    // The source spelling of a keyword (`true`/`false` included, which lex as literals), or nil.
    public var keywordSpelling: String? {
        switch self {
        case .kwStruct: return "struct"
        case .kwEnum: return "enum"
        case .kwClass: return "class"
        case .kwActor: return "actor"
        case .kwInterface: return "interface"
        case .kwExtension: return "extension"
        case .kwFunc: return "fun"
        case .kwLet: return "let"
        case .kwVar: return "var"
        case .kwStatic: return "static"
        case .kwOn: return "on"
        case .kwFiber: return "fiber"
        case .kwTask: return "task"
        case .kwSelect: return "select"
        case .kwSwitch: return "switch"
        case .kwCase: return "case"
        case .kwReturn: return "return"
        case .kwIf: return "if"
        case .kwElse: return "else"
        case .kwIn: return "in"
        case .kwWhile: return "while"
        case .kwFor: return "for"
        case .kwType: return "type"
        case .kwWhere: return "where"
        case .kwBreak: return "break"
        case .kwContinue: return "continue"
        case .boolLit(let b): return b ? "true" : "false"
        default: return nil
        }
    }
}

extension Token: CustomStringConvertible {
    public var description: String { "\(span.begin.line): \(kind)" }
}
