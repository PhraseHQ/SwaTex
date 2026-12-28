import CoreGraphics
import Foundation
import ImageIO
import SwaTex
import UniformTypeIdentifiers

/// Render LaTeX / display lists to `CGImage` and PNG data.
///
/// Rasterization returns nil for invalid scales, dimensions over 32,768
/// pixels per side, or more than 16,777,216 pixels in total.
public enum ImageRenderer {
    private static func bitmap(
        for list: DisplayList, options: RenderOptions, displayScale: CGFloat
    ) -> CGContext? {
        let metrics = DisplayListRenderer.metrics(for: list, options: options)
        guard options.fontSize.isFinite, options.fontSize > 0, options.padding.isFinite,
            let size = metrics.pixelSize(at: displayScale),
            let ctx = CGContext(
                data: nil, width: size.width, height: size.height,
                bitsPerComponent: 8, bytesPerRow: 0,
                space: CGColorSpace(name: CGColorSpace.sRGB)!,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { return nil }
        ctx.scaleBy(x: displayScale, y: displayScale)
        ctx.setAllowsAntialiasing(true)
        ctx.setShouldAntialias(true)
        return ctx
    }

    /// Render a display list and encode PNG in one pass.
    ///
    /// Uses `FastPNGEncoder` (Accelerate + zlib) straight from
    /// the bitmap context's backing store — no intermediate `CGImage`, no
    /// ImageIO. ~4× faster than the general-purpose encoder (B-006 in
    /// the performance log); output verified pixel-identical via round-trip
    /// decode in FastPNGTests.
    public static func png(
        for list: DisplayList,
        options: RenderOptions = RenderOptions(),
        displayScale: CGFloat = 2
    ) -> Data? {
        guard let ctx = bitmap(for: list, options: options, displayScale: displayScale)
        else { return nil }
        DisplayListRenderer.draw(list, in: ctx, options: options)

        return FastPNGEncoder.png(from: ctx)
            ?? ctx.makeImage().flatMap(pngData)  // defensive fallback
    }

    /// Render many formulas to PNG concurrently across all cores.
    /// Results preserve input order; failed formulas yield `nil`.
    public static func pngs(
        for formulas: [String],
        style: MathStyle = .display,
        color: SwaTex.Color = .black,
        options: RenderOptions = RenderOptions(),
        displayScale: CGFloat = 2,
        cache: FormulaCache? = nil
    ) async -> [Data?] {
        await withTaskGroup(of: (Int, Data?).self) { group in
            for (i, latex) in formulas.enumerated() {
                group.addTask {
                    guard
                        let list = try? SwaTexEngine.displayList(
                            for: latex, style: style, color: color, cache: cache)
                    else {
                        return (i, nil)
                    }
                    return (i, png(for: list, options: options, displayScale: displayScale))
                }
            }
            var results = [Data?](repeating: nil, count: formulas.count)
            for await (i, data) in group {
                results[i] = data
            }
            return results
        }
    }
    /// Render a display list into a `CGImage`.
    ///
    /// - Parameters:
    ///   - list: The drawing commands in em units.
    ///   - options: Font size, padding and background color.
    ///   - displayScale: Pixel density multiplier for the output image.
    public static func image(
        for list: DisplayList,
        options: RenderOptions = RenderOptions(),
        displayScale: CGFloat = 2
    ) -> CGImage? {
        guard let ctx = bitmap(for: list, options: options, displayScale: displayScale)
        else { return nil }
        ctx.interpolationQuality = .high

        DisplayListRenderer.draw(list, in: ctx, options: options)
        return ctx.makeImage()
    }

    /// Render a LaTeX string into a `CGImage`.
    public static func image(
        latex: String,
        style: MathStyle = .display,
        color: SwaTex.Color = .black,
        options: RenderOptions = RenderOptions(),
        displayScale: CGFloat = 2
    ) throws(ParseError) -> CGImage? {
        let list = try SwaTexEngine.displayList(for: latex, style: style, color: color)
        return image(for: list, options: options, displayScale: displayScale)
    }

    /// Encode a `CGImage` as PNG data.
    public static func pngData(_ image: CGImage) -> Data? {
        let data = NSMutableData()
        guard
            let dest = CGImageDestinationCreateWithData(
                data, UTType.png.identifier as CFString, 1, nil)
        else {
            // INTENTIONALLY UNCOVERED: ImageIO only refuses a destination for
            // an unknown UTI or invalid count — both constant here; the
            // failure is not injectable.
            return nil
        }
        CGImageDestinationAddImage(dest, image, nil)
        guard CGImageDestinationFinalize(dest) else {
            // INTENTIONALLY UNCOVERED: finalize fails only on I/O or encoder
            // faults ImageIO does not let a test inject.
            return nil
        }
        return data as Data
    }

    /// Render a LaTeX string straight to PNG data (fast-encoder path).
    public static func png(
        latex: String,
        style: MathStyle = .display,
        options: RenderOptions = RenderOptions(),
        displayScale: CGFloat = 2
    ) throws(ParseError) -> Data? {
        let list = try SwaTexEngine.displayList(for: latex, style: style)
        return png(for: list, options: options, displayScale: displayScale)
    }
}
