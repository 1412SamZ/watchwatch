import CoreGraphics
import Foundation

public enum RenderPowerMode: String, Sendable, CaseIterable {
    /// Naive unoptimized reference baseline: rebuilds full room & every pixel every tick at 30 FPS.
    case v0NaiveBaseline
    /// Production mode: static room baked once, 0 FPS idle/AOD, 1 FPS active micro-tick.
    case v1Optimized

    public var displayName: String {
        switch self {
        case .v0NaiveBaseline: return "v0 基线"
        case .v1Optimized: return "v1 省电"
        }
    }

    public var activeTickHz: Double {
        switch self {
        case .v0NaiveBaseline: return 30.0
        case .v1Optimized: return 1.0
        }
    }
}

public struct DeskSlot: Equatable, Sendable {
    public let index: Int
    public let originX: Int
    public let originY: Int
    public let deskOriginX: Int
    public let deskOriginY: Int
    public let width: Int
    public let height: Int
    public let agentIndex: Int?
}

public struct OfficeLayout: Equatable, Sendable {
    public let canvasWidth: Int
    public let canvasHeight: Int
    public let windowBottomY: Int
    public let columns: Int
    public let rows: Int
    public let hSpacing: Int
    public let desksPerPage: Int
    public let slots: [DeskSlot]

    /// Priority 1: Keep @4x Pixtuoid sprites crisp and readable (never mushy micro-dots).
    /// Priority 2: Pack as many legible desks as fit cleanly inside the Watch viewport.
    public static func compute(viewportWidthPt: Int, viewportHeightPt: Int) -> OfficeLayout {
        // Render at 1 logical pixel = 1 texel (drawn nearest-neighbor at Retina @2x = ultra-crisp).
        let w = max(140, viewportWidthPt)
        let h = max(160, viewportHeightPt)

        let deskW = 56
        let bayH = 58 // guarantees nameplate never overlaps the next row's hair (legibility > density)
        let windowBottom = h >= 240 ? 44 : 40
        let bottomHudSafe = 24

        let usableH = h - windowBottom - bottomHudSafe
        let cols = 2 // 2 * 56 = 112 pt leaves crisp aisles & room decor even on 40mm (162pt)
        let rows = max(2, min(3, usableH / bayH))
        let desksPerPage = cols * rows

        let hSpacing = max(10, (w - cols * deskW) / (cols + 1))
        let totalBayH = rows * bayH
        let vGap = max(2, (usableH - totalBayH) / (rows + 1))

        var slots: [DeskSlot] = []
        var idx = 0
        for r in 0..<rows {
            for c in 0..<cols {
                let deskX = hSpacing + c * (deskW + hSpacing)
                let bayTop = windowBottom + vGap + r * (bayH + vGap)
                let deskY = bayTop + 18
                slots.append(
                    DeskSlot(
                        index: idx,
                        originX: deskX,
                        originY: bayTop,
                        deskOriginX: deskX,
                        deskOriginY: deskY,
                        width: deskW,
                        height: bayH,
                        agentIndex: nil
                    )
                )
                idx += 1
            }
        }

        return OfficeLayout(
            canvasWidth: w,
            canvasHeight: h,
            windowBottomY: windowBottom,
            columns: cols,
            rows: rows,
            hSpacing: hSpacing,
            desksPerPage: desksPerPage,
            slots: slots
        )
    }

    /// Maps a Watch viewport tap (in points) to the occupied agent index on the current page.
    /// Returns nil when tapping outside any occupied desk bay (e.g. window, aisle, empty desk).
    public func agentIndex(at point: CGPoint, pageIndex: Int, agentCount: Int) -> Int? {
        let px = Double(point.x)
        let py = Double(point.y)
        let startIdx = max(0, pageIndex) * desksPerPage
        for slot in slots {
            let x0 = Double(slot.originX - 4)
            let x1 = Double(slot.originX + slot.width + 6)
            let y0 = Double(slot.originY - 8) // include hair / `?` bubble above desk bay
            let y1 = Double(slot.deskOriginY + 38) // include bottom nameplate
            if px >= x0 && px <= x1 && py >= y0 && py <= y1 {
                let candidate = startIdx + slot.index
                return candidate < agentCount ? candidate : nil
            }
        }
        return nil
    }
}

public struct RenderMetrics: Sendable, Equatable {
    public var framesRendered: Int = 0
    public var backgroundBakes: Int = 0
    public var pixelsWritten: Int64 = 0
    public var spritesBlitted: Int = 0
    public var totalRenderNs: UInt64 = 0

    public var avgFrameMs: Double {
        guard framesRendered > 0 else { return 0 }
        return Double(totalRenderNs) / Double(framesRendered) / 1_000_000.0
    }
}

/// Pure CoreGraphics pixel-office renderer using MIT Pixtuoid @4x sprites.
/// Supports both v0 naive baseline (for reproducible A/B measurements) and v1 baked low-power rendering.
public final class PixelOfficeRenderer: @unchecked Sendable {
    public let pack: PixtuoidSpritePack
    public var metrics = RenderMetrics()

