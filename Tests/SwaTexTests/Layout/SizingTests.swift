import Testing

@testable import SwaTex

/// Explicit size commands (`\tiny` … `\Huge`) set an absolute size, as KaTeX's
/// `Options.havingSize` does: a size command inside another replaces the outer
/// size rather than multiplying it. Port of RaTeX `25f67506` (layout_sizing's
/// `explicit_size_multiplier`), which landed after the golden fixtures' cut.
@Suite("Sizing")
struct SizingTests {
    private func box(_ latex: String) throws -> LayoutBox {
        layout(try Parser(latex).parse(), options: LayoutOptions())
    }

    private func expectSameSize(_ nested: String, _ plain: String) throws {
        let a = try box(nested)
        let b = try box(plain)
        #expect(abs(a.width - b.width) < 1e-9, "width: \(nested) vs \(plain)")
        #expect(abs(a.height - b.height) < 1e-9, "height: \(nested) vs \(plain)")
        #expect(abs(a.depth - b.depth) < 1e-9, "depth: \(nested) vs \(plain)")
    }

    @Test func repeatedSizeCommandDoesNotCompound() throws {
        try expectSameSize(#"{\Huge\Huge x}"#, #"{\Huge x}"#)
        try expectSameSize(#"{\tiny\tiny x}"#, #"{\tiny x}"#)
    }

    @Test func innerSizeCommandReplacesTheOuterOne() throws {
        try expectSameSize(#"{\small{\Large x}}"#, #"{\Large x}"#)
        try expectSameSize(#"{\Huge{\tiny x}}"#, #"{\tiny x}"#)
        try expectSameSize(#"{\tiny{\normalsize x}}"#, #"x"#)
    }

    @Test func nestedSizingInsideDelimitersStaysAtTheInnerSize() throws {
        try expectSameSize(#"\left|{\Huge\Huge\Huge x}\right|"#, #"\left|{\Huge x}\right|"#)
    }

    @Test func singleSizeCommandStillScales() throws {
        let huge = try box(#"{\Huge x}"#)
        let plain = try box(#"x"#)
        #expect(abs(huge.height / plain.height - 2.488) < 1e-6)
    }
}
