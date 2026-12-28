import Foundation

/// Commands that act like macros but aren't defined as a macro, function, or symbol.
/// Used in `isDefined`.
let implicitCommands: Set<String> = ["^", "_", "\\limits", "\\nolimits"]

/// Handler type for function-based macros (e.g. \TextOrMath, \@ifstar).
/// Takes the MacroExpander and returns tokens to push onto the stack.
typealias MacroHandler = @Sendable (MacroExpander) throws(ParseError) -> [Token]

/// A macro definition: string template, token list, or function.
enum MacroDefinition: Sendable {
    /// Simple string expansion (e.g. `\def\foo{bar}` → "bar")
    case text(String)
    /// Pre-tokenized expansion with argument count. `delimiters` holds the
    /// parameter text of a `\def` with delimited parameters: `delimiters[0]`
    /// precedes `#1`, `delimiters[i]` terminates `#i` (KaTeX `MacroExpansion.
    /// delimiters`). `nil` for ordinary undelimited macros.
    case tokens([Token], numArgs: Int, delimiters: [[String]]?)
    /// Function-based macro (consumes tokens directly, returns expansion)
    case function(MacroHandler)
}

/// Result of expanding a macro once. Internal (not private) so the
/// direct-call branch tests can observe `getExpansion`.
struct MacroExpansion {
    var tokens: [Token]
    var numArgs: Int
    var delimiters: [[String]]? = nil
}

/// A consumed macro argument. `tokens` are in *stack order* (reversed).
struct ConsumedArg {
    var tokens: [Token]
    var start: Token
    var end: Token
}

/// Scoped macro namespace supporting group nesting.
///
/// Two layers, exactly like KaTeX's `Namespace(builtins, globalMacros)`:
/// `builtins` is the prebuilt table shared read-only by every parse, and
/// `current` holds only this parse's definitions, shadowing builtins by
/// name. The layering is also a performance invariant (P-027): with a
/// single merged dictionary, the first `set` of a parse CoW-copied all
/// ~500 builtin entries — a large-malloc per `\begin{matrix}` (which
/// defines `\cr`). `current` stays tiny, so sets never touch the big table.
private struct MacroNamespace {
    let builtins: [String: MacroDefinition]
    var current: [String: MacroDefinition] = [:]
    var groupStack: [[String: MacroDefinition?]] = []
    /// First-byte filter over macro names — `get` runs once per token
    /// (performance log P-026). Grows on `set`, never shrinks: a bit left
    /// set by an undone definition costs one redundant hash, never a miss.
    var firstBytes = FirstByteSet()

    init(builtins: [String: MacroDefinition] = [:], firstBytes: FirstByteSet = FirstByteSet()) {
        self.builtins = builtins
        self.firstBytes = firstBytes
    }

    @inline(__always)
    func get(_ name: String) -> MacroDefinition? {
        guard firstBytes.mayContain(name) else { return nil }
        if !current.isEmpty, let def = current[name] {
            return def
        }
        return builtins[name]
    }

    mutating func set(_ name: String, _ def: MacroDefinition) {
        firstBytes.insert(firstByteOf: name)
        if !groupStack.isEmpty {
            let last = groupStack.count - 1
            if groupStack[last][name] == nil {
                groupStack[last][name] = .some(current[name])
            }
        }
        current[name] = def
    }

    mutating func setGlobal(_ name: String, _ def: MacroDefinition) {
        firstBytes.insert(firstByteOf: name)
        // A global assignment survives group exit: drop any pending undo
        // records for this name so endGroup doesn't restore an older local
        // value over it (KaTeX Namespace.set with global=true).
        for i in groupStack.indices {
            groupStack[i][name] = nil
        }
        current[name] = def
    }

    func has(_ name: String) -> Bool {
        current[name] != nil || builtins[name] != nil
    }

    mutating func beginGroup() {
        groupStack.append([:])
    }

    mutating func endGroup() {
        guard let undo = groupStack.popLast() else { return }
        for (name, oldValue) in undo {
            switch oldValue {
            case .some(let def): current[name] = def
            case .none: current[name] = nil
            }
        }
    }

    mutating func endGroups() {
        while !groupStack.isEmpty {
            endGroup()
        }
    }
}