    private var cachedBgKey: String?
    private var cachedBgPixels: [RGBA8] = []
    private var decodedSpriteCache: [String: DecodedSprite] = [:]
    private var workingPixels: [RGBA8] = []
    private var lastFrameW = 0
    private var lastFrameH = 0

    private struct DecodedSprite {
        let w: Int
        let h: Int
        let pixels: [RGBA8]
        let marks: [String: [Int]]
    }

    public init(pack: PixtuoidSpritePack) {
        self.pack = pack
    }

    public func resetMetrics() {
        metrics = RenderMetrics()
    }

    public func invalidateCache() {
        cachedBgKey = nil
        decodedSpriteCache.removeAll(keepingCapacity: true)
    }

    /// True only when the scene is active/wrist-up AND either v0 baseline is selected
    /// or at least one agent is actively running / awaiting action.
    public static func shouldAnimate(
        summary: WatchSummary,
        isSceneActive: Bool,
        mode: RenderPowerMode
    ) -> Bool {
        guard isSceneActive else { return false }
        if mode == .v0NaiveBaseline { return true }
        return summary.runningCount > 0 || summary.requiresActionCount > 0
    }

    public func pageCount(for summary: WatchSummary, layout: OfficeLayout) -> Int {
        guard !summary.agents.isEmpty else { return 1 }
        return (summary.agents.count + layout.desksPerPage - 1) / layout.desksPerPage
    }

