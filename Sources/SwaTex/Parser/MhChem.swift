import Foundation

/// Shared by every chemistry macro in one formula. The state machines
/// can re-read a suffix at each nesting level, and texify can repeat a
/// child in multiple branches. Charge intermediate work in both phases.
final class MhChemBudget {
    private let floor = stackFloorAddress(headroom: minimumParseStackHeadroom)
    private var depth = 0
    private var inputBytes = 65_536
    private var outputBytes = 65_536

    func enter(input: Int = 0) throws(MhChemError) {
        guard depth < 64 else { throw .msg("Recursion limit exceeded") }
        guard stackHasHeadroom(above: floor) else { throw .insufficientStack }
        guard input <= inputBytes else { throw .msg("Input work limit exceeded") }
        inputBytes -= input
        depth += 1
    }

    func leave() { depth -= 1 }

    func chargeOutput(_ bytes: Int) throws(MhChemError) {
        guard bytes <= outputBytes else { throw .msg("Output size limit exceeded") }
        outputBytes -= bytes
    }
}

/// KaTeX mhchem 3.3.0 (chemistry notation): `\ce` and `\pu`.
///
/// Port of RaTeX's `mhchem/mod.rs`; the implementation lives under
/// `Parser/MhChem/` (engine, patterns, actions, texify, data).
enum MhChem {
    /// Reconstruct the raw source string from macro-argument tokens
    /// (which are in stack order, i.e. reversed). Mirrors KaTeX `chemParse`:
    /// a single space is inserted wherever consecutive tokens are not
    /// adjacent in the source (token locations are UTF-8 byte offsets).
    static func argTokensToString(_ tokens: [Token]) -> String {
        guard let last = tokens.last else {
            return ""
        }
        var expectedLoc = last.loc.start
        var out = ""
        for tok in tokens.reversed() {
            if tok.loc.start > expectedLoc {
                out += " "
                expectedLoc = tok.loc.start
            }
            out += tok.text
            expectedLoc += tok.text.utf8.count
        }
        return out
    }

    /// Translate an mhchem input string into TeX, using the given state
    /// machine ("ce" or "pu"). Wraps internal mhchem errors into `ParseError`
    /// the same way RaTeX's macro expander does (`\ce: mhchem: ...`).
    static func parse(_ input: String, stateMachine: String, budget: MhChemBudget = MhChemBudget())
        throws(ParseError) -> String
    {
        do {
            return try chemParseStr(input, mode: stateMachine, budget: budget)
        } catch {
            if case .insufficientStack = error { throw ParseError.insufficientStack }
            throw ParseError("\\\(stateMachine): \(error.description)")
        }
    }

    /// Parse a `\ce` / `\pu` argument to a TeX fragment.
    static func chemParseStr(_ input: String, mode: String, budget: MhChemBudget = MhChemBudget())
        throws(MhChemError) -> String
    {
        let data = MhChemData.shared
        guard mode == "ce" || mode == "pu" else {
            throw MhChemError.msg("unknown mhchem mode (expected ce|pu): \(mode)")
        }
        let trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)
        let ast = try MhChemEngine.goMachine(data, input: trimmed, machine: mode, budget: budget)
        return try MhChemTexify.go(ast, isInner: false, budget: budget)
    }
}
