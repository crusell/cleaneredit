import CoreGraphics
import CoreText
import Metal

/// Glyph atlases (PLAN 3.4): an R8 coverage texture for ordinary glyphs and an RGBA texture for color glyphs
/// (emoji). Each glyph is rasterized once per font, glyph and quarter-pixel horizontal phase.
/// When an atlas fills up it is cleared and `generation` bumps; the frame builder then rebuilds the frame.
@MainActor
final class GlyphAtlas {
    struct Key: Hashable {
        let font: UInt16
        let glyph: CGGlyph
        let phase: UInt8
        /// Backing scale the glyph is rasterized for (windows on different displays share the atlas).
        let scale: Float
    }

    struct Entry {
        /// Normalized texture coordinates.
        let uv: SIMD4<Float>
        /// Pixel offsets from the pen position on the baseline: left edge, and height above the baseline of the top edge.
        let left: Float
        let top: Float
        let width: Float
        let height: Float
        let isColor: Bool
        var isEmpty: Bool { width == 0 }
    }

    static let grayDimension = 2048       // 4 MB
    static let colorDimension = 1024      // 4 MB, created on the first color glyph
    static let phases = 4

    let device: MTLDevice
    /// Replaced (not overwritten) when the atlas is cleared, so frames still in flight keep sampling the old one.
    private(set) var gray: MTLTexture
    private(set) var color: MTLTexture?
    private(set) var generation = 0
    private var entries: [Key: Entry] = [:]
    private var grayPacker = ShelfPacker(width: grayDimension, height: grayDimension)
    private var colorPacker = ShelfPacker(width: colorDimension, height: colorDimension)

    init(device: MTLDevice) {
        self.device = device
        gray = Self.makeTexture(device, .r8Unorm, Self.grayDimension)!
    }

    private static func makeTexture(_ device: MTLDevice, _ format: MTLPixelFormat, _ dim: Int) -> MTLTexture? {
        let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: format, width: dim, height: dim, mipmapped: false)
        d.usage = .shaderRead
        d.storageMode = .shared
        return device.makeTexture(descriptor: d)
    }

    /// Memory pressure (PLAN 3.12): drop every cached glyph; the color texture is released too.
    func purge() {
        entries.removeAll(keepingCapacity: false)
        grayPacker = ShelfPacker(width: Self.grayDimension, height: Self.grayDimension)
        colorPacker = ShelfPacker(width: Self.colorDimension, height: Self.colorDimension)
        gray = Self.makeTexture(device, .r8Unorm, Self.grayDimension)!
        color = nil
        generation += 1
    }

    func entry(_ key: Key, font: CTFont, isColorFont: Bool, scale: CGFloat) -> Entry {
        if let e = entries[key] { return e }
        let e = rasterize(key, font: font, isColor: isColorFont, scale: scale)
        entries[key] = e
        return e
    }

    private func rasterize(_ key: Key, font: CTFont, isColor: Bool, scale: CGFloat) -> Entry {
        var glyph = key.glyph
        var bounds = CGRect.zero
        CTFontGetBoundingRectsForGlyphs(font, .horizontal, &glyph, &bounds, 1)
        let empty = Entry(uv: .zero, left: 0, top: 0, width: 0, height: 0, isColor: false)
        if bounds.isEmpty { return empty }

        let pad = 1
        let phase = CGFloat(key.phase) / CGFloat(Self.phases)
        let minX = Int((bounds.minX * scale).rounded(.down)), maxX = Int((bounds.maxX * scale + phase).rounded(.up))
        let minY = Int((bounds.minY * scale).rounded(.down)), maxY = Int((bounds.maxY * scale).rounded(.up))
        let w = maxX - minX + 2 * pad, h = maxY - minY + 2 * pad
        let bpp = isColor ? 4 : 1

        let dim = isColor ? Self.colorDimension : Self.grayDimension
        guard w < dim / 4, h < dim / 4 else { return empty }        // absurdly large glyph: skip
        var slot = isColor ? colorPacker.pack(w, h) : grayPacker.pack(w, h)
        if slot == nil {
            // Full: start over. Glyphs already placed in this frame become stale, which the generation signals.
            // Fresh textures: frames still in flight sample the old ones (`color` is re-created below).
            if isColor {
                colorPacker = ShelfPacker(width: dim, height: dim)
                color = nil
            } else {
                grayPacker = ShelfPacker(width: dim, height: dim)
                gray = Self.makeTexture(device, .r8Unorm, dim)!
            }
            entries = entries.filter { $0.value.isColor != isColor }
            generation += 1
            slot = isColor ? colorPacker.pack(w, h) : grayPacker.pack(w, h)
        }
        guard let (sx, sy) = slot else { return empty }

        var scratch = [UInt8](repeating: 0, count: w * h * bpp)
        scratch.withUnsafeMutableBytes { buf in
            let space = isColor ? CGColorSpace(name: CGColorSpace.sRGB)! : CGColorSpaceCreateDeviceGray()
            let info = isColor ? CGImageAlphaInfo.premultipliedLast.rawValue : CGImageAlphaInfo.none.rawValue
            guard let ctx = CGContext(data: buf.baseAddress, width: w, height: h, bitsPerComponent: 8,
                                      bytesPerRow: w * bpp, space: space, bitmapInfo: info) else { return }
            ctx.setShouldAntialias(true)
            ctx.setShouldSmoothFonts(false)
            ctx.setAllowsFontSubpixelPositioning(true)
            ctx.setShouldSubpixelPositionFonts(true)
            ctx.setAllowsFontSubpixelQuantization(false)
            if !isColor { ctx.setFillColor(gray: 1, alpha: 1) }
            ctx.scaleBy(x: scale, y: scale)
            var pos = CGPoint(x: (CGFloat(pad - minX) + phase) / scale, y: CGFloat(pad - minY) / scale)
            CTFontDrawGlyphs(font, &glyph, &pos, 1, ctx)
        }
        let texture: MTLTexture
        if isColor {
            if color == nil { color = Self.makeTexture(device, .rgba8Unorm, dim) }
            texture = color!
        } else {
            texture = gray
        }
        scratch.withUnsafeBytes {
            texture.replace(region: MTLRegionMake2D(sx, sy, w, h), mipmapLevel: 0,
                            withBytes: $0.baseAddress!, bytesPerRow: w * bpp)
        }
        let fd = Float(dim)
        return Entry(uv: SIMD4(Float(sx) / fd, Float(sy) / fd, Float(sx + w) / fd, Float(sy + h) / fd),
                     left: Float(minX - pad), top: Float(maxY + pad), width: Float(w), height: Float(h), isColor: isColor)
    }
}

/// Shelf (row) packing: a glyph goes on the first shelf tall enough (and not much taller) with room left.
struct ShelfPacker {
    let width: Int
    let height: Int
    private var shelves: [(y: Int, h: Int, x: Int)] = []
    private var nextY = 0

    init(width: Int, height: Int) { self.width = width; self.height = height }

    mutating func pack(_ w: Int, _ h: Int) -> (Int, Int)? {
        let gap = 1
        for i in shelves.indices where h <= shelves[i].h && h * 4 >= shelves[i].h * 3 && shelves[i].x + w <= width {
            let x = shelves[i].x
            shelves[i].x += w + gap
            return (x, shelves[i].y)
        }
        guard nextY + h <= height, w <= width else { return nil }
        shelves.append((nextY, h, w + gap))
        defer { nextY += h + gap }
        return (0, nextY)
    }
}
