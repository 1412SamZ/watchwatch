import CoreGraphics
import SwiftUI
#if os(watchOS)
import WatchKit
#endif
#if canImport(WatchWatchCore)
import WatchWatchCore
#endif

/// Classic iPhone 3GS–inspired Cover Flow figurine showcase for Apple Watch OLED.
/// Designed to run standalone (or via `.fullScreenCover`) so `.verticalPage` dots never overlap
/// side cards and Digital Crown focus stays exclusively on the album stack. Zero networking, 0 FPS idle.
struct FigurineCoverFlowView: View {
    let characters: [ChibiCharacterData]
    var pinnedDLCId: String? = nil
    var hapticsEnabled: Bool = true
    var onTogglePin: ((String) -> Void)? = nil
    var onDismiss: (() -> Void)? = nil

    /// Base/modular original characters NEVER enter the figurine showcase.
    private var dlcCharacters: [ChibiCharacterData] {
        characters.filter { $0.isDLC }
    }

    @State private var crownValue: Double = FigurineCoverFlowView.initialIndexFromArgs()
    @State private var dragOffset: CGFloat = 0
    @State private var statesById: [String: ShowcaseState] = [:]
    @State private var bounceScale: CGFloat = 1.0
    @State private var spriteCache: [String: CGImage] = [:]
    @FocusState private var isCrownFocused: Bool

    enum ShowcaseState: String, CaseIterable {
        case working
        case waiting
        case idle

        var label: String {
            switch self {
            case .working: return "干活"
            case .waiting: return "待处理"
            case .idle: return "打盹"
            }
        }

        var symbol: String {
            switch self {
            case .working: return "circle.fill"
            case .waiting: return "exclamationmark.triangle.fill"
            case .idle: return "moon.zzz.fill"
            }
        }

        /// Calmer, less harsh working emerald aligned with docs/art-rubric.md.
        var accent: Color {
            switch self {
            case .working: return Color(red: 0.30, green: 0.74, blue: 0.44)
            case .waiting: return Color(red: 0.96, green: 0.78, blue: 0.28)
            case .idle: return Color(red: 0.64, green: 0.66, blue: 0.80)
            }
        }

        func next() -> ShowcaseState {
            switch self {
            case .working: return .waiting
            case .waiting: return .idle
            case .idle: return .working
            }
        }
    }

    private static func initialIndexFromArgs() -> Double {
        #if DEBUG
        let args = ProcessInfo.processInfo.arguments
        if let idx = args.firstIndex(of: "-wwCoverIndex"), idx + 1 < args.count,
           let parsed = Double(args[idx + 1]) {
            return max(0, parsed)
        }
        #endif
        return 0
    }

    private static func initialStateArg() -> ShowcaseState? {
        #if DEBUG
        let args = ProcessInfo.processInfo.arguments
        if let idx = args.firstIndex(of: "-wwCoverState"), idx + 1 < args.count {
            return ShowcaseState(rawValue: args[idx + 1])
        }
        #endif
        return nil
    }

    private var clampedCount: Int { dlcCharacters.count }

    private var currentPosition: Double {
        guard clampedCount > 1 else { return 0 }
        let dragged = crownValue - Double(dragOffset / 70.0)
        return max(0, min(Double(clampedCount - 1), dragged))
    }

    private var activeIndex: Int {
        guard clampedCount > 0 else { return 0 }
        return max(0, min(clampedCount - 1, Int(currentPosition.rounded())))
    }

    private func state(for character: ChibiCharacterData) -> ShowcaseState {
        statesById[character.id] ?? .working
    }