/// Tokenize a macro expansion string into stack order (same as
/// ``MacroDefinition/text(_:)`` bodies).
func lexStringToStackTokens(_ text: String) -> [Token] {
    var bodyLexer = Lexer(text)
    var tokens: [Token] = []
    while true {
        let tok = bodyLexer.lex()
        if tok.isEOF { break }
        tokens.append(tok)
    }
    tokens.reverse()
    return tokens
}

private func dotscSpaceAfter(_ next: String) -> Bool {
    switch next {
    case ")", "]", "\\rbrack", "\\}", "\\rbrace", "\\rangle", "\\rceil",
        "\\rfloor", "\\rgroup", "\\rmoustache", "\\right", "\\bigr",
        "\\biggr", "\\Bigr", "\\Biggr", "$", ";", ".":
        true
    default:
        false
    }
}

/// The MacroExpander (or "gullet") manages macro expansion.
///
/// It sits between the Lexer (mouth) and the Parser (stomach).
/// Tokens are read from the lexer, pushed onto an internal stack,
/// and macros are expanded until only non-expandable tokens remain.
///
/// Modeled after KaTeX's MacroExpander.ts.
final class MacroExpander {
    // The gullet is strictly single-threaded and never aliases these
    // properties through overlapping inout accesses (verified: `lexer.lex()`
    // and the `stack`/`macros` mutations never re-enter MacroExpander while
    // the access is live). Dynamic exclusivity checks on them cost ~4 % of
    // total parse time (performance log P-025), so they are opted out.
    @exclusivity(unchecked) var lexer: Lexer
    @exclusivity(unchecked) var mode: Mode
    @exclusivity(unchecked) private var stack: [Token] = []
    @exclusivity(unchecked) private var macros = MacroNamespace()
    @exclusivity(unchecked) private var expansionCount = 0
    private let maxExpand = 1000
    // Budget intermediate token copies separately from TeX's expansion
    // count. Includes nested re-parsing of CD rows and braket arguments.
    private var remainingTokens = 65_536
    private lazy var chemistry = MhChemBudget()

    func chargeTokens(_ count: Int) throws(ParseError) {
        guard count <= remainingTokens else { throw Self.expansionError }
        remainingTokens -= count
    }

    private static var expansionError: ParseError {
        ParseError("Too many expansions: infinite loop or need to increase maxExpand setting")
    }

    init(_ input: String, mode: Mode) {
        self.lexer = Lexer(input)
        self.mode = mode
        // Shared read-only builtin layer: O(1) per parse instead of ~370
        // dictionary inserts (P-009), and immune to CoW copies (P-027).
        macros = MacroNamespace(
            builtins: Self.builtinMacroTable, firstBytes: Self.builtinMacroFirstBytes)
    }

    func setMacro(_ name: String, _ def: MacroDefinition) {
        macros.set(name, def)
    }

    func setMacroGlobal(_ name: String, _ def: MacroDefinition) {
        macros.setGlobal(name, def)
    }

    func setTextMacro(_ name: String, _ text: String) {
        macros.set(name, .text(text))
    }

    func getMacro(_ name: String) -> MacroDefinition? {
        macros.get(name)
    }

    /// Expand a list of tokens fully (for \edef/\xdef).
    func expandTokens(_ tokens: [Token]) throws(ParseError) -> [Token] {
        guard stackHasHeadroom(above: stackFloorAddress(headroom: minimumParseStackHeadroom))
        else { throw ParseError.insufficientStack }
        try chargeTokens(tokens.count)
        let savedStack = stack
        stack = tokens
        defer { stack = savedStack }

        var result: [Token] = []
        while !stack.isEmpty {
            let expanded = try expandOnce(expandableOnly: false)
            if !expanded, var tok = stack.popLast() {
                if tok.isEOF { break }
                // KaTeX MacroExpander.expandTokens: `\noexpand`'s protection
                // applies to THIS expansion only — clear the flags so the
                // token expands normally when the \edef'd macro is later
                // used. (KaTeX-correctness fix; RaTeX keeps the flags and
                // renders `\edef\z{\noexpand\alpha}\z` as empty.)
                if tok.treatAsRelax {
                    tok.noexpand = false
                    tok.treatAsRelax = false
                }
                // Charge the fully expanded output as it is produced.
                // A definition may be expanded again before it is used.
                try countExpansion(1)
                result.append(tok)
            }
        }

        result.reverse()
        return result
    }

