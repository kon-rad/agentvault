import Foundation
import Metal
import CoreGraphics
import CoreText

/// Background CoreText-to-MTLTexture LRU cache for Tier-2 close-zoom transcript rendering.
/// Bounded to `maxTiles` (~48 MB VRAM at 24 × 1024×512 RGBA8) so memory never grows unbounded.
@MainActor
final class TranscriptTileCache {
    private let device: MTLDevice
    private let store: TimelineStore
    private let maxTiles: Int
    private let texWidth = 1024
    private let texHeight = 512

    private var textures: [String: MTLTexture] = [:]
    private var lruOrder: [String] = []
    private var inFlight: Set<String> = []
    private var onTileReady: (() -> Void)?

    init(device: MTLDevice, store: TimelineStore, maxTiles: Int = 24, onTileReady: (() -> Void)? = nil) {
        self.device = device
        self.store = store
        self.maxTiles = maxTiles
        self.onTileReady = onTileReady
    }

    func clear() {
        textures.removeAll()
        lruOrder.removeAll()
        inFlight.removeAll()
    }

    func texture(for sessionKey: String) -> MTLTexture? {
        guard let tex = textures[sessionKey] else { return nil }
        touchLRU(sessionKey)
        return tex
    }

    /// Schedules background SQLite text fetch + CoreText rasterization if not cached or in-flight.
    func requestTile(for session: TimelineSession, windowStart: Int64, windowEnd: Int64) {
        let key = session.key
        if textures[key] != nil {
            touchLRU(key)
            return
        }
        guard !inFlight.contains(key) else { return }
        inFlight.insert(key)

        let storeRef = self.store
        let width = self.texWidth
        let height = self.texHeight
        let title = session.title
        let harness = TimelineHarnessPalette.displayName(for: session.harness)
        let harnessRGB = TimelineHarnessPalette.rgb(for: session.harness)
        let model = session.model ?? ""
        let startTs = max(session.startedAt, windowStart)
        let endTs = min(session.endedAt, windowEnd)

        Task.detached(priority: .utility) { [weak self] in
            let lines = (try? storeRef.fetchTranscriptLines(
                sessionKey: key,
                startTs: startTs,
                endTs: endTs,
                limit: 36
            )) ?? []

            let pixels = Self.rasterizeRibbonTexture(
                width: width,
                height: height,
                title: title,
                harness: harness,
                harnessRGB: harnessRGB,
                model: model,
                lines: lines
            )

            await MainActor.run { [weak self] in
                guard let self else { return }
                self.inFlight.remove(key)
                guard let pixels else { return }
                if let tex = self.uploadTexture(pixels: pixels, width: width, height: height) {
                    self.storeTexture(tex, for: key)
                    self.onTileReady?()
                }
            }
        }
    }

    private func touchLRU(_ key: String) {
        if let idx = lruOrder.firstIndex(of: key) {
            lruOrder.remove(at: idx)
        }
        lruOrder.append(key)
    }

    private func storeTexture(_ tex: MTLTexture, for key: String) {
        textures[key] = tex
        touchLRU(key)
        while lruOrder.count > maxTiles {
            let evicted = lruOrder.removeFirst()
            textures.removeValue(forKey: evicted)
        }
    }

