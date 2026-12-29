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
                let deskX = (w >= 195 && cols == 2)
                    ? (c == 0 ? 35 : 115)
                    : (hSpacing + c * (deskW + hSpacing))
                let bayTop = windowBottom + vGap + r * (bayH + vGap)
                let deskY = bayTop + 25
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
    public let chibiPack: ChibiCharacterPack?
    public let modularPack: ModularPartPack?
    public let extraShowcaseDLCs: [ChibiCharacterData]
    public var enabledDLCIds: Set<String> = ["deepseek"]
    public var allowDLCForUnmatched: Bool = false
    /// Optional protagonist DLC pinned directly onto Desk 0 (highest-priority seat).
    public var pinnedDLCId: String?
    /// Optional ambient room mood (`auto` follows local clock hour).
    public var ambientMode: AmbientTimeMode = .auto
    /// Optional debug override forcing a specific ambient phase for deterministic captures.
    public var ambientPhaseOverride: AmbientTimePhase?
    /// Transient tap-to-interact moods keyed by agent ID.
    public var activeInteractions: [UInt64: OfficeInteractionKind] = [:]
    /// Optional per-agent overrides ready for future custom character creator ("捏人").
    public var customModularRecipes: [UInt64: ModularCharacterRecipe] = [:]
    /// Optional per-agent appearance seeds (bumped after an agent expires and returns fresh).
    public var seedOverrides: [UInt64: UInt64] = [:]
    /// Optional combined roster (active + resting) so office desks and Lounge thumbnails share ONE consistent assignment.
    public var assignmentRoster: [AgentSnapshot]?
    public var metrics = RenderMetrics()

    private var cachedBgKey: String?
    private var cachedBgPixels: [RGBA8] = []
    private var decodedSpriteCache: [String: DecodedSprite] = [:]
    private var decodedChibiCache: [String: DecodedSprite] = [:]
    private var workingPixels: [RGBA8] = []
    private var lastFrameW = 0
    private var lastFrameH = 0

    private struct DecodedSprite {
        let w: Int
        let h: Int
        let pixels: [RGBA8]
        let marks: [String: [Int]]
    }

    public init(
        pack: PixtuoidSpritePack,
        chibiPack: ChibiCharacterPack? = nil,
        modularPack: ModularPartPack? = nil,
        extraShowcaseDLCs: [ChibiCharacterData] = []
    ) {
        self.pack = pack
        self.chibiPack = chibiPack
        self.modularPack = modularPack
        self.extraShowcaseDLCs = extraShowcaseDLCs
    }

    public func resetMetrics() {
        metrics = RenderMetrics()
    }

    public func invalidateCache() {
        cachedBgKey = nil
        decodedSpriteCache.removeAll(keepingCapacity: true)
        decodedChibiCache.removeAll(keepingCapacity: true)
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

        let ambientPhase = ambientPhaseOverride ?? AmbientTimePhase.resolve(mode: ambientMode)
        let bgKey = "\(w)x\(h)|p\(pageIndex)|rows\(layout.rows)|amb:\(ambientPhase.rawValue)"
        var pixelsWrittenThisFrame: Int64 = 0
        var spritesThisFrame = 0

        if mode == .v0NaiveBaseline || cachedBgKey != bgKey || cachedBgPixels.count != pixelCount {
            var bg = Array(repeating: PixtuoidTheme.bgFallback, count: pixelCount)
            spritesThisFrame += bakeStaticRoom(into: &bg, layout: layout, pageIndex: pageIndex, ambientPhase: ambientPhase)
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
        // When `assignmentRoster` is provided (active + lounge), resolve ONCE on the shared roster
        // so resting agents and active desks never collide or swap faces across transitions.
        let rosterForAssignment = assignmentRoster ?? summary.agents
        let assignedRoster = ChibiCharacterPack.assignAvatars(
            for: rosterForAssignment,
            baseCharacters: chibiPack?.baseCharacters ?? [],
            dlcCharacters: chibiPack?.dlcCharacters ?? [],
            enabledDLCIds: enabledDLCIds,
            allowDLCForUnmatched: allowDLCForUnmatched,
            extraDLCs: extraShowcaseDLCs,
            modularPack: modularPack,
            customRecipes: customModularRecipes,
            seedOverrides: seedOverrides,
            pinnedDLCId: pinnedDLCId
        )
        var assignedById: [UInt64: AssignedAvatar] = [:]
        for (idx, a) in rosterForAssignment.enumerated() where idx < assignedRoster.count {
            if let av = assignedRoster[idx] {
                assignedById[a.id] = av
            }
        }
        let assignedAvatars: [AssignedAvatar?] = summary.agents.map { assignedById[$0.id] }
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
            let assignedAvatar = agentIdx < assignedAvatars.count ? assignedAvatars[agentIdx] : nil

            // Ground shadow beneath bay + cozy warm/amber desk lamp glow pool
            fillRect(&workingPixels, w: w, h: h, x: slot.deskOriginX + 1, y: slot.deskOriginY + 26, rw: 54, rh: 5, color: PixtuoidTheme.shadow)
            if isAlert {
                let pulse: UInt8 = (tick % 2 == 0) ? 58 : 40
                drawSoftGlow(&workingPixels, w: w, h: h, cx: slot.deskOriginX + 28, cy: slot.deskOriginY - 2, radius: 27, color: PixtuoidTheme.lampGlowAlert, maxAlpha: pulse)
            } else if isTyping {
                let pulse: UInt8 = (tick % 2 == 0) ? 54 : 38
                let glowColor = (assignedAvatar?.isDLC == true) ? RGBA8(hex: 0x82b2ff) : PixtuoidTheme.lampGlowWarm
                drawSoftGlow(&workingPixels, w: w, h: h, cx: slot.deskOriginX + 28, cy: slot.deskOriginY - 2, radius: 26, color: glowColor, maxAlpha: pulse)
            } else {
                drawSoftGlow(&workingPixels, w: w, h: h, cx: slot.deskOriginX + 14, cy: slot.deskOriginY + 6, radius: 16, color: PixtuoidTheme.lampGlowCool, maxAlpha: 8)
            }

            let interaction = activeInteractions[agent.id]
            if let avatar = assignedAvatar {
                let stateKey: String
                if let interaction {
                    stateKey = (interaction == .sleepy) ? "idle" : "waiting"
                } else {
                    stateKey = isAlert ? "waiting" : (isTyping ? "working" : "idle")
                }
                let bobY: Int = (interaction != nil) ? -2 : ((isTyping && tick % 2 == 1) ? 1 : 0)
                switch avatar {
                case .modular(let recipe):
                    if let modPack = modularPack,
                       let decoded = decodedModular(recipe, pack: modPack, stateKey: stateKey, dimIdle: isSleeping, mode: mode) {
                        let sx = slot.deskOriginX + 28 - modPack.canvas.eyeCenterX
                        let sy = (slot.deskOriginY + 2) - modPack.canvas.chinY + bobY
                        blitDecoded(decoded, into: &workingPixels, w: w, h: h, x: sx, y: sy)
                        spritesThisFrame += 1
                    }
                case .dlc(let chibi), .legacyBase(let chibi):
                    // Fixed DLC or legacy base fallback.
                    let seedId = seedOverrides[agent.id] ?? agent.id
                    let look = ChibiLook.resolve(for: seedId, character: chibi)
                    if let decoded = decodedChibi(chibi, look: look, stateKey: stateKey, dimIdle: isSleeping, mode: mode) {
                        let sx = slot.deskOriginX + 28 - chibi.eyeCenterX
                        let sy = (slot.deskOriginY + 2) - chibi.chinY + bobY
                        blitDecoded(decoded, into: &workingPixels, w: w, h: h, x: sx, y: sy)
                        spritesThisFrame += 1
                    }
                }
            } else {
                // Deterministic legacy Pixtuoid fallback when chibi pack is absent.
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
            }

            // Desk (monitor back turns to viewer; LED strip sits STRICTLY inside bezel & BEHIND paper stack!)
            if let desk = decodedSprite("desk@4x", lookKey: "static", overrides: [:], mode: mode) {
                blitDecoded(desk, into: &workingPixels, w: w, h: h, x: slot.deskOriginX, y: slot.deskOriginY, dimIdle: isSleeping)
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
                    blitDecoded(cup, into: &workingPixels, w: w, h: h, x: slot.deskOriginX + cupMark[0] - 4, y: slot.deskOriginY + cupMark[1] - 4, dimIdle: isSleeping)
                    spritesThisFrame += 1
                }

                // Scaled token stack at @mark tower (dimmed when idle so paper never outshines faces!)
                if agent.tokens > 8_000, let towerMark = desk.marks["tower"] {
                    if agent.tokens < 30_000, let sheet = decodedSprite("token_sheet@4x", lookKey: "static", overrides: [:], mode: mode) {
                        blitDecoded(sheet, into: &workingPixels, w: w, h: h, x: slot.deskOriginX + towerMark[0] - 6, y: slot.deskOriginY + towerMark[1] - 2, dimIdle: isSleeping)
                        spritesThisFrame += 1
                    } else {
                        let frameIdx = agent.tokens > 250_000 ? 2 : (agent.tokens > 90_000 ? 1 : 0)
                        if let tower = decodedSprite("token_tower@4x", frameIndex: frameIdx, lookKey: "static", overrides: [:], mode: mode) {
                            blitDecoded(tower, into: &workingPixels, w: w, h: h, x: slot.deskOriginX + towerMark[0] - 6, y: slot.deskOriginY + towerMark[1] - tower.h + 4, dimIdle: isSleeping)
                            spritesThisFrame += 1
                        }
                    }
                }
            }

            // Overhead state/interaction bubble placed beside head so face & eyes are NEVER blocked!
            if let interaction {
                drawInteractionBubble(interaction, into: &workingPixels, w: w, h: h, cx: slot.deskOriginX + 49, topY: slot.originY - 1)
            } else if isAlert {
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
                    accent: isSleeping ? RGBA8(hex: 0x5c627a) : PixtuoidTheme.sourceHue(agent.sourcePrefix),
                    border: borderColor,
                    textColor: labelColor,
                    into: &workingPixels,
                    w: w,
                    h: h,
                    centerX: slot.deskOriginX + 28,
                    topY: slot.deskOriginY + 17
                )
            }

            pixelsWrittenThisFrame += Int64(slot.width * slot.height)
        }

        // Office cat: grounded safely inside bottom-right floor corner on wide watches (no window-sill hair collisions on 40/42mm!)
        if w >= 195 {
            let catKey = summary.runningCount > 0 ? ((tick % 2 == 0) ? "cat_sit_0@4x" : "cat_sit_1@4x") : ((tick % 4 < 2) ? "cat_sleep_0@4x" : "cat_sleep_1@4x")
            if let cat = decodedSprite(catKey, lookKey: "static", overrides: [:], mode: mode) {
                let catX = w - cat.w - 8
                let catY = h - cat.h - 24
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

    private func ambientPalette(for phase: AmbientTimePhase) -> (
        skyA: RGBA8, skyMid: RGBA8, skyB: RGBA8,
        showStars: Bool, starAlpha: UInt8,
        bDark: RGBA8, bLight: RGBA8, windowDensityMod: Int,
        floorBase: RGBA8, floorAlt: RGBA8, spillRGB: (UInt8, UInt8, UInt8), spillAlpha: Int
    ) {
        switch phase {
        case .morning:
            return (
                RGBA8(hex: 0x2b365a), RGBA8(hex: 0x565a86), RGBA8(hex: 0x9b7e8d),
                false, 0,
                RGBA8(hex: 0x23263d), RGBA8(hex: 0x353957), 6,
                RGBA8(hex: 0x323549), RGBA8(hex: 0x383c52), (175, 148, 170), 20
            )
        case .day:
            return (
                RGBA8(hex: 0x2d4e78), RGBA8(hex: 0x4b749f), RGBA8(hex: 0x769ec2),
                false, 0,
                RGBA8(hex: 0x223044), RGBA8(hex: 0x32455f), 8,
                RGBA8(hex: 0x313647), RGBA8(hex: 0x363d50), (120, 162, 208), 22
            )
        case .dusk:
            return (
                PixtuoidTheme.nightSkyA, PixtuoidTheme.nightSkyMid, PixtuoidTheme.nightSkyB,
                true, 150,
                PixtuoidTheme.buildingDark, PixtuoidTheme.buildingLight, 5,
                PixtuoidTheme.floorBase, PixtuoidTheme.floorAlt, (120, 102, 175), 18
            )
        case .night:
            return (
                RGBA8(hex: 0x090b17), RGBA8(hex: 0x11162b), RGBA8(hex: 0x1c213d),
                true, 210,
                RGBA8(hex: 0x0c0e18), RGBA8(hex: 0x16192a), 4,
                RGBA8(hex: 0x232634), RGBA8(hex: 0x272b3a), (92, 112, 168), 14
            )
        }
    }

    private func bakeStaticRoom(into pixels: inout [RGBA8], layout: OfficeLayout, pageIndex: Int, ambientPhase: AmbientTimePhase) -> Int {
        let w = layout.canvasWidth
        let h = layout.canvasHeight
        let winH = layout.windowBottomY - 6
        let amb = ambientPalette(for: ambientPhase)
        var sprites = 0

        // 1. Time-of-day sky gradient (morning/day/dusk/night) — top-right stays darkened by scrim for watchOS clock!
        for y in 0..<max(1, winH) {
            let t = Double(y) / Double(max(1, winH - 1))
            let c0: RGBA8
            let c1: RGBA8
            let localT: Double
            if t < 0.55 {
                c0 = amb.skyA
                c1 = amb.skyMid
                localT = t / 0.55
            } else {
                c0 = amb.skyMid
                c1 = amb.skyB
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

        // Subtle star specks in dusk/night window sky (keep top-right clean for watchOS clock)
        if amb.showStars {
            let stars: [(Int, Int)] = [(16, 4), (32, 8), (54, 5), (72, 9), (118, 6)]
            for (sx, sy) in stars where sx < w - 76 && sy < winH - 8 {
                setPixel(&pixels, w: w, h: h, x: sx, y: sy, color: RGBA8(hex: 0xdce4ff, a: amb.starAlpha))
            }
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
            let bodyColor = lit ? amb.bLight : amb.bDark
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
                    if !inClockZone && (seed % amb.windowDensityMod < 2) {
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
            let scrimMax = (ambientPhase == .day || ambientPhase == .morning) ? 148.0 : 110.0
            let a = UInt8((scrimMax * t).rounded())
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
                let base = ((tx + ty) % 2 == 0) ? amb.floorBase : amb.floorAlt
                pixels[rowStart + x] = (hval & 0xFF) < 5 ? PixtuoidTheme.floorSpeck : base
            }
        }

        // Gentle soft window light spill along top floor baseboard
        for dy in 0..<24 {
            let a = UInt8(max(0, amb.spillAlpha - (dy * amb.spillAlpha) / 24))
            guard a > 0 else { break }
            fillRect(&pixels, w: w, h: h, x: 0, y: layout.windowBottomY + dy, rw: w, rh: 1, color: RGBA8(r: amb.spillRGB.0, g: amb.spillRGB.1, b: amb.spillRGB.2, a: a))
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
                let fx = 6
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

    private func drawInteractionBubble(_ kind: OfficeInteractionKind, into pixels: inout [RGBA8], w: Int, h: Int, cx: Int, topY: Int) {
        let pattern: [String]
        let fill: RGBA8
        switch kind {
        case .happy:
            pattern = [
                ".##.##.",
                "#######",
                ".#####.",
                "..###..",
                "...#...",
            ]
            fill = RGBA8(hex: 0xff6b93)
        case .shy:
            pattern = [
                "...#...",
                "..###..",
                ".#####.",
                "..###..",
                "...#...",
            ]
            fill = RGBA8(hex: 0xffd166)
        case .sleepy:
            drawPixelText("Z", into: &pixels, w: w, h: h, x: cx - 2, y: topY, color: PixtuoidTheme.sleepZ)
            return
        }
        let x0 = cx - 3
        let y0 = max(1, topY)
        let outline = RGBA8(hex: 0x1a1726)
        for (ry, row) in pattern.enumerated() {
            for (rx, ch) in row.enumerated() where ch == "#" {
                for (dx, dy) in [(-1, 0), (1, 0), (0, -1), (0, 1)] {
                    setPixel(&pixels, w: w, h: h, x: x0 + rx + dx, y: y0 + ry + dy, color: outline)
                }
            }
        }
        for (ry, row) in pattern.enumerated() {
            for (rx, ch) in row.enumerated() where ch == "#" {
                setPixel(&pixels, w: w, h: h, x: x0 + rx, y: y0 + ry, color: fill)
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
        // Crisp dark `!` glyph matching HUD alert triangle
        let ink = RGBA8(hex: 0x1a1400)
        fillRect(&pixels, w: w, h: h, x: cx - 1, y: by + 2, rw: 2, rh: 4, color: ink)
        fillRect(&pixels, w: w, h: h, x: cx - 1, y: by + 7, rw: 2, rh: 2, color: ink)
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
        let boxW = 50 // Strictly equal width across all 3 rows in CoreGraphics previews/fallbacks.
        let boxH = 9
        let bx = max(2, min(w - boxW - 2, centerX - boxW / 2))
        let by = max(1, min(h - 21 - boxH, topY))
        // 1px state border + dark gap + independent 2px provider stripe (never merges or hides provider color!)
        fillRect(&pixels, w: w, h: h, x: bx - 1, y: by - 1, rw: boxW + 2, rh: boxH + 2, color: border)
        fillRect(&pixels, w: w, h: h, x: bx, y: by, rw: boxW, rh: boxH, color: RGBA8(hex: 0x10121c, a: 242))
        fillRect(&pixels, w: w, h: h, x: bx + 1, y: by + 1, rw: 2, rh: boxH - 2, color: accent)
        let textX = bx + 4 + max(0, (boxW - 6 - textW) / 2)
        drawPixelText(title, into: &pixels, w: w, h: h, x: textX, y: by + 2, color: textColor)
    }

    private func shortWatchLabel(_ agent: AgentSnapshot) -> String {
        let raw = (agent.cwdBasename?.isEmpty == false ? agent.cwdBasename! : String(format: "%04x", agent.id & 0xFFFF)).uppercased()
        let clipped = String(raw.prefix(6))
        return "\(agent.sourcePrefix.uppercased())·\(clipped)"
    }

    /// Renders a crisp portrait CGImage matching the exact character assigned to `agent` inside `agents`
    /// (used by the Lounge list so resting agents keep their exact modular/DLC appearance).
    public func renderAvatarThumbnail(for agent: AgentSnapshot, in agents: [AgentSnapshot]) -> CGImage? {
        let assigned = ChibiCharacterPack.assignAvatars(
            for: agents,
            baseCharacters: chibiPack?.baseCharacters ?? [],
            dlcCharacters: chibiPack?.dlcCharacters ?? [],
            enabledDLCIds: enabledDLCIds,
            allowDLCForUnmatched: allowDLCForUnmatched,
            extraDLCs: extraShowcaseDLCs,
            modularPack: modularPack,
            customRecipes: customModularRecipes,
            seedOverrides: seedOverrides
        )
        guard let idx = agents.firstIndex(where: { $0.id == agent.id }),
              let avatar = assigned[idx] else {
            return nil
        }
        let sprite: DecodedSprite?
        switch avatar {
        case .modular(let recipe):
            guard let modPack = modularPack else { return nil }
            sprite = decodedModular(recipe, pack: modPack, stateKey: "idle", dimIdle: false, mode: .v1Optimized)
        case .dlc(let chibi), .legacyBase(let chibi):
            let seedId = seedOverrides[agent.id] ?? agent.id
            let look = ChibiLook.resolve(for: seedId, character: chibi)
            sprite = decodedChibi(chibi, look: look, stateKey: "idle", dimIdle: false, mode: .v1Optimized)
        }
        guard let sp = sprite else { return nil }
        var copy = sp.pixels
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        return copy.withUnsafeMutableBytes { raw -> CGImage? in
            guard let ptr = raw.baseAddress,
                  let ctx = CGContext(
                      data: ptr,
                      width: sp.w,
                      height: sp.h,
                      bitsPerComponent: 8,
                      bytesPerRow: sp.w * 4,
                      space: colorSpace,
                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
                  ) else { return nil }
            return ctx.makeImage()
        }
    }

    private func decodedModular(
        _ rawRecipe: ModularCharacterRecipe,
        pack: ModularPartPack,
        stateKey: String,
        dimIdle: Bool,
        mode: RenderPowerMode
    ) -> DecodedSprite? {
        let recipe = rawRecipe.normalized(using: pack)
        let cacheKey = "mod|\(recipe.cacheKey)|\(stateKey)|\(dimIdle ? 1 : 0)"
        if mode == .v1Optimized, let cached = decodedChibiCache[cacheKey] {
            return cached
        }
        let w = pack.canvas.w
        let h = pack.canvas.h
        var buf = Array(repeating: RGBA8.clear, count: w * h)
        let colors = pack.tokenColors(for: recipe)

        func blitPart(_ slot: ModularSlot, id: String) {
            guard let part = pack.part(in: slot, id: id) else { return }
            for (dy, row) in part.rows.enumerated() {
                let py = part.y + dy
                guard py >= 0 && py < h else { continue }
                var px = part.x
                for ch in row {
                    if ch != ".", px >= 0, px < w, let col = colors[ch] {
                        buf[py * w + px] = col
                    }
                    px += 1
                }
            }
        }

        blitPart(.backHair, id: recipe.backHairId)
        blitPart(.body, id: pack.validPartId(in: .body, preferred: "round"))
        blitPart(.outfit, id: recipe.outfitId)
        blitPart(.blush, id: recipe.blushId)

        // Eyes sit safely inside the canonical 5x5 glasses interior across all 3 states.
        let eyeCol = colors["d"] ?? RGBA8(hex: 0x1a1626)
        let hiCol = colors["e"] ?? RGBA8(hex: 0xf8f4ee)
        let lx = pack.canvas.eyeLeftX
        let rx = pack.canvas.eyeRightX
        let baseY = pack.canvas.eyeCenterY
        let ey = baseY + (stateKey == "waiting" ? -1 : 0)

        func setPx(_ x: Int, _ y: Int, _ color: RGBA8) {
            guard x >= 0, x < w, y >= 0, y < h else { return }
            buf[y * w + x] = color
        }

        if stateKey == "idle" {
            for dx in -1...1 {
                setPx(lx + dx, baseY, eyeCol)
                setPx(rx + dx, baseY, eyeCol)
            }
        } else {
            switch recipe.eyeStyle {
            case .dot:
                for dy in -1...1 {
                    setPx(lx, ey + dy, eyeCol)
                    setPx(rx, ey + dy, eyeCol)
                }
            case .round:
                for bx in [lx, rx - 1] {
                    for dy in -1...1 {
                        setPx(bx, ey + dy, eyeCol)
                        setPx(bx + 1, ey + dy, eyeCol)
                    }
                    setPx(bx, ey - 1, hiCol)
                }
            case .sleepy:
                for bx in [lx, rx] {
                    for dx in -1...1 { setPx(bx + dx, ey, eyeCol) }
                    setPx(bx, ey + 1, eyeCol)
                }
            case .smile:
                for bx in [lx, rx] {
                    setPx(bx - 1, ey + 1, eyeCol)
                    setPx(bx, ey, eyeCol)
                    setPx(bx + 1, ey + 1, eyeCol)
                }
            case .determined:
                for bx in [lx, rx - 1] {
                    setPx(bx, ey, eyeCol)
                    setPx(bx + 1, ey, eyeCol)
                    setPx(bx, ey + 1, eyeCol)
                    setPx(bx + 1, ey + 1, eyeCol)
                }
                for bx in [lx, rx] {
                    for dx in -1...1 { setPx(bx + dx, ey - 1, eyeCol) }
                }
                setPx(lx, ey, hiCol)
                setPx(rx, ey, hiCol)
            }
        }

        blitPart(.frontHair, id: recipe.frontHairId)
        blitPart(.eyewear, id: recipe.eyewearId)
        blitPart(.hairAccessory, id: recipe.hairAccessoryId)
        blitPart(.headgear, id: recipe.headgearId)

        if dimIdle {
            for i in 0..<buf.count where buf[i].a == 255 {
                let c = buf[i]
                buf[i] = RGBA8(
                    r: UInt8(Int((Double(c.r) * 0.72 + 30.0 * 0.28).rounded())),
                    g: UInt8(Int((Double(c.g) * 0.72 + 32.0 * 0.28).rounded())),
                    b: UInt8(Int((Double(c.b) * 0.72 + 48.0 * 0.28).rounded())),
                    a: 255
                )
            }
        }
        let sprite = DecodedSprite(w: w, h: h, pixels: buf, marks: [:])
        if mode == .v1Optimized {
            if decodedChibiCache.count >= 96 {
                decodedChibiCache.removeAll(keepingCapacity: true)
            }
            decodedChibiCache[cacheKey] = sprite
        }
        return sprite
    }

    private func decodedChibi(
        _ chibi: ChibiCharacterData,
        look: ChibiLook,
        stateKey: String,
        dimIdle: Bool,
        mode: RenderPowerMode
    ) -> DecodedSprite? {
        let cacheKey = "\(chibi.id)|\(look.cacheKey)|\(stateKey)|\(dimIdle ? 1 : 0)"
        if mode == .v1Optimized, let cached = decodedChibiCache[cacheKey] {
            return cached
        }
        var pal: [Character: RGBA8] = [:]
        for (k, v) in chibi.palette {
            if let ch = k.first {
                pal[ch] = RGBA8.parse(hex: v)
            }
        }
        // Apply modular hair/sweater/skin recolors ONLY via explicit roleTokens (preserves outlines, glasses, hairpin, and DLC!).
        if !chibi.isDLC, let roles = chibi.roleTokens {
            let ramp = ChibiPalettePresets.hairRamps[look.hairIndex]
            for s in roles.hairDark { if let c = s.first { pal[c] = ramp.0 } }
            for s in roles.hairMid { if let c = s.first { pal[c] = ramp.1 } }
            for s in roles.hairHi { if let c = s.first { pal[c] = ramp.2 } }
            let sw = ChibiPalettePresets.sweaters[look.sweaterIndex]
            for s in roles.sweater { if let c = s.first { pal[c] = sw } }
            let sk = ChibiPalettePresets.skins[look.skinIndex]
            for s in roles.skin { if let c = s.first { pal[c] = sk } }
        }

        let w = chibi.w
        let h = chibi.h
        var buf = [RGBA8]()
        buf.reserveCapacity(w * h)
        for row in chibi.rows {
            for ch in row {
                buf.append(ch == "." ? .clear : (pal[ch] ?? .clear))
            }
        }

        let eyeToken = chibi.eyeToken.first ?? "O"
        let outline = pal[eyeToken] ?? RGBA8(hex: 0x1a1626)
        let leftEyeCol = chibi.leftEyeHex.map { RGBA8.parse(hex: $0) } ?? outline
        let rightEyeCol = chibi.rightEyeHex.map { RGBA8.parse(hex: $0) } ?? outline
        let eyeCoords = resolveEyeCoords(for: chibi, style: look.eyeStyle, stateKey: stateKey)
        for (ex, ey) in eyeCoords where ex >= 0 && ex < w && ey >= 0 && ey < h {
            if stateKey == "idle" {
                buf[ey * w + ex] = outline
            } else {
                buf[ey * w + ex] = (ex < chibi.eyeCenterX) ? leftEyeCol : rightEyeCol
            }
        }

        // Swappable headphone accessory layer (studio or cat-ears), independent of hair color!
        if !chibi.isDLC, look.headgear != .none, let anchor = chibi.headgear, anchor.enabled {
            let gPal = ChibiPalettePresets.gearPalettes[look.gearPaletteIndex]
            drawHeadgear(
                into: &buf,
                w: w,
                h: h,
                style: look.headgear,
                anchor: anchor,
                eyeCenterX: chibi.eyeCenterX,
                outline: outline,
                gearDark: gPal.0,
                gearMid: gPal.1,
                gearHi: gPal.2
            )
        }

        if dimIdle {
            for i in 0..<buf.count where buf[i].a == 255 {
                let c = buf[i]
                buf[i] = RGBA8(
                    r: UInt8(Int((Double(c.r) * 0.72 + 30.0 * 0.28).rounded())),
                    g: UInt8(Int((Double(c.g) * 0.72 + 32.0 * 0.28).rounded())),
                    b: UInt8(Int((Double(c.b) * 0.72 + 48.0 * 0.28).rounded())),
                    a: 255
                )
            }
        }
        let sprite = DecodedSprite(w: w, h: h, pixels: buf, marks: [:])
        if mode == .v1Optimized {
            if decodedChibiCache.count >= 96 {
                decodedChibiCache.removeAll(keepingCapacity: true)
            }
            decodedChibiCache[cacheKey] = sprite
        }
        return sprite
    }

    private func resolveEyeCoords(
        for chibi: ChibiCharacterData,
        style: ChibiEyeStyle,
        stateKey: String
    ) -> [(Int, Int)] {
        if stateKey == "idle" {
            return chibi.idleEyes.compactMap { $0.count == 2 ? ($0[0], $0[1]) : nil }
        }
        if chibi.isDLC || chibi.id == "glasses" || style == .dot {
            let base = (stateKey == "waiting") ? chibi.waitingEyes : chibi.workingEyes
            return base.compactMap { $0.count == 2 ? ($0[0], $0[1]) : nil }
        }
        let xs = chibi.workingEyes.compactMap { $0.count == 2 ? $0[0] : nil }.sorted()
        let ys = chibi.workingEyes.compactMap { $0.count == 2 ? $0[1] : nil }.sorted()
        guard let lx = xs.first, let rx = xs.last, ys.count >= 3 else {
            return chibi.workingEyes.compactMap { $0.count == 2 ? ($0[0], $0[1]) : nil }
        }
        let cy = ys[ys.count / 2]
        let dy = (stateKey == "waiting") ? -1 : 0
        switch style {
        case .dot:
            return [(lx, cy - 1 + dy), (lx, cy + dy), (lx, cy + 1 + dy),
                    (rx, cy - 1 + dy), (rx, cy + dy), (rx, cy + 1 + dy)]
        case .round:
            return [(lx, cy + dy), (lx + 1, cy + dy), (lx, cy + 1 + dy), (lx + 1, cy + 1 + dy),
                    (rx - 1, cy + dy), (rx, cy + dy), (rx - 1, cy + 1 + dy), (rx, cy + 1 + dy)]
        case .sleepy:
            return [(lx - 1, cy + dy), (lx, cy + dy), (lx + 1, cy + dy), (lx, cy + 1 + dy),
                    (rx - 1, cy + dy), (rx, cy + dy), (rx + 1, cy + dy), (rx, cy + 1 + dy)]
        case .smile:
            return [(lx - 1, cy + 1 + dy), (lx, cy + dy), (lx + 1, cy + 1 + dy),
                    (rx - 1, cy + 1 + dy), (rx, cy + dy), (rx + 1, cy + 1 + dy)]
        }
    }

    private func drawHeadgear(
        into buf: inout [RGBA8],
        w: Int,
        h: Int,
        style: ChibiHeadgearStyle,
        anchor: ChibiHeadgearAnchor,
        eyeCenterX: Int,
        outline: RGBA8,
        gearDark: RGBA8,
        gearMid: RGBA8,
        gearHi: RGBA8
    ) {
        func put(_ x: Int, _ y: Int, _ col: RGBA8) {
            guard x >= 0, x < w, y >= 0, y < h else { return }
            buf[y * w + x] = col
        }
        let lx = anchor.leftX
        let rx = anchor.rightX
        let archY = anchor.archY
        guard lx >= 0, rx < w, lx < rx, archY >= 0, archY < h, anchor.earY >= 0, anchor.earY < h else {
            return
        }
        let cupY0 = anchor.earY - 3
        let cupY1 = anchor.earY + 3
        let halfSpan = max(1.0, Double(rx - lx) * 0.5)

        var pts: [(Int, Int)] = []
        var ptMap: [Int: Int] = [:]
        for x in lx...rx {
            let nx = abs(Double(x - eyeCenterX)) / halfSpan
            let y = Int((Double(archY) + pow(nx, 2.6) * Double(cupY0 - archY)).rounded())
            pts.append((x, y))
            ptMap[x] = y
        }

        // Packed key for 2px-thick continuous headband arch (zero dotted gaps).
        var band = Set<Int>()
        func addBand(_ x: Int, _ y: Int) { band.insert(y * 1024 + x) }
        func inBand(_ x: Int, _ y: Int) -> Bool { band.contains(y * 1024 + x) }
        for i in 0..<pts.count {
            let (x, y) = pts[i]
            addBand(x, y)
            addBand(x, y + 1)
            if i > 0 {
                let py = pts[i - 1].1
                let lo = min(y, py)
                let hi = max(y, py)
                for yy in lo...hi {
                    addBand(x, yy)
                    if x > lx { addBand(x - 1, yy) }
                }
            }
        }
        for key in band {
            let bx = key % 1024
            let by = key / 1024
            for (dx, dy) in [(-1, 0), (1, 0), (0, -1), (0, 1)] where !inBand(bx + dx, by + dy) {
                put(bx + dx, by + dy, outline)
            }
        }
        for key in band {
            let bx = key % 1024
            let by = key / 1024
            let col: RGBA8
            if abs(bx - eyeCenterX) <= 5 && by == archY {
                col = gearHi
            } else if !inBand(bx, by - 1) {
                col = gearMid
            } else {
                col = gearDark
            }
            put(bx, by, col)
        }

        // Solid triangular cat ears perched flush onto headband shoulders.
        if style == .catEars {
            let offset = max(5, (rx - lx) / 2 - 6)
            let earShape: [(Int, Int)] = [(0, 3), (-1, 2), (-2, 2), (-3, 1), (-4, 0)]
            for bx in [eyeCenterX - offset, eyeCenterX + offset] {
                let by = ptMap[bx] ?? archY
                for (dy, half) in earShape {
                    let y = by + dy
                    for dx in (-half)...half {
                        let x = bx + dx
                        if dy == -4 || abs(dx) == half {
                            put(x, y, outline)
                        } else if (dy == -2 || dy == -1) && abs(dx) < half {
                            put(x, y, (dx == 0 || dy == -1) ? gearHi : gearMid)
                        } else {
                            put(x, y, gearMid)
                        }
                    }
                }
            }
        }

        // Rounded outer studio earcups.
        let cups: [(Bool, Int)] = [(false, max(0, lx - 2)), (true, min(w - 4, rx - 1))]
        for (isRight, ex0) in cups {
            for y in (cupY0 - 1)...(cupY1 + 1) {
                for x in ex0...(ex0 + 3) {
                    let corner = (y == cupY0 - 1 || y == cupY1 + 1) && (x == ex0 || x == ex0 + 3)
                    if corner { continue }
                    let edge = (y == cupY0 - 1 || y == cupY1 + 1 || x == ex0 || x == ex0 + 3)
                    if edge {
                        put(x, y, outline)
                    } else if y == cupY0 {
                        put(x, y, gearHi)
                    } else {
                        put(x, y, ((x == ex0 + 1) != isRight) ? gearMid : gearDark)
                    }
                }
            }
        }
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
        y: Int,
        dimIdle: Bool = false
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
                var c = sprite.pixels[srcRow + (px - x)]
                if c.a == 0 { continue }
                if dimIdle {
                    c = RGBA8(
                        r: UInt8(Int((Double(c.r) * 0.62 + 28.0 * 0.38).rounded())),
                        g: UInt8(Int((Double(c.g) * 0.62 + 30.0 * 0.38).rounded())),
                        b: UInt8(Int((Double(c.b) * 0.62 + 46.0 * 0.38).rounded())),
                        a: c.a
                    )
                }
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

    /// Renders one crisp standalone Chibi sprite to CGImage (used by Cover Flow showcase).
    public static func renderStandaloneChibi(
        _ chibi: ChibiCharacterData,
        stateKey: String = "working",
        dimIdle: Bool = false
    ) -> CGImage? {
        guard chibi.isValidGrid else { return nil }
        var pal: [Character: RGBA8] = [:]
        for (k, v) in chibi.palette {
            if let ch = k.first { pal[ch] = RGBA8.parse(hex: v) }
        }
        let w = chibi.w
        let h = chibi.h
        var pixels = [RGBA8]()
        pixels.reserveCapacity(w * h)
        for row in chibi.rows {
            for ch in row {
                pixels.append(ch == "." ? .clear : (pal[ch] ?? .clear))
            }
        }
        guard pixels.count == w * h else { return nil }
        let eyeToken = chibi.eyeToken.first ?? "O"
        let outline = pal[eyeToken] ?? RGBA8(hex: 0x1a1626)
        let leftEyeCol = chibi.leftEyeHex.map { RGBA8.parse(hex: $0) } ?? outline
        let rightEyeCol = chibi.rightEyeHex.map { RGBA8.parse(hex: $0) } ?? outline
        let rawEyes: [[Int]]
        switch stateKey {
        case "waiting": rawEyes = chibi.waitingEyes
        case "idle": rawEyes = chibi.idleEyes
        default: rawEyes = chibi.workingEyes
        }
        for pt in rawEyes where pt.count == 2 {
            let ex = pt[0], ey = pt[1]
            if ex >= 0 && ex < w && ey >= 0 && ey < h {
                pixels[ey * w + ex] = (stateKey == "idle") ? outline : ((ex < chibi.eyeCenterX) ? leftEyeCol : rightEyeCol)
            }
        }
        if dimIdle {
            for i in 0..<pixels.count where pixels[i].a == 255 {
                let c = pixels[i]
                pixels[i] = RGBA8(
                    r: UInt8(Int((Double(c.r) * 0.78 + 26.0 * 0.22).rounded())),
                    g: UInt8(Int((Double(c.g) * 0.78 + 24.0 * 0.22).rounded())),
                    b: UInt8(Int((Double(c.b) * 0.78 + 40.0 * 0.22).rounded())),
                    a: 255
                )
            }
        }
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue)
        return pixels.withUnsafeMutableBytes { raw -> CGImage? in
            guard let ctx = CGContext(
                data: raw.baseAddress,
                width: w,
                height: h,
                bitsPerComponent: 8,
                bytesPerRow: w * 4,
                space: colorSpace,
                bitmapInfo: bitmapInfo.rawValue
            ) else { return nil }
            return ctx.makeImage()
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
