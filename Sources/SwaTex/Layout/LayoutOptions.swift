/// Layout options passed through the layout tree.
public struct LayoutOptions: Sendable {
    public var style: MathStyle
    public var color: Color
    /// When inside `\left...\right`, the stretch height for `\middle`
    /// delimiters (second pass only).
    public var leftrightDelimHeight: Double?
    /// Extra horizontal kern between glyphs (em), e.g. for `\url` / `\href`
    /// to match browser tracking.
    public var interGlyphKernEm: Double
    /// The size set by an explicit `\tiny` … `\Huge` around this point
    /// (1 when none), kept as absolute state so a nested size command
    /// replaces it rather than compounding with it, as KaTeX's
    /// `Options.havingSize` does (port of RaTeX `explicit_size_multiplier`).
    var explicitSizeMultiplier: Double = 1.0

    var mediumMathSpaceMu: Double = 4
    var thickMathSpaceMu: Double = 5

    /// Returns a copy with different natural widths for automatic medium and
    /// thick inter-atom spacing. Widths are in math units (18 mu per current
    /// math quad); the defaults are 4 and 5 mu respectively.
    ///
    /// Pass a width in 0...18 mu (including fractional values). Zero suppresses
    /// that gap; nil or an out-of-range or non-finite value keeps the current
    /// width. This does not change explicit spacing commands, tight-style
    /// spacing, or parse TeX register assignments. It does not implement stretch
    /// or shrink components of TeX glue.
    public func withFixedMathSpacing(
        mediumMu: Double? = nil, thickMu: Double? = nil
    ) -> LayoutOptions {
        var copy = self
        if let mediumMu, (0...18).contains(mediumMu) {
            copy.mediumMathSpaceMu = mediumMu
        }
        if let thickMu, (0...18).contains(thickMu) {
            copy.thickMathSpaceMu = thickMu
        }
        return copy
    }

    /// Layout recursion depth, incremented per `layoutNode` level. Guards
    /// against stack overflow on pathologically nested input (mirrors the
    /// parser's recursion-count guard; see `StackGuard.swift`).
    var layoutDepth: Int = 0
    /// Stack floor for the layout walk's headroom probe, computed once at
    /// the `layout()` entry point on the laying-out thread. 0 disables the
    /// probe (direct internal calls, non-Darwin platforms).
    var stackFloor: UInt = 0
    /// Nesting depth of `\left…\middle…\right` stretch passes. Bounds the
    /// second (stretch) layout pass so adversarially nested `\middle`
    /// groups degrade instead of doing exponential work.
    var middlePassDepth: Int = 0

    public init(
        style: MathStyle = .display,
        color: Color = .black,
        leftrightDelimHeight: Double? = nil,
        interGlyphKernEm: Double = 0
    ) {
        self.style = style
        self.color = color
        self.leftrightDelimHeight = leftrightDelimHeight
        self.interGlyphKernEm = interGlyphKernEm
    }

    public var metrics: MathConstants {
        MathConstants.forSize(style.sizeIndex)
    }

    public var sizeMultiplier: Double {
        style.sizeMultiplier
    }

    public func with(style: MathStyle) -> LayoutOptions {
        var copy = self
        copy.style = style
        return copy
    }

    public func with(color: Color) -> LayoutOptions {
        var copy = self
        copy.color = color
        return copy
    }

    func with(explicitSizeMultiplier: Double) -> LayoutOptions {
        var copy = self
        copy.explicitSizeMultiplier = explicitSizeMultiplier
        return copy
    }

    public func with(interGlyphKernEm: Double) -> LayoutOptions {
        var copy = self
        copy.interGlyphKernEm = interGlyphKernEm
        return copy
    }
}
