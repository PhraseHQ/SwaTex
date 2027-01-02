import SwaTex
import Testing

@Suite("RadicalIndex")
struct RadicalIndexTests {
    private func lastGlyph(_ char: Unicode.Scalar, in list: DisplayList) throws -> (
        x: Double, y: Double, scale: Double
    ) {
        let matches = list.items.lazy.compactMap { item -> (Double, Double, Double)? in
            guard case let .glyphPath(x, y, scale, _, code, _) = item, code == char.value
            else { return nil }
            return (x, y, scale)
        }
        return try #require(matches.last)
    }

    // KaTeX 0.19.4 in Chrome, in em relative to the start of the radical.
    // The index always starts at +5mu. The surd can start left of the origin.
    @Test(arguments: [("n+1", 0.66132), ("3", -0.02777), ("n", 0.02228), ("", -0.27777)])
    func indexAndSurdOrigins(_ index: String, _ advance: Double) throws {
        let plain = try SwaTexEngine.displayList(for: #"a\sqrt{x}b"#)
        let list = try SwaTexEngine.displayList(for: #"a\sqrt[\#(index)]{x}b"#)
        let origin = try SwaTexEngine.displayList(for: "a").width
        let plainSurd = try lastGlyph("√", in: plain)
        #expect(abs(plainSurd.x - origin) < 1e-9)
        if let first = index.unicodeScalars.first {
            let start = try lastGlyph(first, in: list)
            #expect(abs(start.x - origin - 5.0 / 18.0) < 1e-9)
            #expect(start.scale == 0.5)
        }
        // Surd, radicand, following atom and total advance must move together.
        for char: Unicode.Scalar in ["√", "x", "b"] {
            let delta = try lastGlyph(char, in: list).x - lastGlyph(char, in: plain).x
            #expect(abs(delta - advance) < 0.001)
        }
        #expect(abs(list.width - plain.width - advance) < 0.001)
    }

    @Test(arguments: [
        (#"a\sqrt[3]{"#, "}", 1.0), ("y^{a", "}", 0.7),
        ("y_{a", "}", 0.7), ("y^{z^{a", "}}", 0.5),
    ])
    func marginsUseTheEnclosingStyle(_ prefix: String, _ suffix: String, _ scale: Double) throws {
        let plain = try SwaTexEngine.displayList(for: prefix + #"\sqrt{x}"# + suffix)
        let list = try SwaTexEngine.displayList(for: prefix + #"\sqrt[n+1]{x}"# + suffix)
        let origin = try lastGlyph("√", in: plain).x
        let index = try lastGlyph("n", in: list)
        let surd = try lastGlyph("√", in: list)
        #expect(index.scale == 0.5)
        #expect(abs(index.x - origin - scale * 5.0 / 18.0) < 1e-9)
        // n+1 stays 0.93909 em wide in scriptscript, independent of the parent.
        #expect(abs(surd.x - index.x - (0.93909 - scale * 10.0 / 18.0)) < 0.001)
    }

    @Test func leadingDigitPreservesOverhangWithoutClipping() throws {
        let box = layout(try parseLaTeX(#"\sqrt[3]{x}"#), options: LayoutOptions())
        let list = toDisplayList(box)
        let surd = try lastGlyph("√", in: list)
        let digit = try lastGlyph("3", in: list)
        #expect(abs(surd.x) < 1e-9)
        #expect(abs(digit.x - surd.x - (10.0 / 18.0 - 0.25)) < 1e-9)
        #expect(abs(list.width - box.width - (5.0 / 18.0 - 0.25)) < 1e-9)
    }

    @Test func leadingRootStillAccountsForOtherOverhangs() throws {
        let left = try SwaTexEngine.displayList(for: #"\sqrt[3]{\mathllap{abc}}"#)
        let abc = try SwaTexEngine.displayList(for: "abc")
        let first = try lastGlyph("a", in: left)
        #expect(abs(first.x) < 1e-9)
        #expect(abs(left.width - abc.width) < 1e-9)

        let right = try SwaTexEngine.displayList(for: #"\sqrt[3]{x}\mathrlap{abc}"#)
        let plain = try SwaTexEngine.displayList(for: #"\sqrt{x}abc"#)
        let delta = try lastGlyph("a", in: right).x - lastGlyph("a", in: plain).x
        #expect(abs(delta) < 1e-9)
        #expect(abs(right.width - plain.width) < 1e-9)
    }

    @Test func indexIgnoresParentCrampedness() throws {
        func rise(_ style: MathStyle) throws -> Double {
            let list = try SwaTexEngine.displayList(for: #"\sqrt[x^2]{y}"#, style: style)
            return try lastGlyph("x", in: list).y - lastGlyph("2", in: list).y
        }
        let normal = try rise(.display)
        let cramped = try rise(.displayCramped)
        #expect(abs(normal - cramped) < 1e-9)
    }
}
