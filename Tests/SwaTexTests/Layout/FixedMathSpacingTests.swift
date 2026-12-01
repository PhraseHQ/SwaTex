import SwaTex
import Testing

@Suite("Fixed math spacing")
struct FixedMathSpacingTests {
    private func display(_ latex: String, _ options: LayoutOptions) throws -> DisplayList {
        toDisplayList(layout(try parseLaTeX(latex), options: options))
    }

    @Test(arguments: [MathStyle.display, .text])
    func eachGapCanBeSetIndependently(style: MathStyle) throws {
        let standard = LayoutOptions(style: style)
        let medium = standard.withFixedMathSpacing(mediumMu: 1.5)
        let thick = standard.withFixedMathSpacing(thickMu: 0)
        let both = medium.withFixedMathSpacing(thickMu: 0)
        let mu = standard.metrics.quad / 18
        func width(_ latex: String, _ options: LayoutOptions) throws -> Double {
            try display(latex, options).width
        }
        #expect(abs(try width("a+b", standard) - width("a+b", medium) - 5 * mu) < 1e-10)
        #expect(abs(try width("a=b", standard) - width("a=b", thick) - 10 * mu) < 1e-10)
        #expect(try width("a+b", standard) == width("a+b", thick))
        #expect(try width("a=b", standard) == width("a=b", medium))
        #expect(abs(try width("a+b=c", standard) - width("a+b=c", both) - 15 * mu) < 1e-10)
    }

    @Test(arguments: ["-x", #"x\:y\;z"#, #"x^{a+b=c}"#, #"a\sin x"#])
    func unmodifiedCasesKeepTheirFullSVG(latex: String) throws {
        let standard = LayoutOptions(style: .text)
        let custom = standard.withFixedMathSpacing(mediumMu: 0, thickMu: 12)
        let renderer = SVGRenderer()
        #expect(
            try renderer.render(display(latex, standard)) == renderer.render(display(latex, custom))
        )
    }

    @Test func nestedDisplayKeepsTheWidthsWithoutAffectingOtherCalls() throws {
        let standard = LayoutOptions()
        let custom = standard.withFixedMathSpacing(mediumMu: 2, thickMu: 2)
        let latex = #"\frac{a+b=c}{d}"#
        let renderer = SVGRenderer()
        let legacy = try renderer.render(SwaTexEngine.displayList(for: latex))
        #expect(try renderer.render(display(latex, custom)) != legacy)
        #expect(try renderer.render(display(latex, standard)) == legacy)
        #expect(
            try renderer.render(
                display(
                    latex, standard.withFixedMathSpacing(mediumMu: 4, thickMu: 5))) == legacy)
    }

    @Test(arguments: [Double.nan, .infinity, -.infinity, -1, 18.01])
    func invalidValuesKeepPreviousSettings(invalid: Double) throws {
        let custom = LayoutOptions().withFixedMathSpacing(mediumMu: 2, thickMu: 7)
        let result = custom.withFixedMathSpacing(mediumMu: invalid, thickMu: invalid)
        let renderer = SVGRenderer()
        #expect(
            try renderer.render(display("a+b=c", result))
                == renderer.render(display("a+b=c", custom)))
    }
}