    public func renderFrame(
        summary: WatchSummary,
        layout: OfficeLayout,
        pageIndex: Int,
        tick: Int,
        mode: RenderPowerMode,
        isStale: Bool = false,
        drawNameplates: Bool = true
    ) -> CGImage? {
        let startNs = DispatchTime.now().uptimeNanoseconds
        let w = layout.canvasWidth
        let h = layout.canvasHeight
        let pixelCount = w * h

        if lastFrameW != w || lastFrameH != h || workingPixels.count != pixelCount {
            workingPixels = Array(repeating: PixtuoidTheme.bgFallback, count: pixelCount)
            lastFrameW = w
            lastFrameH = h
        }

        let bgKey = "\(w)x\(h)|p\(pageIndex)|rows\(layout.rows)"
        var pixelsWrittenThisFrame: Int64 = 0
        var spritesThisFrame = 0

        if mode == .v0NaiveBaseline || cachedBgKey != bgKey || cachedBgPixels.count != pixelCount {
            var bg = Array(repeating: PixtuoidTheme.bgFallback, count: pixelCount)
            spritesThisFrame += bakeStaticRoom(into: &bg, layout: layout, pageIndex: pageIndex)
            pixelsWrittenThisFrame += Int64(pixelCount)
            metrics.backgroundBakes += 1
            if mode == .v1Optimized {
                cachedBgPixels = bg
                cachedBgKey = bgKey
            }
            workingPixels = bg
        } else {
            // Fast memcpy of pre-baked static room (zero skyline/carpet/furniture recalculation).
            workingPixels.withUnsafeMutableBufferPointer { dst in
                cachedBgPixels.withUnsafeBufferPointer { src in
                    dst.baseAddress?.update(from: src.baseAddress!, count: pixelCount)
                }
            }
        }

        // Draw dynamic agents paged cleanly (priority order already sorted in WatchSummary).
        let startIdx = max(0, pageIndex) * layout.desksPerPage
        for slot in layout.slots {
            let agentIdx = startIdx + slot.index
            guard agentIdx < summary.agents.count else {
                // Empty desk chair when unoccupied
                if let chair = pack.frame("desk_chair@4x") {
                    blit(chair, into: &workingPixels, w: w, h: h, x: slot.deskOriginX + 12, y: slot.deskOriginY - 12, overrides: [:])
                    spritesThisFrame += 1
                }
                if let desk = pack.frame("desk@4x") {
                    blit(desk, into: &workingPixels, w: w, h: h, x: slot.deskOriginX, y: slot.deskOriginY, overrides: [:])
                    spritesThisFrame += 1
                }
                continue
            }

            let agent = summary.agents[agentIdx]
            let isTyping = agent.activity.state == .running
            let isAlert = agent.activity.state == .requiresAction
            let isSleeping = agent.activity.state == .idle || agent.activity.state == .unknown

            // Deterministic per-agent look (shirt hue by cwd/source team, hair & skin by id).
            let teamHash = abs((agent.cwdBasename ?? agent.source).utf8.reduce(5381) { ($0 << 5) &+ $0 &+ Int($1) })
            let idHash = Int(agent.id & 0xFFFF)
            let shirt = PixtuoidTheme.shirtColors[teamHash % PixtuoidTheme.shirtColors.count]
            let hair = PixtuoidTheme.hairColors[(idHash / 7) % PixtuoidTheme.hairColors.count]
            let skin = PixtuoidTheme.skinColors[(idHash / 3) % PixtuoidTheme.skinColors.count]
            let hairstyle = pack.hairstyles.isEmpty ? "crop" : pack.hairstyles[idHash % pack.hairstyles.count]

            let charOverrides: [Character: RGBA8] = [
                "B": shirt,
                "H": hair,
                "S": skin,
            ]

            // Ground shadow beneath bay + cozy warm/amber desk lamp glow pool
            fillRect(&workingPixels, w: w, h: h, x: slot.deskOriginX + 1, y: slot.deskOriginY + 30, rw: 54, rh: 7, color: PixtuoidTheme.shadow)
            if isAlert {
                let pulse: UInt8 = (tick % 2 == 0) ? 54 : 36
                drawSoftGlow(&workingPixels, w: w, h: h, cx: slot.deskOriginX + 28, cy: slot.deskOriginY + 4, radius: 26, color: PixtuoidTheme.lampGlowAlert, maxAlpha: pulse)
            } else if isTyping {
                let pulse: UInt8 = (tick % 2 == 0) ? 56 : 40
                drawSoftGlow(&workingPixels, w: w, h: h, cx: slot.deskOriginX + 16, cy: slot.deskOriginY + 6, radius: 26, color: PixtuoidTheme.lampGlowWarm, maxAlpha: pulse)
            } else {
                drawSoftGlow(&workingPixels, w: w, h: h, cx: slot.deskOriginX + 14, cy: slot.deskOriginY + 10, radius: 18, color: PixtuoidTheme.lampGlowCool, maxAlpha: 14)
            }

            // Character sprite + hairstyle behind layer (seated behind the desk)
            let charSpriteName: String
            let charYOffset: Int
            if isTyping {
                charSpriteName = (tick % 2 == 0) ? "typing_0@4x" : "typing_1@4x"
                charYOffset = -27
            } else if isSleeping {
                charSpriteName = (tick % 4 < 2) ? "seated_sleeping@4x" : "seated_sleeping_alt@4x"
                charYOffset = -24
            } else {
                charSpriteName = "seated@4x"
                charYOffset = -24
            }

            let charX = slot.deskOriginX + 12
            let charY = slot.deskOriginY + charYOffset
            let lookKey = "\(agent.id)|\(teamHash % PixtuoidTheme.shirtColors.count)|\(idHash % max(1, pack.hairstyles.count))"
            if let body = decodedSprite(charSpriteName, lookKey: lookKey, overrides: charOverrides, mode: mode) {
                let bodyHead = body.marks["head.front"] ?? [16, 12]
                if let hairBehind = decodedSprite("hair_\(hairstyle)_front_behind@4x", lookKey: lookKey, overrides: charOverrides, mode: mode) {
                    let hMark = hairBehind.marks["head.front"] ?? [16, 18]
                    blitDecoded(hairBehind, into: &workingPixels, w: w, h: h, x: charX + bodyHead[0] - hMark[0], y: charY + bodyHead[1] - hMark[1])
                    spritesThisFrame += 1
                }
                blitDecoded(body, into: &workingPixels, w: w, h: h, x: charX, y: charY)
                spritesThisFrame += 1
                if let hairOver = decodedSprite("hair_\(hairstyle)_front_over@4x", lookKey: lookKey, overrides: charOverrides, mode: mode) {
                    let hMark = hairOver.marks["head.front"] ?? [16, 18]
                    blitDecoded(hairOver, into: &workingPixels, w: w, h: h, x: charX + bodyHead[0] - hMark[0], y: charY + bodyHead[1] - hMark[1])
                    spritesThisFrame += 1
                }
            }

            // Desk (monitor back turns to viewer; LED strip sits STRICTLY inside bezel & BEHIND paper stack!)
            if let desk = decodedSprite("desk@4x", lookKey: "static", overrides: [:], mode: mode) {
                blitDecoded(desk, into: &workingPixels, w: w, h: h, x: slot.deskOriginX, y: slot.deskOriginY)
                spritesThisFrame += 1

                // Per-tool monitor rim LED confined cleanly inside monitor bezel (drawn BEFORE paper stack!)
                if isTyping {
                    let glow = PixtuoidTheme.toolGlow(agent.activity.tool?.kind)
                    let pulseAlpha: UInt8 = (tick % 2 == 0) ? 240 : 195
                    fillRect(&workingPixels, w: w, h: h, x: slot.deskOriginX + 16, y: slot.deskOriginY + 4, rw: 24, rh: 2, color: RGBA8(r: glow.r, g: glow.g, b: glow.b, a: pulseAlpha))
                } else if isAlert {
                    fillRect(&workingPixels, w: w, h: h, x: slot.deskOriginX + 16, y: slot.deskOriginY + 4, rw: 24, rh: 2, color: PixtuoidTheme.labelRequiresAction)
                }

                // Coffee cup at @mark cup
                if let cupMark = desk.marks["cup"], let cup = decodedSprite("desk_cup@4x", lookKey: "static", overrides: [:], mode: mode) {
                    blitDecoded(cup, into: &workingPixels, w: w, h: h, x: slot.deskOriginX + cupMark[0] - 4, y: slot.deskOriginY + cupMark[1] - 4)
                    spritesThisFrame += 1
                }

                // Scaled token stack at @mark tower (tiered buckets so stacks show real variety!)
                if agent.tokens > 8_000, let towerMark = desk.marks["tower"] {
                    if agent.tokens < 30_000, let sheet = decodedSprite("token_sheet@4x", lookKey: "static", overrides: [:], mode: mode) {
                        blitDecoded(sheet, into: &workingPixels, w: w, h: h, x: slot.deskOriginX + towerMark[0] - 6, y: slot.deskOriginY + towerMark[1] - 2)
                        spritesThisFrame += 1
                    } else {
                        let frameIdx = agent.tokens > 250_000 ? 2 : (agent.tokens > 90_000 ? 1 : 0)
                        if let tower = decodedSprite("token_tower@4x", frameIndex: frameIdx, lookKey: "static", overrides: [:], mode: mode) {
                            blitDecoded(tower, into: &workingPixels, w: w, h: h, x: slot.deskOriginX + towerMark[0] - 6, y: slot.deskOriginY + towerMark[1] - tower.h + 4)
                            spritesThisFrame += 1
                        }
                    }
                }
            }

            // Overhead state bubble placed beside head so face & eyes are NEVER blocked!
            if isAlert {
                let bob = (tick % 2 == 0) ? 0 : -1
                drawAlertBubble(into: &workingPixels, w: w, h: h, cx: slot.deskOriginX + 49, topY: slot.originY + bob)
            } else if isSleeping {
                let floatY = (tick % 4) / 2
                drawPixelText("ZZ", into: &workingPixels, w: w, h: h, x: slot.deskOriginX + 44, y: slot.originY + 2 - floatY, color: PixtuoidTheme.sleepZ)
            }

            if drawNameplates {
                // Crisp miniature nameplate along bottom edge of desk bay (provider bar strictly independent of state border!)
                let labelColor: RGBA8
                let borderColor: RGBA8
                if isAlert {
                    labelColor = PixtuoidTheme.labelRequiresAction
                    borderColor = PixtuoidTheme.labelRequiresAction
                } else if isTyping {
                    labelColor = PixtuoidTheme.labelRunning
                    borderColor = RGBA8(hex: 0x3b8f50)
                } else {
                    labelColor = PixtuoidTheme.labelIdle
                    borderColor = PixtuoidTheme.tooltipBorderIdle
                }
                drawNameplate(
                    title: shortWatchLabel(agent),
                    accent: PixtuoidTheme.sourceHue(agent.sourcePrefix),
                    border: borderColor,
                    textColor: labelColor,
                    into: &workingPixels,
                    w: w,
                    h: h,
                    centerX: slot.deskOriginX + 28,
                    topY: slot.deskOriginY + 27
                )
            }

            pixelsWrittenThisFrame += Int64(slot.width * slot.height)
        }

        // Office cat: grounded safely inside bottom-right floor corner on wide watches (no window-sill hair collisions on 40/42mm!)
        if w >= 195 {
            let catKey = summary.runningCount > 0 ? ((tick % 2 == 0) ? "cat_sit_0@4x" : "cat_sit_1@4x") : ((tick % 4 < 2) ? "cat_sleep_0@4x" : "cat_sleep_1@4x")
            if let cat = decodedSprite(catKey, lookKey: "static", overrides: [:], mode: mode) {
                let catX = w - cat.w - 13
                let catY = h - cat.h - 25
                // Soft contact shadow + cozy plum rug inset comfortably from physical bezel curve
                fillRect(&workingPixels, w: w, h: h, x: catX - 2, y: catY + cat.h - 4, rw: cat.w + 4, rh: 6, color: PixtuoidTheme.shadow)
                fillRect(&workingPixels, w: w, h: h, x: catX - 1, y: catY + cat.h - 4, rw: cat.w + 2, rh: 5, color: PixtuoidTheme.rugTrim)
                fillRect(&workingPixels, w: w, h: h, x: catX, y: catY + cat.h - 3, rw: cat.w, rh: 3, color: PixtuoidTheme.rugField)
                blitDecoded(cat, into: &workingPixels, w: w, h: h, x: catX, y: catY)
                spritesThisFrame += 1
            }
        }

        // Subtle dim wash ONLY when data is very stale (never hides scene or flashes "reconnecting"!)
        if isStale {
            fillRect(&workingPixels, w: w, h: h, x: 0, y: 0, rw: w, rh: h, color: RGBA8(r: 12, g: 16, b: 28, a: 40))
        }

        let endNs = DispatchTime.now().uptimeNanoseconds
        metrics.framesRendered += 1
        metrics.spritesBlitted += spritesThisFrame
        metrics.pixelsWritten += pixelsWrittenThisFrame
        metrics.totalRenderNs += (endNs >= startNs ? endNs - startNs : 0)

        return makeCGImage(pixels: &workingPixels, width: w, height: h)
    }