    var body: some View {
        GeometryReader { geo in
            let w = geo.size.width
            let h = geo.size.height
            let cardW: CGFloat = min(104, max(94, w * 0.50))
            // Keep >= 106pt card height on 42/46/49mm Watches so all <=50px sprites hold exact 2.0x integer scale.
            let cardH: CGFloat = (h >= 220) ? 106 : min(106, h * 0.43)
            let spriteAreaH: CGFloat = cardH - 6
            let topClearH: CGFloat = (h >= 240) ? 36 : 26
            let reflH: CGFloat = (h >= 240) ? 24 : 18

            ZStack {
                LinearGradient(
                    colors: [
                        Color(red: 0x06 / 255.0, green: 0x06 / 255.0, blue: 0x0d / 255.0),
                        Color(red: 0x17 / 255.0, green: 0x13 / 255.0, blue: 0x26 / 255.0),
                        Color(red: 0x05 / 255.0, green: 0x05 / 255.0, blue: 0x09 / 255.0),
                        Color.black,
                    ],
                    startPoint: .top,
                    endPoint: .bottom
                )
                .ignoresSafeArea()

                if dlcCharacters.isEmpty {
                    Text("未安装 DLC 手办包")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                } else {
                    VStack(spacing: 0) {
                        // Top clearance leaves watchOS native fullScreenCover `×` (left) and clock (right) completely unobstructed.
                        Spacer()
                            .frame(height: topClearH)

                        // Sweeping 3GS Cover Flow stage with true bottom-edge mirror reflections.
                        ZStack {
                            ForEach(visibleRange, id: \.self) { index in
                                coverCard(
                                    for: index,
                                    viewportWidth: w,
                                    cardW: cardW,
                                    cardH: cardH,
                                    spriteAreaH: spriteAreaH,
                                    reflH: reflH
                                )
                            }
                        }
                        .frame(width: w, height: cardH + reflH + 2)
                        // Soft 3GS side-stage fade leaving dark OLED clearance left of the Digital Crown pill.
                        .mask(
                            LinearGradient(
                                stops: [
                                    .init(color: .clear, location: 0.0),
                                    .init(color: .white, location: 0.07),
                                    .init(color: .white, location: 0.87),
                                    .init(color: .clear, location: 0.93),
                                ],
                                startPoint: .leading,
                                endPoint: .trailing
                            )
                        )
                        .contentShape(Rectangle())
                        .simultaneousGesture(
                            DragGesture(minimumDistance: 16)
                                .onChanged { value in
                                    dragOffset = value.translation.width
                                }
                                .onEnded { value in
                                    // Snap cleanly from dragged `currentPosition` so multi-card flicks never rebound back.
                                    let velocityBoost = (value.predictedEndTranslation.width - value.translation.width) / 140.0
                                    let targetRaw = currentPosition - Double(velocityBoost)
                                    let target = max(0, min(Double(max(0, clampedCount - 1)), targetRaw.rounded()))
                                    withAnimation(.spring(response: 0.32, dampingFraction: 0.82)) {
                                        crownValue = target
                                        dragOffset = 0
                                    }
                                }
                        )

                        Spacer(minLength: 2)

                        // Classic iPod / iPhone 3GS metadata stack.
                        let current = dlcCharacters[activeIndex]
                        let curState = state(for: current)
                        VStack(spacing: 1) {
                            Text(current.resolvedTitle)
                                .font(.system(size: 13, weight: .bold))
                                .foregroundStyle(.white)
                                .lineLimit(1)
                            Text(current.tagline ?? "DLC 专属手办")
                                .font(.system(size: 10, weight: .medium))
                                .foregroundStyle(Color(red: 0.72, green: 0.70, blue: 0.85))
                                .lineLimit(1)
                        }
                        .padding(.horizontal, 12)

                        // Generous invisible touch target (>= 30pt tall) around compact state & pin capsules.
                        HStack(spacing: 6) {
                            Button {
                                cycleState(for: current)
                            } label: {
                                HStack(spacing: 3) {
                                    Image(systemName: curState.symbol)
                                        .font(.system(size: 8, weight: .bold))
                                    Text(curState.label)
                                        .font(.system(size: 10, weight: .semibold))
                                }
                                .foregroundStyle(curState.accent)
                                .padding(.horizontal, 7)
                                .padding(.vertical, 3)
                                .background(Color.white.opacity(0.08), in: Capsule())
                                .frame(minHeight: 30)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)

                            if let onTogglePin {
                                let isPinned = (pinnedDLCId == current.id)
                                Button {
                                    onTogglePin(current.id)
                                } label: {
                                    HStack(spacing: 2) {
                                        Image(systemName: isPinned ? "pin.fill" : "pin")
                                            .font(.system(size: 8, weight: .bold))
                                        Text(isPinned ? "已上桌" : "上桌")
                                            .font(.system(size: 9.5, weight: .semibold))
                                    }
                                    .foregroundStyle(isPinned ? Color(red: 1.0, green: 0.84, blue: 0.27) : .white.opacity(0.84))
                                    .padding(.horizontal, 7)
                                    .padding(.vertical, 3)
                                    .background(isPinned ? Color(red: 1.0, green: 0.84, blue: 0.27).opacity(0.18) : Color.white.opacity(0.08), in: Capsule())
                                    .frame(minHeight: 30)
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                            }

                            Text("\(activeIndex + 1)/\(clampedCount)")
                                .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                                .foregroundStyle(.white.opacity(0.72))
                        }

                        scrubBar(width: min(124, w * 0.62))
                            .padding(.top, 2)
                            .padding(.bottom, 10)
                    }
                }
            }
            .frame(width: w, height: h)
            .focusable(true)
            .focused($isCrownFocused)
            .digitalCrownRotation(
                $crownValue,
                from: 0,
                through: Double(max(0, clampedCount - 1)),
                by: 1,
                sensitivity: .medium,
                isContinuous: false,
                isHapticFeedbackEnabled: true
            )
            .onAppear {
                crownValue = max(0, min(Double(max(0, clampedCount - 1)), crownValue))
                if let argState = Self.initialStateArg(), !dlcCharacters.isEmpty {
                    let idx = max(0, min(dlcCharacters.count - 1, Int(crownValue.rounded())))
                    statesById[dlcCharacters[idx].id] = argState
                }
                isCrownFocused = true
                warmVisibleSprites()
            }
            .onChange(of: activeIndex) { _, _ in
                warmVisibleSprites()
            }
        }
        .ignoresSafeArea()
    }

    private var visibleRange: [Int] {
        guard clampedCount > 0 else { return [] }
        let lo = max(0, activeIndex - 2)
        let hi = min(clampedCount - 1, activeIndex + 2)
        return Array(lo...hi)
    }

    /// Strict integer scaling so every character keeps razor-sharp uniform pixels (zero 2.29x/2.34x wobble!).
    private func integerSpriteSize(for ch: ChibiCharacterData, maxW: CGFloat, maxH: CGFloat) -> CGSize {
        let intScale = max(1, Int(min(maxW / CGFloat(ch.w), maxH / CGFloat(ch.h))))
        return CGSize(width: CGFloat(ch.w * intScale), height: CGFloat(ch.h * intScale))
    }

    @ViewBuilder
    private func coverCard(
        for index: Int,
        viewportWidth: CGFloat,
        cardW: CGFloat,
        cardH: CGFloat,
        spriteAreaH: CGFloat,
        reflH: CGFloat
    ) -> some View {
        let ch = dlcCharacters[index]
        let delta = Double(index) - currentPosition
        let absD = abs(delta)
        // Aligned with activeIndex so border/badge/expression never flicker mid-scroll.
        let isCenter = (index == activeIndex)
        let charState = state(for: ch)

        // Viewport-proportional Cover Flow offsets (fits cleanly on 40/42/46/49mm Watches).
        let sign: Double = delta < 0 ? -1 : 1
        let clampedAbs = min(2.0, absD)
        let step1 = Double(viewportWidth * 0.295)
        let step2 = Double(viewportWidth * 0.15)
        let xOffset: CGFloat = CGFloat(sign * (clampedAbs <= 1.0 ? clampedAbs * step1 : (step1 + (clampedAbs - 1.0) * step2)))
        let angle: Double = -sign * min(56.0, clampedAbs * 52.0)
        let scale: CGFloat = CGFloat(max(0.56, 1.0 - clampedAbs * 0.24))
        let opacity: Double = max(0.22, 1.0 - clampedAbs * 0.38)
        let zIndex: Double = 10.0 - absD

        let cg = cachedSprite(for: ch, stateKey: charState.rawValue)
        let spriteSize = integerSpriteSize(for: ch, maxW: cardW - 6, maxH: spriteAreaH)
        let borderColor: Color = isCenter
            ? charState.accent.opacity(charState == .idle ? 0.34 : 0.56)
            : Color.white.opacity(0.14)

        VStack(spacing: 0) {
            // Main glass figurine sleeve card — sprite grounded cleanly to bottom edge (zero floating gap!).
            ZStack(alignment: .bottom) {
                RoundedRectangle(cornerRadius: 11)
                    .fill(
                        LinearGradient(
                            colors: [
                                Color(red: 0x26 / 255.0, green: 0x20 / 255.0, blue: 0x39 / 255.0),
                                Color(red: 0x15 / 255.0, green: 0x12 / 255.0, blue: 0x20 / 255.0),
                            ],
                            startPoint: .top,
                            endPoint: .bottom
                        )
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 11)
                            .stroke(borderColor, lineWidth: isCenter ? 1.25 : 0.8)
                    )

                // Soft spotlight pedestal directly under the character's hands.
                Ellipse()
                    .fill(isCenter ? charState.accent.opacity(0.14) : Color.white.opacity(0.04))
                    .frame(width: cardW * 0.66, height: 9)
                    .padding(.bottom, 5)

                if let img = cg {
                    Image(decorative: img, scale: 1.0)
                        .interpolation(.none)
                        .resizable()
                        .frame(width: spriteSize.width, height: spriteSize.height)
                        .padding(.bottom, 4)
                        .offset(y: isCenter && bounceScale < 1.0 ? -2 : 0)
                }

                // Minimal corner badge positioned outside tall hats/feathers.
                if isCenter && charState == .waiting {
                    Text("!")
                        .font(.system(size: 10, weight: .black, design: .monospaced))
                        .foregroundStyle(Color(red: 0x1a / 255.0, green: 0x14 / 255.0, blue: 0x00 / 255.0))
                        .frame(width: 15, height: 15)
                        .background(Color(red: 0.96, green: 0.78, blue: 0.28), in: RoundedRectangle(cornerRadius: 3))
                        .overlay(RoundedRectangle(cornerRadius: 3).stroke(Color(red: 0x1a / 255.0, green: 0x16 / 255.0, blue: 0x26 / 255.0), lineWidth: 1))
                        .position(x: cardW - 12, y: 12)
                } else if isCenter && charState == .idle {
                    Text("zz")
                        .font(.system(size: 9, weight: .bold, design: .monospaced))
                        .foregroundStyle(Color(red: 0.72, green: 0.74, blue: 0.90).opacity(0.85))
                        .position(x: cardW - 14, y: 12)
                }
            }
            .frame(width: cardW, height: cardH)
            .shadow(color: Color.black.opacity(0.55), radius: isCenter ? 8 : 3, y: 3)

            // TRUE bottom-edge mirror reflection: flips the bottom-aligned sprite so hands/hem mirror first!
            ZStack(alignment: .top) {
                RoundedRectangle(cornerRadius: 11)
                    .fill(
                        LinearGradient(
                            colors: [
                                Color(red: 0x22 / 255.0, green: 0x1c / 255.0, blue: 0x33 / 255.0),
                                Color.clear,
                            ],
                            startPoint: .top,
                            endPoint: .bottom
                        )
                    )
                if let img = cg {
                    Image(decorative: img, scale: 1.0)
                        .interpolation(.none)
                        .resizable()
                        .frame(width: spriteSize.width, height: spriteSize.height)
                        .padding(.bottom, 4)
                        .frame(width: cardW, height: cardH, alignment: .bottom)
                        .scaleEffect(y: -1)
                        .frame(width: cardW, height: reflH, alignment: .top)
                }
            }
            .frame(width: cardW, height: reflH, alignment: .top)
            .clipped()
            .mask(
                LinearGradient(
                    colors: [Color.white.opacity(0.32), Color.clear],
                    startPoint: .top,
                    endPoint: .bottom
                )
            )
            .padding(.top, 2)
        }
        .scaleEffect(scale * (isCenter ? bounceScale : 1.0))
        .rotation3DEffect(
            .degrees(angle),
            axis: (x: 0, y: 1, z: 0),
            anchor: delta < 0 ? .trailing : .leading,
            perspective: 0.48
        )
        .offset(x: xOffset)
        .opacity(opacity)
        .zIndex(zIndex)
        .onTapGesture {
            if isCenter {
                cycleState(for: ch)
            } else {
                withAnimation(.spring(response: 0.32, dampingFraction: 0.82)) {
                    crownValue = Double(index)
                }
            }
        }
    }

