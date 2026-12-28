import Testing

@testable import SwaTex

@Suite("Formula resource limits", .serialized)
struct ResourceLimitTests {
    @Test func delimiterConversionChecksTheComputedLength() {
        #expect(svgThousandths(1.2346) == 1235)
        for size in [Double.infinity, .nan, .greatestFiniteMagnitude, Double(Int.max) / 1000] {
            #expect(svgThousandths(size) == nil)
        }
    }

    @Test(arguments: [
        #"\left|\rule{1em}{9999999999999999em}\right|"#,
        #"\begin{pmatrix}a\\[9999999999999999em]b\end{pmatrix}"#,
        #"\rule{1em}{"# + String(repeating: "9", count: 400) + "em}",
    ])
    func rejectsExcessiveDimensions(_ latex: String) {
        #expect(throws: ParseError.self) { try SwaTexEngine.displayList(for: latex) }
    }

    @Test func dashedRulesUseRelativeOffsetsAndBoundedCounts() throws {
        let ordinary = try SwaTexEngine.displayList(
            for: #"\begin{array}{c:c}a&b\\c&d\\e&f\end{array}"#)
        var expectedY = 0.0
        var count = 0
        for case let .rect(_, y, thickness, _, _) in ordinary.items {
            #expect(y == expectedY)
            expectedY += 8 * thickness
            count += 1
        }
        #expect(count == 12)

        let tiny = try SwaTexEngine.displayList(
            for:
                #"\rule{1em}{9em}\htmlStyle{font-size:1e-17em}{\begin{array}{:}\rule{1em}{1em}\end{array}}"#
        )
        let rects = tiny.items.filter { if case .rect = $0 { true } else { false } }
        #expect(rects.count == 5)
        #expect(!tiny.truncated)
        let tall = try SwaTexEngine.displayList(
            for: #"\begin{array}{:}\rule{1em}{4000em}\end{array}"#)
        #expect(tall.items.count == 2)
        #expect(!tall.truncated)
    }

    @Test func unscaledPathsKeepPositiveZeroCoordinates() throws {
        for input in [#"\cancel{5}"#, #"\bcancel{5}"#, #"\xcancel{5}"#, #"\textcircled{}"#] {
            let list = try SwaTexEngine.displayList(for: input)
            var checked = false
            for case let .path(_, _, commands, _, _) in list.items {
                for case let .moveTo(x, y) in commands {
                    if x == 0 { #expect(x.sign == .plus) }
                    if y == 0 { #expect(y.sign == .plus) }
                    checked = checked || x == 0 || y == 0
                }
            }
            #expect(checked)
        }
    }

    @Test func outputLimitIsSharedAcrossColumnsAndEntryPoints() throws {
        let latex = #"\begin{array}{::::::::}\rule{1em}{3000em}\end{array}"#
        let box = layout(try parseLaTeX(latex), options: LayoutOptions())
        let partial = toDisplayList(box)
        #expect(partial.truncated)
        #expect(partial.items.isEmpty)
        let cache = FormulaCache()
        for c in [nil, cache, cache] {
            let error = #expect(throws: ParseError.self) {
                try SwaTexEngine.displayList(for: latex, cache: c)
            }
            #expect(error?.message == "Too many display items")
        }
        #expect(cache.computeCount == 1)
    }

    @Test func duplicatedInkIsRejectedByTheEngine() {
        let latex =
            String(repeating: #"\pmb{"#, count: 17) + "x" + String(repeating: "}", count: 17)
        let rejected = runOnThread(stackSize: 8 << 20) {
            do throws(ParseError) {
                _ = try SwaTexEngine.displayList(for: latex)
                return false
            } catch {
                return error.message.hasPrefix("Too many")
            }
        }
        #expect(rejected)
    }

    @Test func repeatedSubtreesAreBoundedEvenWithoutInk() {
        for leaf in [
            LayoutBox.empty,
            LayoutBox.rule(
                width: 1, height: 1, depth: 0, thickness: 1, raise: 0, color: .black),
        ] {
            var box = leaf
            for _ in 0..<18 { box = makeHBox([box, box]) }
            let result = toDisplayList(box)
            #expect(result.truncated)
            #expect(result.items.isEmpty)
        }
    }

    @Test func pathBudgetCountsCommandsAcrossItems() {
        let path = LayoutBox(
            width: 1, height: 1, depth: 0,
            content: .svgPath(commands: Array(repeating: .close, count: 1024), fill: true))
        let list = toDisplayList(makeHBox(Array(repeating: path, count: 257)))
        #expect(list.truncated && list.items.isEmpty)
    }

    @Test func raggedRowsKeepOnlyTheirOwnCells() throws {
        let node = try #require(try parseLaTeX("x").first)
        let rows = [Array(repeating: node, count: 100)] + Array(repeating: [node], count: 99)
        for result in [
            layoutArray(rows, nil, 1, false, [], [], nil, false, nil, false, LayoutOptions()),
            layoutCD(rows, LayoutOptions()),
        ] {
            guard case let .array(a) = result.content else {
                Issue.record("Missing array")
                return
            }
            #expect(a.compactRows.map(\.count) == rows.map(\.count))
            #expect(a.colWidths.count == 100)
            #expect(toDisplayList(result).items.count == 199)
            let grid = a.cells
            #expect(grid.allSatisfy { $0.count == 100 })
            #expect(grid[99][99].width == 0)
            var edited = a
            edited.cells[99][99] = .kern(2)
            #expect(edited.compactRows[99][99].width == 2)
            edited.cells = [[.empty], []]
            #expect(edited.cells.map(\.count) == [1, 0])
        }
    }

    @Test func iterativeTreesAndChemistryRespectWorkerStack() async {
        let inputs = [
            "x",
            "a" + String(repeating: "\u{0301}", count: 1600),
            #"\begin{prooftree}\AXC x"# + String(repeating: #"\UIC x"#, count: 512)
                + #"\end{prooftree}"#,
            #"\pu{m"# + String(repeating: "/s", count: 70) + "}",
            #"\ce{"# + String(repeating: #"\frac{"#, count: 70) + "1"
                + String(repeating: "}{1}", count: 70) + "}",
            #"\ce{H2O}"#,
        ]
        let results = await SwaTexEngine.displayLists(for: inputs)
        #expect(results.map { (try? $0.get()) != nil } == [true, false, false, false, false, true])
    }

    @Test func aWorkerStackErrorDoesNotPoisonTheCache() throws {
        let cache = FormulaCache()
        let latex = "a" + String(repeating: "\u{0301}", count: 1024)
        let small = runOnThread(stackSize: 256 << 10) {
            try? SwaTexEngine.displayList(for: latex, cache: cache)
        }
        #expect(small == nil)
        #expect(cache.count == 0)
        let big = runOnThread(stackSize: 64 << 20) {
            try? SwaTexEngine.displayList(for: latex, cache: cache)
        }
        #expect(big?.items.count == 1025)
        #expect(cache.count == 1)
    }

    @Test func proofLayoutChecksTheReceivingThread() throws {
        let latex =
            #"\begin{prooftree}\AXC x"# + String(repeating: #"\UIC x"#, count: 200)
            + #"\end{prooftree}"#
        let ast = try parseLaTeX(latex)
        let list = runOnThread(stackSize: 128 << 10) {
            toDisplayList(layout(ast, options: LayoutOptions()))
        }
        #expect(list.truncated)
    }

    @Test func expandedDefinitionsPayForOutputEvenWhenUnused() throws {
        for command in [#"\edef"#, #"\xdef"#] {
            let prefix = command + #"\foo{"# + String(repeating: "x", count: 1000)
            _ = try parseLaTeX(prefix + "}")
            #expect(throws: ParseError.self) { try parseLaTeX(prefix + "x}") }
            let definition = command + #"\foo{"# + String(repeating: "x", count: 501) + "}"
            _ = try parseLaTeX(definition)
            let error = #expect(throws: ParseError.self) { try parseLaTeX(definition + definition) }
            #expect(error?.message.hasPrefix("Too many expansions") == true)
        }
    }

    @Test func substitutionMatchesLiteralTokenStreams() throws {
        for (body, expected) in [
            ("#2#1#2", "cdabcd"), ("##1#1###2", "#1ab#cd"),
            ("a#3b#2c", "abcdc"), ("#3#3", ""), ("#1{#2}#1", "ab{cd}ab"),
        ] {
            let expander = MacroExpander("", mode: .math)
            expander.setMacro(
                #"\swap"#, .tokens(lexStringToStackTokens(body), numArgs: 3, delimiters: nil))
            let input = lexStringToStackTokens(#"x\swap{ab}{cd}{}y"#)
            let actual = try expander.expandTokens(input)
            #expect(actual.map(\.text) == lexStringToStackTokens("x" + expected + "y").map(\.text))
        }
    }

    @Test func substitutionPreservesTokenOrderAndBoundsCopies() throws {
        let latex = #"\def\pair#1#2{#2#1#2}\pair{ab}{cd}z"#
        #expect(try parseLaTeX(latex).compactMap(\.symbolText).joined() == "cdabcdz")
        let repeated = String(repeating: "x", count: 257)
        let bars = String(repeating: "|", count: 256)
        let braket = #"\bra@ket{}{"# + repeated + "}{}{}{" + bars + "}"
        let error = #expect(throws: ParseError.self) { try parseLaTeX(braket) }
        #expect(error?.message.hasPrefix("Too many expansions") == true)
    }

    @Test func chemistryLimitsIntermediateTeX() {
        let units = "a" + String(repeating: "//a", count: 7)
        let error = #expect(throws: ParseError.self) {
            try MhChem.parse(units, stateMachine: "pu")
        }
        #expect(error?.message.contains("Output size limit") == true)
    }

    @Test func repeatedChemistryLeftScriptsAreBounded() {
        var child = MhChemValue.string("x")
        for _ in 0..<10 {
            child = .object(["type_": .string("chemfive"), "b": .array([child])])
        }
        #expect(throws: MhChemError.self) { try MhChemTexify.go([child], isInner: false) }
    }

    @Test func nestedArgumentWorkSharesTheTokenBudget() throws {
        for input in [#"\begin{CD}A @>f>> B\end{CD}"#, #"\Set{x|x>0}"#] {
            _ = try parseLaTeX(input)
            let parser = Parser(input)
            try parser.gullet.chargeTokens(65_535)
            let error = #expect(throws: ParseError.self) { try parser.parse() }
            #expect(error?.message.hasPrefix("Too many expansions") == true)
        }
    }

    @Test func chemistryUsesOneBudgetPerFormula() throws {
        let budget = MhChemBudget()
        try budget.chargeOutput(65_535)
        #expect(throws: ParseError.self) {
            try MhChem.parse("H2O", stateMachine: "ce", budget: budget)
        }
        #expect(try !MhChem.parse("H2O", stateMachine: "ce").isEmpty)
    }
}