    private func bakeStaticRoom(into pixels: inout [RGBA8], layout: OfficeLayout, pageIndex: Int) -> Int {
        let w = layout.canvasWidth
        let h = layout.canvasHeight
        let winH = layout.windowBottomY - 6
        var sprites = 0

        // 1. Twilight dusk sky gradient (deep indigo -> violet -> warm plum horizon)
        for y in 0..<max(1, winH) {
            let t = Double(y) / Double(max(1, winH - 1))
            let c0: RGBA8
            let c1: RGBA8
            let localT: Double
            if t < 0.55 {
                c0 = PixtuoidTheme.nightSkyA
                c1 = PixtuoidTheme.nightSkyMid
                localT = t / 0.55
            } else {
                c0 = PixtuoidTheme.nightSkyMid
                c1 = PixtuoidTheme.nightSkyB
                localT = (t - 0.55) / 0.45
            }
            let sky = RGBA8(
                r: UInt8(Double(c0.r) * (1 - localT) + Double(c1.r) * localT),
                g: UInt8(Double(c0.g) * (1 - localT) + Double(c1.g) * localT),
                b: UInt8(Double(c0.b) * (1 - localT) + Double(c1.b) * localT)
            )
            let rowStart = y * w
            for x in 0..<w {
                pixels[rowStart + x] = sky
            }
        }

        // Subtle star specks in upper left/center window sky (keep top-right clean for watchOS clock)
        let stars: [(Int, Int)] = [(16, 4), (32, 8), (54, 5), (72, 9), (118, 6)]
        for (sx, sy) in stars where sx < w - 76 && sy < winH - 8 {
            setPixel(&pixels, w: w, h: h, x: sx, y: sy, color: RGBA8(hex: 0xdce4ff, a: 150))
        }

        // 2. City skyline silhouettes + muted windows (top-right clock safe zone kept clean & dark!)
        let towers: [(Int, Int, Int, Bool)] = [
            (4, 16, winH - 9, false),
            (22, 22, winH - 4, true),
            (48, 14, winH - 11, false),
            (66, 24, winH - 6, true),
            (94, 18, winH - 10, false),
            (116, 24, winH - 5, true),
            (144, 20, winH - 9, false),
            (168, 28, winH - 6, true),
        ]
        for (tx, tw, th, lit) in towers {
            guard tx < w else { continue }
            let bodyColor = lit ? PixtuoidTheme.buildingLight : PixtuoidTheme.buildingDark
            let topY = max(2, winH - th)
            fillRect(&pixels, w: w, h: h, x: tx, y: topY, rw: tw, rh: winH - topY, color: bodyColor)
            var wy = topY + 4
            var seed = tx * 31 + pageIndex * 17
            while wy + 3 < winH {
                var wx = tx + 3
                while wx + 3 < tx + tw - 1 {
                    seed = (seed &* 1103515245 &+ 12345) & 0x7FFFFFFF
                    // Keep upper-right watchOS clock & share icon band free of distracting windows
                    let inClockZone = (wx >= w - 96) && (wy < 34)
                    if !inClockZone && (seed % 5 < 2) {
                        let wc = PixtuoidTheme.cityWindows[(seed / 5) % PixtuoidTheme.cityWindows.count]
                        fillRect(&pixels, w: w, h: h, x: wx, y: wy, rw: 2, rh: 2, color: wc)
                    }
                    wx += 5
                }
                wy += 6
            }
        }

        // Window mullions & wall trim
        var mx = 0
        while mx < w {
            fillRect(&pixels, w: w, h: h, x: mx, y: 0, rw: 2, rh: winH, color: PixtuoidTheme.windowFrame)
            mx += 42
        }
        fillRect(&pixels, w: w, h: h, x: 0, y: winH, rw: w, rh: 6, color: PixtuoidTheme.wall)
        fillRect(&pixels, w: w, h: h, x: 0, y: winH, rw: w, rh: 1, color: PixtuoidTheme.wallTrim)
        fillRect(&pixels, w: w, h: h, x: 0, y: layout.windowBottomY - 1, rw: w, rh: 1, color: PixtuoidTheme.windowFrame)

        // Feathered dark scrim over top-right corner (zero hard vertical cut!) so watchOS clock reads effortlessly
        let scrimX0 = max(0, w - 110)
        let scrimH = min(winH, 34)
        let fadeW = 28
        for sx in scrimX0..<w {
            let t = min(1.0, Double(sx - scrimX0) / Double(fadeW))
            let a = UInt8((110.0 * t).rounded())
            guard a > 0 else { continue }
            fillRect(&pixels, w: w, h: h, x: sx, y: 0, rw: 1, rh: scrimH, color: RGBA8(r: 10, g: 12, b: 22, a: a))
        }

        // 3. Calm matte slate-blue tiled office floor (low noise, OLED-friendly contrast for warm wood desks!)
        let tileSize = 16
        for y in layout.windowBottomY..<h {
            let rowStart = y * w
            let ty = (y - layout.windowBottomY) / tileSize
            let isHorizGrout = ((y - layout.windowBottomY) % tileSize) == 0
            for x in 0..<w {
                let tx = x / tileSize
                let isVertGrout = (x % tileSize) == 0
                if isHorizGrout || isVertGrout {
                    pixels[rowStart + x] = PixtuoidTheme.floorGrout
                    continue
                }
                var hval = UInt32(truncatingIfNeeded: x &* 374761393 &+ y &* 668265263)
                hval = (hval ^ (hval >> 13)) &* 1274126177
                hval = hval ^ (hval >> 16)
                let base = ((tx + ty) % 2 == 0) ? PixtuoidTheme.floorBase : PixtuoidTheme.floorAlt
                pixels[rowStart + x] = (hval & 0xFF) < 5 ? PixtuoidTheme.floorSpeck : base
            }
        }

        // Gentle soft twilight spill along top floor baseboard (replaces hard diagonal polygon edge!)
        for dy in 0..<24 {
            let a = UInt8(max(0, 18 - (dy * 18) / 24))
            guard a > 0 else { break }
            fillRect(&pixels, w: w, h: h, x: 0, y: layout.windowBottomY + dy, rw: w, rh: 1, color: RGBA8(r: 120, g: 102, b: 175, a: a))
        }

        // Floor-grounded props with soft contact shadows (NO floating window-glass shelves, NO redundant wall clock, NO mystery purple square!)
        if w >= 195 {
            if let plant = pack.frame("plant_tall@4x") {
                let px = 6
                let py = layout.windowBottomY - plant.h + 10 // pot firmly grounded below baseboard on floor
                fillRect(&pixels, w: w, h: h, x: px + 4, y: py + plant.h - 3, rw: 16, rh: 4, color: PixtuoidTheme.shadow)
                blit(plant, into: &pixels, w: w, h: h, x: px, y: py, overrides: [:])
                sprites += 1
            }
            if let cab = pack.frame("filing_cabinet@4x") {
                let cx = 8
                let cy = layout.windowBottomY + 66
                fillRect(&pixels, w: w, h: h, x: cx - 1, y: cy + cab.h - 2, rw: cab.w + 2, rh: 4, color: PixtuoidTheme.shadow)
                blit(cab, into: &pixels, w: w, h: h, x: cx, y: cy, overrides: [:])
                sprites += 1
            }
            if let cooler = pack.frame("water_cooler@4x") {
                let kx = w - cooler.w - 6
                let ky = layout.windowBottomY + 54
                fillRect(&pixels, w: w, h: h, x: kx - 1, y: ky + cooler.h - 2, rw: cooler.w + 2, rh: 4, color: PixtuoidTheme.shadow)
                blit(cooler, into: &pixels, w: w, h: h, x: kx, y: ky, overrides: [:])
                sprites += 1
            }
            if let flower = pack.frame("plant_flower@4x") {
                let fx = 10
                let fy = h - 22 - 22
                fillRect(&pixels, w: w, h: h, x: fx + 4, y: fy + flower.h - 3, rw: 16, rh: 4, color: PixtuoidTheme.shadow)
                blit(flower, into: &pixels, w: w, h: h, x: fx, y: fy, overrides: [:])
                sprites += 1
            }
        } else if w >= 180 {
            if let cooler = pack.frame("water_cooler@4x") {
                let kx = w - cooler.w - 5
                let ky = layout.windowBottomY + 52
                fillRect(&pixels, w: w, h: h, x: kx - 1, y: ky + cooler.h - 2, rw: cooler.w + 2, rh: 4, color: PixtuoidTheme.shadow)
                blit(cooler, into: &pixels, w: w, h: h, x: kx, y: ky, overrides: [:])
                sprites += 1
            }
        }

        // Seamless dark-slate floor footer behind Watch HUD chips
        fillRect(&pixels, w: w, h: h, x: 0, y: h - 22, rw: w, rh: 22, color: PixtuoidTheme.footerBg)
        fillRect(&pixels, w: w, h: h, x: 0, y: h - 22, rw: w, rh: 1, color: PixtuoidTheme.footerLine)

        return sprites
    }