    private func scrubBar(width: CGFloat) -> some View {
        let ratio = clampedCount > 1 ? currentPosition / Double(clampedCount - 1) : 0
        let thumbW: CGFloat = max(14, width / CGFloat(max(1, clampedCount)) * 1.8)
        let travel = max(0, width - thumbW)
        return ZStack(alignment: .leading) {
            Capsule()
                .fill(Color.white.opacity(0.14))
                .frame(width: width, height: 3)
            Capsule()
                .fill(Color.white.opacity(0.78))
                .frame(width: thumbW, height: 3)
                .offset(x: travel * CGFloat(ratio))
        }
    }

    private func cycleState(for ch: ChibiCharacterData) {
        let next = state(for: ch).next()
        statesById[ch.id] = next
        #if os(watchOS)
        if hapticsEnabled { WKInterfaceDevice.current().play(.click) }
        #endif
        warmSprite(for: ch, stateKey: next.rawValue)
        withAnimation(.easeOut(duration: 0.08)) { bounceScale = 0.94 }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) {
            withAnimation(.spring(response: 0.24, dampingFraction: 0.56)) { bounceScale = 1.0 }
        }
    }

    private func cachedSprite(for ch: ChibiCharacterData, stateKey: String) -> CGImage? {
        let key = "\(ch.id)|\(stateKey)"
        if let hit = spriteCache[key] { return hit }
        return PixelOfficeRenderer.renderStandaloneChibi(ch, stateKey: stateKey, dimIdle: stateKey == "idle")
    }

    private func warmSprite(for ch: ChibiCharacterData, stateKey: String) {
        let key = "\(ch.id)|\(stateKey)"
        if spriteCache[key] == nil,
           let img = PixelOfficeRenderer.renderStandaloneChibi(ch, stateKey: stateKey, dimIdle: stateKey == "idle") {
            spriteCache[key] = img
        }
    }

    private func warmVisibleSprites() {
        for index in visibleRange {
            let ch = dlcCharacters[index]
            warmSprite(for: ch, stateKey: state(for: ch).rawValue)
        }
    }
}