    func switchMode(_ newMode: Mode) {
        mode = newMode
    }

    func beginGroup() {
        macros.beginGroup()
    }

    func endGroup() {
        macros.endGroup()
    }

    func endGroups() {
        macros.endGroups()
    }

    /// Returns the topmost token on the stack, without expanding it.
    @discardableResult
    func future() -> Token {
        if stack.isEmpty {
            stack.append(lexer.lex())
        }
        return stack[stack.count - 1]
    }

    /// Remove and return the next unexpanded token.
    @discardableResult
    func popToken() -> Token {
        future()
        return stack.removeLast()
    }

    /// Modify the top token's text on the stack (for \global prefix handling).
    func setTopText(_ text: String) {
        future()
        stack[stack.count - 1].text = text
    }

    /// Push a token onto the stack.
    func pushToken(_ token: Token) {
        stack.append(token)
    }

    /// Push multiple tokens onto the stack.
    func pushTokens(_ tokens: [Token]) {
        stack.append(contentsOf: tokens)
    }

    /// Consume all following space tokens, without expansion.
    func consumeSpaces() {
        while future().text == " " {
            stack.removeLast()
        }
    }

    /// Expand the next token once if possible.
    /// Returns `true` if expanded, `false` if not expandable.
    private func expandOnce(expandableOnly: Bool) throws(ParseError) -> Bool {
        let topToken = popToken()
        let name = topToken.text

        if topToken.noexpand {
            pushToken(topToken)
            return false
        }

        // Single dictionary lookup per token (this is the parser's hottest
        // path; see P-010 in the performance log). A pre-probe catcode
        // fast-reject was tried and REJECTED (P-021): this lexer's default
        // catcode is 0, so the gate almost never fires (performance log, P-021).
        let def = macros.get(name)

        // Check for function-based macro first — always expandable
        if case let .function(handler) = def {
            try countExpansion(1)
            let tokens = try handler(self)
            try chargeTokens(tokens.count)
            stack.append(contentsOf: tokens)
            return true
        }

        guard let exp = getExpansion(def, name: name) else {
            if expandableOnly, name.hasPrefix("\\"), !isDefined(name) {
                throw ParseError("Undefined control sequence: \(name)", token: topToken)
            }
            pushToken(topToken)
            return false
        }

        try countExpansion(1)
        // KaTeX calls consumeArgs unconditionally: a zero-arg delimited macro
        // (`\def\foo xy{bar}`) still validates and consumes `delimiters[0]`.
        if exp.numArgs > 0 || exp.delimiters != nil {
            let args = try consumeArgs(exp.numArgs, delimiters: exp.delimiters)
            if exp.numArgs > 0 {
                try pushSubstitution(exp.tokens, args)
                return true
            }
        }
        try chargeTokens(exp.tokens.count)
        stack.append(contentsOf: exp.tokens)
        return true
    }

    /// Walk in logical order to pair escaped hashes correctly. Reverse
    /// only the new stack suffix, avoiding repeated middle insertions.
    private func pushSubstitution(_ tokens: [Token], _ args: [[Token]]) throws(ParseError) {
        let start = stack.count
        var i = tokens.count
        while i > 0 {
            i -= 1
            if tokens[i].text == "#" && i > 0 {
                let next = tokens[i - 1]
                if next.text == "#" {
                    i -= 1
                } else if let n = Int(next.text), n >= 1, n <= args.count {
                    let arg = args[n - 1]
                    try chargeTokens(arg.count)
                    stack.append(contentsOf: arg.reversed())
                    i -= 1
                    continue
                }
            }
            try chargeTokens(1)
            stack.append(tokens[i])
        }
        stack[start...].reverse()
    }