    private func drawSoftGlow(_ pixels: inout [RGBA8], w: Int, h: Int, cx: Int, cy: Int, radius: Int, color: RGBA8, maxAlpha: UInt8) {
        let r2 = radius * radius
        let x0 = max(0, cx - radius)
        let x1 = min(w - 1, cx + radius)
        let y0 = max(0, cy - radius)
        let y1 = min(h - 1, cy + radius)
        guard x0 <= x1, y0 <= y1 else { return }
        for py in y0...y1 {
            let dy = py - cy
            let dy2 = dy * dy
            let rowStart = py * w
            for px in x0...x1 {
                let dx = px - cx
                let d2 = dx * dx + dy2
                if d2 >= r2 { continue }
                let falloff = 1.0 - Double(d2) / Double(r2)
                let a = UInt8(Double(maxAlpha) * falloff * falloff)
                if a == 0 { continue }
                let c = RGBA8(r: color.r, g: color.g, b: color.b, a: a)
                pixels[rowStart + px] = c.blended(over: pixels[rowStart + px])
            }
        }
    }

    private func drawAlertBubble(into pixels: inout [RGBA8], w: Int, h: Int, cx: Int, topY: Int) {
        let bw = 11
        let bh = 11
        let bx = cx - bw / 2
        let by = max(1, topY)
        fillRect(&pixels, w: w, h: h, x: bx - 1, y: by, rw: bw + 2, rh: bh, color: RGBA8(hex: 0x14161e))
        fillRect(&pixels, w: w, h: h, x: bx, y: by - 1, rw: bw, rh: bh + 2, color: RGBA8(hex: 0x14161e))
        fillRect(&pixels, w: w, h: h, x: bx, y: by, rw: bw, rh: bh, color: PixtuoidTheme.labelRequiresAction)
        // Pointer tail
        fillRect(&pixels, w: w, h: h, x: cx - 1, y: by + bh, rw: 3, rh: 2, color: PixtuoidTheme.labelRequiresAction)
        // Crisp dark `?` glyph
        let ink = RGBA8(hex: 0x1a1400)
        drawPixelText("?", into: &pixels, w: w, h: h, x: cx - 2, y: by + 2, color: ink)
    }