    private func uploadTexture(pixels: Data, width: Int, height: Int) -> MTLTexture? {
        let desc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .rgba8Unorm,
            width: width,
            height: height,
            mipmapped: false
        )
        desc.usage = [.shaderRead]
        desc.storageMode = .shared
        guard let tex = device.makeTexture(descriptor: desc) else { return nil }
        pixels.withUnsafeBytes { rawBuf in
            guard let ptr = rawBuf.baseAddress else { return }
            tex.replace(
                region: MTLRegionMake2D(0, 0, width, height),
                mipmapLevel: 0,
                withBytes: ptr,
                bytesPerRow: width * 4
            )
        }
        return tex
    }

    /// Off-main-thread CoreText rasterization of a session's transcript snippet strip.
    private nonisolated static func rasterizeRibbonTexture(
        width: Int,
        height: Int,
        title: String,
        harness: String,
        harnessRGB: SIMD3<Float>,
        model: String,
        lines: [TimelineTranscriptLine]
    ) -> Data? {
        let bytesPerRow = width * 4
        var data = Data(count: bytesPerRow * height)

        let success = data.withUnsafeMutableBytes { rawBuf -> Bool in
            guard let base = rawBuf.baseAddress else { return false }
            let cs = CGColorSpaceCreateDeviceRGB()
            guard let ctx = CGContext(
                data: base,
                width: width,
                height: height,
                bitsPerComponent: 8,
                bytesPerRow: bytesPerRow,
                space: cs,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ) else { return false }

            // Flip coordinate system so y=0 is top-left (matches shader UV)
            ctx.translateBy(x: 0, y: CGFloat(height))
            ctx.scaleBy(x: 1, y: -1)

            // Subtle dark translucent backing
            ctx.setFillColor(red: 0.055, green: 0.065, blue: 0.095, alpha: 0.90)
            ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))

            // Header bar tinted with harness color
            ctx.setFillColor(
                red: CGFloat(harnessRGB.x) * 0.28,
                green: CGFloat(harnessRGB.y) * 0.28,
                blue: CGFloat(harnessRGB.z) * 0.28,
                alpha: 0.96
            )
            ctx.fill(CGRect(x: 0, y: 0, width: width, height: 42))

            // Draw header text
            let headerFont = Self.makeMonospaceFont(size: 16, bold: true)
            let headerText = "[\(harness.uppercased())]  \(title)\(model.isEmpty ? "" : "  •  \(model)")"
            drawTextLine(
                ctx: ctx,
                text: String(headerText.prefix(96)),
                font: headerFont,
                color: CGColor(colorSpace: cs, components: [0.96, 0.96, 0.96, 1.0])!,
                rect: CGRect(x: 16, y: 10, width: CGFloat(width - 32), height: 24)
            )

            // Draw transcript lines in two columns if many, or single clean readable column
            let bodyFont = Self.makeMonospaceFont(size: 13, bold: false)
            let tagFont = Self.makeMonospaceFont(size: 11, bold: true)
            let rowHeight: CGFloat = 22
            let maxRows = min(lines.count, Int((CGFloat(height) - 56) / rowHeight))

            let formatter = DateFormatter()
            formatter.dateFormat = "HH:mm:ss"

            for i in 0..<maxRows {
                let line = lines[i]
                let y = 50 + CGFloat(i) * rowHeight
                let rgb = line.category.rgb

                // Left event-color flash bar
                ctx.setFillColor(
                    red: CGFloat(rgb.x),
                    green: CGFloat(rgb.y),
                    blue: CGFloat(rgb.z),
                    alpha: 0.95
                )
                ctx.fill(CGRect(x: 14, y: y + 3, width: 5, height: rowHeight - 6))

                // Soft row highlight tint
                ctx.setFillColor(
                    red: CGFloat(rgb.x),
                    green: CGFloat(rgb.y),
                    blue: CGFloat(rgb.z),
                    alpha: 0.08
                )
                ctx.fill(CGRect(x: 22, y: y + 1, width: CGFloat(width - 36), height: rowHeight - 2))

                // Timestamp + tag
                let tsStr = formatter.string(from: Date(timeIntervalSince1970: TimeInterval(line.ts)))
                let tag = "\(tsStr) \(line.category.label.uppercased().prefix(5))"
                drawTextLine(
                    ctx: ctx,
                    text: tag,
                    font: tagFont,
                    color: CGColor(colorSpace: cs, components: [CGFloat(rgb.x), CGFloat(rgb.y), CGFloat(rgb.z), 1.0])!,
                    rect: CGRect(x: 28, y: y + 3, width: 132, height: rowHeight - 4)
                )

                // Transcript snippet
                let prefix = line.toolName.map { "\($0): " } ?? ""
                let body = String((prefix + line.text).prefix(98))
                drawTextLine(
                    ctx: ctx,
                    text: body,
                    font: bodyFont,
                    color: CGColor(colorSpace: cs, components: [0.90, 0.90, 0.90, 0.96])!,
                    rect: CGRect(x: 164, y: y + 2, width: CGFloat(width - 180), height: rowHeight - 3)
                )
            }

            if lines.isEmpty {
                drawTextLine(
                    ctx: ctx,
                    text: "No text turns in selected window",
                    font: bodyFont,
                    color: CGColor(colorSpace: cs, components: [0.55, 0.55, 0.55, 1.0])!,
                    rect: CGRect(x: 24, y: 64, width: 400, height: 24)
                )
            }

            return true
        }

        return success ? data : nil
    }

    private nonisolated static func makeMonospaceFont(size: CGFloat, bold: Bool) -> CTFont {
        let base = CTFontCreateUIFontForLanguage(.userFixedPitch, size, nil)
            ?? CTFontCreateWithName("Menlo" as CFString, size, nil)
        if bold,
           let boldFont = CTFontCreateCopyWithSymbolicTraits(base, size, nil, .boldTrait, .boldTrait) {
            return boldFont
        }
        return base
    }

    private nonisolated static func drawTextLine(
        ctx: CGContext,
        text: String,
        font: CTFont,
        color: CGColor,
        rect: CGRect
    ) {
        let attrs: [CFString: Any] = [
            kCTFontAttributeName: font,
            kCTForegroundColorAttributeName: color
        ]
        let attrStr = CFAttributedStringCreate(kCFAllocatorDefault, text as CFString, attrs as CFDictionary)!
        let ctLine = CTLineCreateWithAttributedString(attrStr)

        ctx.saveGState()
        // CoreText expects an unflipped text matrix
        ctx.textMatrix = CGAffineTransform(scaleX: 1, y: -1)
        ctx.textPosition = CGPoint(x: rect.minX, y: rect.minY + CTFontGetAscent(font))
        CTLineDraw(ctLine, ctx)
        ctx.restoreGState()
    }
}