    func getExpansion(_ def: MacroDefinition?, name: String) -> MacroExpansion? {
        guard let def else { return nil }

        if name.unicodeScalars.count == 1, let ch = name.unicodeScalars.first {
            let catcode = lexer.catcode(ch)
            if catcode != 0 && catcode != 13 {
                return nil
            }
        }

        switch def {
        case .text(let text):
            var numArgs = 0
            let stripped = text.replacingOccurrences(of: "##", with: "")
            while stripped.contains("#\(numArgs + 1)") {
                numArgs += 1
            }
            return MacroExpansion(
                tokens: lexStringToStackTokens(text), numArgs: numArgs)
        case .tokens(let tokens, let numArgs, let delimiters):
            return MacroExpansion(tokens: tokens, numArgs: numArgs, delimiters: delimiters)
        case .function:
            // `expandOnce` matches `.function` before calling `getExpansion`,
            // so this is only reached by direct calls (DirectUnitTests);
            // signals a function macro to the caller.
            return MacroExpansion(tokens: [], numArgs: 0)
        }
    }

    private func countExpansion(_ amount: Int) throws(ParseError) {
        expansionCount += amount
        if expansionCount > maxExpand { throw Self.expansionError }
    }

    /// Recursively expand the next token until a non-expandable token is found.
    func expandNextToken() throws(ParseError) -> Token {
        while true {
            let expanded = try expandOnce(expandableOnly: false)
            if !expanded {
                var token = stack.removeLast()
                if token.treatAsRelax {
                    token.text = "\\relax"
                }
                return token
            }
        }
    }

    /// Consume a single argument from the token stream.
    /// The returned tokens are in *stack order* (reversed).
    ///
    /// A delimited argument (`delims` non-empty) extends until the full
    /// delimiter token sequence appears at brace depth 0, matching KaTeX's
    /// `consumeArg`; the delimiter tokens are not part of the argument.
    func consumeArg(delims: [String]? = nil) throws(ParseError) -> ConsumedArg {
        let delims = delims ?? []
        let isDelimited = !delims.isEmpty
        if !isDelimited {
            consumeSpaces()
        }

        let start = future()
        var tokens: [Token] = []
        var depth = 0
        var match = 0
        var endTok = start

        while true {
            let tok = popToken()
            endTok = tok
            tokens.append(tok)

            if tok.text == "{" {
                depth += 1
            } else if tok.text == "}" {
                depth -= 1
                if depth == -1 {
                    throw ParseError("Extra }", token: tok)
                }
            } else if tok.isEOF {
                throw ParseError("Unexpected end of input in a macro argument", token: tok)
            }

            if isDelimited {
                // A `{` delimiter (from `\def\a#1#{…}`) matches at depth 1
                // because the brace itself just incremented the depth.
                if (depth == 0 || (depth == 1 && delims[match] == "{")),
                    tok.text == delims[match]
                {
                    match += 1
                    if match == delims.count {
                        // Delimiter tokens are not part of the argument.
                        tokens.removeLast(match)
                        break
                    }
                } else {
                    match = 0
                }
            } else if depth == 0 {
                break
            }
        }

        if start.text == "{", tokens.last?.text == "}" {
            tokens.removeLast()
            tokens.removeFirst()
        }

        tokens.reverse()
        return ConsumedArg(tokens: tokens, start: start, end: endTok)
    }

    /// Consume N arguments. Each argument's tokens are in stack order.
    ///
    /// `delimiters`, when present, is the parameter text of a delimited
    /// macro: `delimiters[0]` must literally follow the macro name, and
    /// `delimiters[i]` terminates argument `i` (KaTeX `consumeArgs`).
    func consumeArgs(
        _ numArgs: Int, delimiters: [[String]]? = nil
    ) throws(ParseError) -> [[Token]] {
        if let delimiters {
            guard delimiters.count == numArgs + 1 else {
                throw ParseError(
                    "The length of delimiters doesn't match the number of args!")
            }
            for delim in delimiters[0] {
                let tok = popToken()
                if tok.text != delim {
                    throw ParseError(
                        "Use of the macro doesn't match its definition", token: tok)
                }
            }
        }
        var args: [[Token]] = []
        args.reserveCapacity(numArgs)
        for i in 0..<numArgs {
            args.append(try consumeArg(delims: delimiters?[i + 1]).tokens)
        }
        return args
    }