    private func drawNameplate(
        title: String,
        accent: RGBA8,
        border: RGBA8,
        textColor: RGBA8,
        into pixels: inout [RGBA8],
        w: Int,
        h: Int,
        centerX: Int,
        topY: Int
    ) {
        let textW = PixelFont3x5.measureWidth(title)
        let boxW = min(50, textW + 8)
        let boxH = 9
        let bx = max(2, min(w - boxW - 2, centerX - boxW / 2))
        let by = max(1, min(h - 21 - boxH, topY))
        // 1px state border + dark gap + independent 2px provider stripe (never merges or hides provider color!)
        fillRect(&pixels, w: w, h: h, x: bx - 1, y: by - 1, rw: boxW + 2, rh: boxH + 2, color: border)
        fillRect(&pixels, w: w, h: h, x: bx, y: by, rw: boxW, rh: boxH, color: RGBA8(hex: 0x10121c, a: 242))
        fillRect(&pixels, w: w, h: h, x: bx + 1, y: by + 1, rw: 2, rh: boxH - 2, color: accent)
        drawPixelText(title, into: &pixels, w: w, h: h, x: bx + 5, y: by + 2, color: textColor)
    }

    private func shortWatchLabel(_ agent: AgentSnapshot) -> String {
        let raw = (agent.cwdBasename?.isEmpty == false ? agent.cwdBasename! : String(format: "%04x", agent.id & 0xFFFF)).uppercased()
        let clipped = String(raw.prefix(6))
        return "\(agent.sourcePrefix.uppercased())·\(clipped)"
    }

