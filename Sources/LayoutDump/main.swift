// Differential-testing CLI: reads LaTeX formulas from stdin (one per line) and
// prints layout metrics as JSON, line for line with RaTeX's own dump
// (`cargo run --release -p ratex-layout --bin ratex-layout`), so that
// `scripts/diff_layout.py` can diff the two engines.

import Foundation
import SwaTex

func round5(_ v: Double) -> Double {
    (v * 100000).rounded() / 100000
}

func jsonString(_ s: String) -> String {
    var out = "\""
    for ch in s.unicodeScalars {
        switch ch {
        case "\"": out += "\\\""
        case "\\": out += "\\\\"
        case "\n": out += "\\n"
        case "\r": out += "\\r"
        case "\t": out += "\\t"
        default:
            if ch.value < 0x20 {
                out += String(format: "\\u%04x", ch.value)
            } else {
                out.unicodeScalars.append(ch)
            }
        }
    }
    return out + "\""
}

while let line = readLine(strippingNewline: true) {
    let expr = line.trimmingCharacters(in: .whitespaces)
    if expr.isEmpty { continue }

    do {
        let ast = try parseLaTeX(expr)
        let options = LayoutOptions()
        let lbox = layout(ast, options: options)
        let displayList = toDisplayList(lbox)
        if displayList.truncated { throw ParseError("Layout resource limit exceeded") }

        print(
            "{\"input\":\(jsonString(expr)),"
                + "\"box\":{\"width\":\(round5(lbox.width)),\"height\":\(round5(lbox.height)),\"depth\":\(round5(lbox.depth))},"
                + "\"displayList\":{\"width\":\(round5(displayList.width)),\"height\":\(round5(displayList.height)),\"depth\":\(round5(displayList.depth)),\"itemCount\":\(displayList.items.count)}}"
        )
    } catch {
        print(
            "{\"error\":true,\"message\":\(jsonString("\(error)")),\"input\":\(jsonString(expr))}")
    }
}