    /// Scan a function argument (optional or mandatory).
    /// Pushes an EOF token to mark the end, then pushes the argument tokens.
    func scanArgument(isOptional: Bool) throws(ParseError) -> Token? {
        let startLoc: SourceLocation
        let arg: ConsumedArg
        if isOptional {
            consumeSpaces()
            if future().text != "[" {
                return nil
            }
            let start = popToken()
            arg = try consumeArg(delims: ["]"])
            startLoc = start.loc
        } else {
            arg = try consumeArg()
            startLoc = arg.start.loc
        }
        let endLoc = arg.end.loc

        pushToken(Token("EOF", start: endLoc.start, end: endLoc.end))
        pushTokens(arg.tokens)

        var result = Token("", start: 0, end: 0)
        result.loc = .range(startLoc, endLoc)
        return result
    }

    /// Check if a command name is currently defined.
    func isDefined(_ name: String) -> Bool {
        macros.has(name)
            || Functions.registry[name] != nil
            || isKnownSymbol(name)
            || implicitCommands.contains(name)
    }

    /// Check if a command is expandable.
    func isExpandable(_ name: String) -> Bool {
        if macros.get(name) != nil {
            return true
        }
        if let spec = Functions.registry[name] {
            return !spec.primitive
        }
        return false
    }
}

private func isKnownSymbol(_ name: String) -> Bool {
    SymbolInfo(name: name, mode: .math) != nil || SymbolInfo(name: name, mode: .text) != nil
}

private func handleNewcommand(
    _ me: MacroExpander, existsOK: Bool, nonexistsOK: Bool
) throws(ParseError) -> [Token] {
    let nameArg = try me.consumeArg()
    // nameArg.tokens is reversed (stack order); last element = first token in original
    let name = nameArg.tokens.last?.text ?? ""

    let exists = me.isDefined(name)
    if exists && !existsOK {
        throw ParseError(
            "\\newcommand{\(name)} attempting to redefine \(name); use \\renewcommand")
    }
    if !exists && !nonexistsOK {
        throw ParseError(
            "\\renewcommand{\(name)} when command \(name) does not yet exist; use \\newcommand")
    }

    me.consumeSpaces()
    var numArgs = 0
    if me.future().text == "[" {
        me.popToken()
        let nargTok = me.popToken()
        numArgs = Int(nargTok.text) ?? 0
        let close = me.popToken()
        if close.text != "]" {
            throw ParseError("Expected ] in \\newcommand")
        }
    }

    let bodyArg = try me.consumeArg()
    me.setMacro(name, .tokens(bodyArg.tokens, numArgs: numArgs, delimiters: nil))
    return []
}

// ── Built-in macros ─────────────────────────────────────────────────────────

extension MacroExpander {
    /// First-byte filter matching `builtinMacroTable`, shared into each
    /// parse's namespace the same way (performance log P-026).
    static let builtinMacroFirstBytes = FirstByteSet(keys: builtinMacroTable.keys)

    /// The builtin macro table, built once per process.
    ///
    /// Text macros are pre-tokenized: `.text` re-lexes its body on every
    /// expansion, but builtins never change, so we bake tokens + arg count
    /// at first use (P-009 in the performance log).
    static let builtinMacroTable: [String: MacroDefinition] = {
        var m = [String: MacroDefinition](minimumCapacity: 512)
        for (name, expansion) in builtinTextMacros {
            m[name] = .tokens(
                lexStringToStackTokens(expansion),
                numArgs: textMacroArgCount(expansion),
                delimiters: nil)
        }
        addFunctionMacros(&m)
        return m
    }()

    /// Argument count of a text-macro body: highest contiguous `#N`
    /// (`##` escapes ignored) — must match `getExpansion`'s counting.
    private static func textMacroArgCount(_ text: String) -> Int {
        var numArgs = 0
        let stripped = text.replacingOccurrences(of: "##", with: "")
        while stripped.contains("#\(numArgs + 1)") {
            numArgs += 1
        }
        return numArgs
    }