    private func decodedSprite(
        _ name: String,
        frameIndex: Int = 0,
        lookKey: String,
        overrides: [Character: RGBA8],
        mode: RenderPowerMode
    ) -> DecodedSprite? {
        let cacheKey = "\(name)#\(frameIndex)|\(lookKey)"
        if mode == .v1Optimized, let cached = decodedSpriteCache[cacheKey] {
            return cached
        }
        guard let frame = pack.frame(name, index: frameIndex) else { return nil }
        var buf = [RGBA8]()
        buf.reserveCapacity(frame.w * frame.h)
        for row in frame.rows {
            for ch in row {
                buf.append(ch == "." ? .clear : pack.resolvedColor(for: ch, overrides: overrides))
            }
        }
        let sprite = DecodedSprite(w: frame.w, h: frame.h, pixels: buf, marks: frame.marks)
        if mode == .v1Optimized {
            decodedSpriteCache[cacheKey] = sprite
        }
        return sprite
    }

    private func blitDecoded(
        _ sprite: DecodedSprite,
        into pixels: inout [RGBA8],
        w: Int,
        h: Int,
        x: Int,
        y: Int
    ) {
        let sw = sprite.w
        let sh = sprite.h
        let y0 = max(0, y)
        let y1 = min(h, y + sh)
        let x0 = max(0, x)
        let x1 = min(w, x + sw)
        guard x0 < x1, y0 < y1 else { return }
        for py in y0..<y1 {
            let dstRow = py * w
            let srcRow = (py - y) * sw
            for px in x0..<x1 {
                let c = sprite.pixels[srcRow + (px - x)]
                if c.a == 0 { continue }
                pixels[dstRow + px] = c.a == 255 ? c : c.blended(over: pixels[dstRow + px])
            }
        }
    }

    private func blit(
        _ frame: SpriteFrameData,
        into pixels: inout [RGBA8],
        w: Int,
        h: Int,
        x: Int,
        y: Int,
        overrides: [Character: RGBA8]
    ) {
        for (rowIdx, row) in frame.rows.enumerated() {
            let py = y + rowIdx
            if py < 0 || py >= h { continue }
            let rowStart = py * w
            var colIdx = 0
            for ch in row {
                let px = x + colIdx
                colIdx += 1
                if ch == "." || px < 0 || px >= w { continue }
                let color = pack.resolvedColor(for: ch, overrides: overrides)
                if color.a == 0 { continue }
                pixels[rowStart + px] = color.blended(over: pixels[rowStart + px])
            }
        }
    }

    private func fillRect(_ pixels: inout [RGBA8], w: Int, h: Int, x: Int, y: Int, rw: Int, rh: Int, color: RGBA8) {
        let x0 = max(0, x)
        let y0 = max(0, y)
        let x1 = min(w, x + rw)
        let y1 = min(h, y + rh)
        guard x0 < x1, y0 < y1 else { return }
        for py in y0..<y1 {
            let rowStart = py * w
            for px in x0..<x1 {
                pixels[rowStart + px] = color.blended(over: pixels[rowStart + px])
            }
        }
    }