    private static func addFunctionMacros(_ m: inout [String: MacroDefinition]) {
        // \noexpand: mark the next token as non-expandable (only if expandable)
        // \expandafter⟨tok1⟩⟨tok2⟩: expand tok2 once, then put tok1 back in
        // front of the result. (KaTeX macros.ts; not implemented in RaTeX —
        // this is a beyond-parity addition, see the KaTeX support table.)
        m["\\expandafter"] = .function { me throws(ParseError) in
            let t = me.popToken()
            _ = try me.expandOnce(expandableOnly: true)
            return [t]
        }

        m["\\noexpand"] = .function { me throws(ParseError) in
            var tok = me.popToken()
            if me.isExpandable(tok.text) {
                tok.noexpand = true
                tok.treatAsRelax = true
            }
            return [tok]
        }

        // \@firstoftwo{A}{B} → A
        // NOTE: consumeArgs returns tokens in stack order (reversed).
        // We return them as-is since expandOnce does stack.append(contentsOf:).
        m["\\@firstoftwo"] = .function { me throws(ParseError) in
            let args = try me.consumeArgs(2)
            return args[0]
        }

        // \@secondoftwo{A}{B} → B
        m["\\@secondoftwo"] = .function { me throws(ParseError) in
            let args = try me.consumeArgs(2)
            return args[1]
        }

        // \@ifnextchar{C}{T}{F}: peek; if next non-space == C then T else F.
        // KaTeX only matches when the first argument is exactly one token;
        // a multi-token argument always takes the false branch.
        m["\\@ifnextchar"] = .function { me throws(ParseError) in
            let args = try me.consumeArgs(3)
            me.consumeSpaces()
            let next = me.future().text
            let matches = args[0].count == 1 && args[0][0].text == next
            return matches ? args[1] : args[2]
        }

        // \@ifstar{with-star}{without-star}: if next is * → consume * and use first arg
        m["\\@ifstar"] = .function { me throws(ParseError) in
            let args = try me.consumeArgs(2)
            if me.future().text == "*" {
                me.popToken()
                return args[0]
            }
            return args[1]
        }

        // \TextOrMath{text-branch}{math-branch}: choose based on mode
        m["\\TextOrMath"] = .function { me throws(ParseError) in
            let args = try me.consumeArgs(2)
            return me.mode == .text ? args[0] : args[1]
        }

        // KaTeX/amsmath: \dotsc adds a thin space before selected right
        // delimiters/punctuation, but not before a following comma.
        m["\\dotsc"] = .function { me throws(ParseError) in
            let next = me.future().text
            let text = dotscSpaceAfter(next) ? "\\ldots\\," : "\\ldots"
            return lexStringToStackTokens(text)
        }

        // \html@mathml is registered as a function in HtmlMathML.swift

        // \newcommand{\name}[nargs]{body}
        m["\\newcommand"] = .function { me throws(ParseError) in
            try handleNewcommand(me, existsOK: false, nonexistsOK: true)
        }

        // \renewcommand{\name}[nargs]{body}
        m["\\renewcommand"] = .function { me throws(ParseError) in
            try handleNewcommand(me, existsOK: true, nonexistsOK: false)
        }

        // \providecommand{\name}[nargs]{body}
        m["\\providecommand"] = .function { me throws(ParseError) in
            try handleNewcommand(me, existsOK: true, nonexistsOK: true)
        }

        // \char: parse decimal/octal/hex/backtick number → \@char{N}
        m["\\char"] = .function { me throws(ParseError) in
            var tok = me.popToken()
            // KaTeX accumulates the literal in a JS number — a double — so it
            // never wraps: `\char` past the code-point range reaches `\@char`
            // as a huge value and is rejected there. Accumulating in `Int64`
            // with wrapping arithmetic (which matched RaTeX's release-mode
            // `i64`) silently aliased a hostile literal onto a valid glyph:
            // `\char18446744073709551681` drew "A". RaTeX fixed the same gap
            // upstream in 872270fa.
            var number: Double = 0
            let base: Int?

            func atCharTokens(_ number: Double, loc: SourceLocation) -> [Token] {
                // Build \@char{N} tokens in reverse (stack order). "%.0f" prints
                // the integral double digit for digit, so a value past the
                // code-point range reaches `\@char` as a numeral and is rejected
                // by range, as in KaTeX (whose own string form rounds past 17
                // significant digits).
                var result = [Token("}", start: loc.start, end: loc.end)]
                for ch in String(format: "%.0f", number).reversed() {
                    result.append(Token(String(ch), start: loc.start, end: loc.end))
                }
                result.append(Token("{", start: loc.start, end: loc.end))
                result.append(Token("\\@char", start: loc.start, end: loc.end))
                return result
            }

            if tok.text == "'" {
                base = 8
                tok = me.popToken()
            } else if tok.text == "\"" {
                base = 16
                tok = me.popToken()
            } else if tok.text == "`" {
                tok = me.popToken()
                if tok.text.hasPrefix("\\") {
                    number = Double(tok.text.unicodeScalars.dropFirst().first?.value ?? 0)
                } else {
                    number = Double(tok.text.unicodeScalars.first?.value ?? 0)
                }
                return atCharTokens(number, loc: tok.loc)
            } else {
                base = 10
            }

            if let b = base {
                // KaTeX throws `Invalid base-${base} digit ${token.text}` when the
                // first token is not a digit in the base (macros.js). Reading it
                // as zero instead drew U+0000 and left the rest to render as
                // text, so `\char"ZZ` produced a NUL glyph followed by "ZZ".
                guard let firstDigit = Int64(tok.text, radix: b) else {
                    throw ParseError("Invalid base-\(b) digit \(tok.text)")
                }
                number = Double(firstDigit)
                while true {
                    let next = me.future().text
                    if let d = Int64(next, radix: b) {
                        me.popToken()
                        // Every digit is consumed, as KaTeX does, so the error
                        // comes from the value and not from leftover tokens.
                        number = number * Double(b) + Double(d)
                    } else {
                        break
                    }
                }
            }

            return atCharTokens(number, loc: tok.loc)
        }

        // \operatorname: \@ifstar\operatornamewithlimits\operatorname@
        m["\\operatorname"] = .text("\\@ifstar\\operatornamewithlimits\\operatorname@")

        // amsopn \DeclareMathOperator{\op}{name} (+ starred limits variant).
        // Beyond KaTeX (which asks users to hand-write \operatorname) — this
        // is one of the most common commands in real math preambles.
        // Defined as: \op → \operatorname{name} (or \operatorname*{name}).
        m["\\DeclareMathOperator"] = .function { me throws(ParseError) in
            var star = false
            if me.future().text == "*" {
                me.popToken()
                star = true
            }
            let nameArg = try me.consumeArg()
            // Stack order: the defined control sequence is the last element.
            let name = nameArg.tokens.last?.text ?? ""
            guard name.hasPrefix("\\"), name.count > 1 else {
                throw ParseError(
                    "\\DeclareMathOperator: expected a control sequence, got '\(name)'",
                    token: nameArg.start)
            }
            let bodyArg = try me.consumeArg()
            // Body tokens are in stack order; build the expansion in stack
            // order too: "}" + reversed(body) + "{" + "\operatorname[*]".
            var expansion: [Token] = [Token("}", start: 0, end: 0)]
            expansion.append(contentsOf: bodyArg.tokens)
            expansion.append(Token("{", start: 0, end: 0))
            if star {
                expansion.append(Token("*", start: 0, end: 0))
            }
            expansion.append(Token("\\operatorname", start: 0, end: 0))
            // `expansion` was assembled directly in stack order above.
            // amsopn defines operators globally (\gdef-like); match that.
            me.setMacroGlobal(name, .tokens(expansion, numArgs: 0, delimiters: nil))
            return []
        }

        // \message{...} / \errmessage{...}: consume argument and discard (no-op)
        m["\\message"] = .function { me throws(ParseError) in
            _ = try me.consumeArgs(1)
            return []
        }
        m["\\errmessage"] = .function { me throws(ParseError) in
            _ = try me.consumeArgs(1)
            return []
        }

        // KaTeX HTML extensions: no-op (only render content, no HTML attributes).
        // Not standard LaTeX; for compatibility we parse and expand to second argument only.
        // \htmlStyle is registered as a real function so the renderer can honor basic CSS.
        for name in ["\\htmlClass", "\\htmlData", "\\htmlId"] {
            m[name] = .function { me throws(ParseError) in
                let args = try me.consumeArgs(2)
                // consumeArgs returns stack order, which is exactly what the
                // expansion stack expects. (KaTeX-correctness fix: RaTeX
                // reverses here, so \htmlClass{c}{xy} rendered as "yx".)
                return args[1]
            }
        }

        // \bra@ket: like \bra@set but replaces ALL | at depth 0 (for \Braket)
        m["\\bra@ket"] = .function { me throws(ParseError) in
            let args = try me.consumeArgs(4)
            let left = args[0]
            let middle = args[1]
            let middleDouble = args[2]
            let right = args[3]

            let content = try me.consumeArgs(1)[0]

            // Convert stack-order (reversed) to logical order, replace all | at
            // depth 0, then reverse back to stack order.
            let logical: [Token] = content.reversed()
            var newLogical: [Token] = []
            var depth = 0
            var i = 0
            while i < logical.count {
                let t = logical[i]
                if t.text == "{" {
                    depth += 1
                    newLogical.append(t)
                } else if t.text == "}" {
                    depth -= 1
                    newLogical.append(t)
                } else if depth == 0 && t.text == "|" {
                    // Check for || (double pipe) → middleDouble
                    if !middleDouble.isEmpty, i + 1 < logical.count, logical[i + 1].text == "|" {
                        // middleDouble is in stack/reversed order; reverse to logical order
                        try me.chargeTokens(middleDouble.count)
                        newLogical.append(contentsOf: middleDouble.reversed())
                        i += 2
                        continue
                    }
                    // middle is in stack/reversed order; reverse to logical order
                    try me.chargeTokens(middle.count)
                    newLogical.append(contentsOf: middle.reversed())
                } else {
                    newLogical.append(t)
                }
                i += 1
            }

            // Build: right + content + left (reversed for stack)
            var toExpand: [Token] = []
            toExpand.append(contentsOf: right)
            toExpand.append(contentsOf: newLogical.reversed())
            toExpand.append(contentsOf: left)

            me.beginGroup()
            defer { me.endGroup() }
            return try me.expandTokens(toExpand)
        }

        // \bra@set: braket set notation helper.
        // Only replaces the FIRST | with middle tokens (one-shot), matching KaTeX.
        m["\\bra@set"] = .function { me throws(ParseError) in
            let args = try me.consumeArgs(4)
            let left = args[0]
            let middle = args[1]
            let middleDouble = args[2]
            let right = args[3]

            var content = try me.consumeArgs(1)[0]

            // Scan content and replace only the first | at depth 0.
            // Content tokens are in reversed order (stack), scan in logical order.
            var depth = 0
            for i in stride(from: content.count - 1, through: 0, by: -1) {
                let t = content[i]
                if t.text == "{" {
                    depth += 1
                } else if t.text == "}" {
                    depth -= 1
                } else if depth == 0 && t.text == "|" {
                    // Check for || (double pipe) → middleDouble
                    if !middleDouble.isEmpty, i > 0, content[i - 1].text == "|" {
                        content.remove(at: i)
                        content.remove(at: i - 1)
                        let insertAt = i >= 2 ? i - 1 : 0
                        content.insert(contentsOf: middleDouble, at: insertAt)
                        break
                    }
                    content.remove(at: i)
                    content.insert(contentsOf: middle, at: i)
                    break
                }
            }

            // Build: right + content + left (reversed for stack)
            var toExpand: [Token] = []
            toExpand.append(contentsOf: right)
            toExpand.append(contentsOf: content)
            toExpand.append(contentsOf: left)

            me.beginGroup()
            defer { me.endGroup() }
            return try me.expandTokens(toExpand)
        }

        // \ce / \pu: KaTeX mhchem 3.3.0 (Swift port in MhChem.swift)
        m["\\ce"] = .function { me throws(ParseError) in
            let args = try me.consumeArgs(1)
            let s = MhChem.argTokensToString(args[0])
            let tex = try MhChem.parse(s, stateMachine: "ce", budget: me.chemistry)
            return lexStringToStackTokens(tex)
        }
        m["\\pu"] = .function { me throws(ParseError) in
            let args = try me.consumeArgs(1)
            let s = MhChem.argTokensToString(args[0])
            let tex = try MhChem.parse(s, stateMachine: "pu", budget: me.chemistry)
            return lexStringToStackTokens(tex)
        }
    }
}