    private func setPixel(_ pixels: inout [RGBA8], w: Int, h: Int, x: Int, y: Int, color: RGBA8) {
        guard x >= 0, x < w, y >= 0, y < h else { return }
        let idx = y * w + x
        pixels[idx] = color.blended(over: pixels[idx])
    }

    private func drawPixelText(_ text: String, into pixels: inout [RGBA8], w: Int, h: Int, x: Int, y: Int, color: RGBA8) {
        var cursorX = x
        for ch in text.uppercased() {
            guard let glyph = PixelFont3x5.glyph(for: ch), let first = glyph.first else {
                cursorX += 4
                continue
            }
            for (gy, row) in glyph.enumerated() {
                for (gx, bit) in row.enumerated() where bit == "#" {
                    setPixel(&pixels, w: w, h: h, x: cursorX + gx, y: y + gy, color: color)
                }
            }
            cursorX += first.count + 1
        }
    }

    private func makeCGImage(pixels: inout [RGBA8], width: Int, height: Int) -> CGImage? {
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bytesPerRow = width * 4
        let bitmapInfo = CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue)
        return pixels.withUnsafeMutableBytes { raw -> CGImage? in
            guard let ctx = CGContext(
                data: raw.baseAddress,
                width: width,
                height: height,
                bitsPerComponent: 8,
                bytesPerRow: bytesPerRow,
                space: colorSpace,
                bitmapInfo: bitmapInfo.rawValue
            ) else { return nil }
            return ctx.makeImage()
        }
    }
}

/// Ultra-crisp 3x5 bitmap font so pixel nameplates and bubbles never blur on 40mm Watch screens.
enum PixelFont3x5 {
    static let glyphs: [Character: [String]] = [
        "A": [".#.", "#.#", "###", "#.#", "#.#"],
        "B": ["##.", "#.#", "##.", "#.#", "##."],
        "C": [".##", "#..", "#..", "#..", ".##"],
        "D": ["##.", "#.#", "#.#", "#.#", "##."],
        "E": ["###", "#..", "##.", "#..", "###"],
        "F": ["###", "#..", "##.", "#..", "#.."],
        "G": [".##", "#..", "#.#", "#.#", ".##"],
        "H": ["#.#", "#.#", "###", "#.#", "#.#"],
        "I": ["###", ".#.", ".#.", ".#.", "###"],
        "J": ["..#", "..#", "..#", "#.#", ".#."],
        "K": ["#.#", "#.#", "##.", "#.#", "#.#"],
        "L": ["#..", "#..", "#..", "#..", "###"],
        "M": ["#.#", "###", "###", "#.#", "#.#"],
        "N": ["#..#", "##.#", "#.##", "#..#", "#..#"],
        "O": [".#.", "#.#", "#.#", "#.#", ".#."],
        "P": ["##.", "#.#", "##.", "#..", "#.."],
        "Q": [".#.", "#.#", "#.#", "###", "..#"],
        "R": ["##.", "#.#", "##.", "#.#", "#.#"],
        "S": [".##", "#..", ".#.", "..#", "##."],
        "T": ["###", ".#.", ".#.", ".#.", ".#."],
        "U": ["#.#", "#.#", "#.#", "#.#", "###"],
        "V": ["#.#", "#.#", "#.#", "#.#", ".#."],
        "W": ["#.#", "#.#", "###", "###", "#.#"],
        "X": ["#.#", "#.#", ".#.", "#.#", "#.#"],
        "Y": ["#.#", "#.#", ".#.", ".#.", ".#."],
        "Z": ["###", "..#", ".#.", "#..", "###"],
        "0": [".#.", "#.#", "#.#", "#.#", ".#."],
        "1": [".#.", "##.", ".#.", ".#.", "###"],
        "2": ["##.", "..#", ".#.", "#..", "###"],
        "3": ["##.", "..#", ".#.", "..#", "##."],
        "4": ["#.#", "#.#", "###", "..#", "..#"],
        "5": ["###", "#..", "##.", "..#", "##."],
        "6": [".##", "#..", "###", "#.#", "###"],
        "7": ["###", "..#", ".#.", ".#.", ".#."],
        "8": ["###", "#.#", "###", "#.#", "###"],
        "9": ["###", "#.#", "###", "..#", "##."],
        "?": ["###", "..#", ".#.", "...", ".#."],
        "·": ["...", "...", ".#.", "...", "..."],
        ".": ["...", "...", "...", "...", ".#."],
        "-": ["...", "...", "###", "...", "..."],
        ":": ["...", ".#.", "...", ".#.", "..."],
        " ": ["...", "...", "...", "...", "..."],
    ]

    static func glyph(for ch: Character) -> [String]? {
        glyphs[ch]
    }

    static func measureWidth(_ text: String) -> Int {
        var total = 0
        let upper = text.uppercased()
        for (i, ch) in upper.enumerated() {
            let gw = glyphs[ch]?.first?.count ?? 3
            total += gw + (i + 1 < upper.count ? 1 : 0)
        }
        return total
    }
}
