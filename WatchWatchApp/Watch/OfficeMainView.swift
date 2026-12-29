import SwiftUI
#if canImport(WatchWatchCore)
import WatchWatchCore
#endif

/// Primary Watch display: crisp Pixtuoid pixel-office view + vertical/paged List, Detail, and Power stats.
struct OfficeMainView: View {
    @ObservedObject var store: WatchSessionReceiver
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.isLuminanceReduced) private var isLuminanceReduced
    @State private var crownValue: Double = 0
    @State private var selectedTab: Int = OfficeMainView.initialTabFromArgs()
    @State private var selectedAgent: AgentSnapshot?
    @State private var showCoverFlow: Bool = OfficeMainView.initialCoverFlowFromArgs()
    @State private var showDLCSettings: Bool = OfficeMainView.initialDLCMenusFromArgs()
    @State private var showLoungeSettings: Bool = OfficeMainView.initialLoungeFromArgs()
    @State private var showSyncSettings: Bool = OfficeMainView.initialSyncFromArgs()

    private static func initialTabFromArgs() -> Int {
        #if DEBUG
        let args = ProcessInfo.processInfo.arguments
        if let idx = args.firstIndex(of: "-wwTab"), idx + 1 < args.count {
            switch args[idx + 1] {
            case "list": return 1
            case "stats", "dlc", "lounge", "sync": return 2
            default: return 0
            }
        }
        #endif
        return 0
    }

    private static func initialDLCMenusFromArgs() -> Bool {
        #if DEBUG
        let args = ProcessInfo.processInfo.arguments
        if let idx = args.firstIndex(of: "-wwTab"), idx + 1 < args.count {
            return args[idx + 1] == "dlc"
        }
        #endif
        return false
    }

    private static func initialLoungeFromArgs() -> Bool {
        #if DEBUG
        let args = ProcessInfo.processInfo.arguments
        if let idx = args.firstIndex(of: "-wwTab"), idx + 1 < args.count {
            return args[idx + 1] == "lounge"
        }
        #endif
        return false
    }

    private static func initialSyncFromArgs() -> Bool {
        #if DEBUG
        let args = ProcessInfo.processInfo.arguments
        if let idx = args.firstIndex(of: "-wwTab"), idx + 1 < args.count {
            return args[idx + 1] == "sync"
        }
        #endif
        return false
    }

    private static func initialCoverFlowFromArgs() -> Bool {
        #if DEBUG
        let args = ProcessInfo.processInfo.arguments
        if let idx = args.firstIndex(of: "-wwTab"), idx + 1 < args.count {
            return args[idx + 1] == "coverflow"
        }
        #endif
        return false
    }

    private func initialDebugAgent() -> AgentSnapshot? {
        #if DEBUG
        if ProcessInfo.processInfo.arguments.contains("-wwOpenFirstDetail") {
            return store.activeOfficeSummary.agents.first
        }
        #endif
        return nil
    }

    var body: some View {
        TabView(selection: $selectedTab) {
            // Page 1: Hero Pixel Office (full-bleed under clock; tap any desk -> Detail)
            NavigationStack {
                pixelOfficePage
                    .toolbar(.hidden, for: .navigationBar)
                    .navigationDestination(item: $selectedAgent) { agent in
                        AgentDetailView(agent: agent, summary: store.activeOfficeSummary)
                    }
            }
            .tag(0)
            // Page 2: Compact Agent List (tap for parent/child/tool details)
            NavigationStack {
                agentListPage
            }
            .tag(1)
            // Page 3: Power & Zero-Reinit Stats + DLC Extension Menu
            NavigationStack {
                statsPage
                    .navigationDestination(isPresented: $showDLCSettings) {
                        DLCSettingsView(store: store)
                    }
                    .navigationDestination(isPresented: $showLoungeSettings) {
                        LoungeView(store: store)
                    }
                    .navigationDestination(isPresented: $showSyncSettings) {
                        SyncSettingsView(store: store)
                    }
            }
            .tag(2)
        }
        .tabViewStyle(.verticalPage)
        .fullScreenCover(isPresented: $showCoverFlow) {
            FigurineCoverFlowView(
                characters: store.showcaseCharacters.filter { $0.isDLC },
                pinnedDLCId: store.pinnedDLCId,
                hapticsEnabled: store.hapticsEnabled,
                onTogglePin: { store.togglePinDLC($0) },
                onDismiss: { showCoverFlow = false }
            )
        }
        .onAppear {
            if selectedAgent == nil, let dbg = initialDebugAgent() {
                selectedAgent = dbg
            }
            store.updateLuminanceReduced(isLuminanceReduced)
        }
        .onChange(of: scenePhase) { _, phase in
            store.isSceneActive = (phase == .active)
        }
        .onChange(of: isLuminanceReduced) { _, reduced in
            store.updateLuminanceReduced(reduced)
        }
    }

    private var effectivePresentationPhase: WatchPresentationPhase {
        isLuminanceReduced ? .resting : store.presentationPhase
    }

    private var officeBrightnessOpacity: Double {
        switch effectivePresentationPhase {
        case .resting: return 0.35
        case .waking: return 0.55
        case .cached: return 0.78
        case .ready: return 1.0
        }
    }

    private var pixelOfficePage: some View {
        GeometryReader { geo in
            let phase = effectivePresentationPhase
            ZStack(alignment: .bottom) {
                Color(red: 0x12 / 255.0, green: 0x12 / 255.0, blue: 0x26 / 255.0)
                    .ignoresSafeArea()

                if let img = store.renderedFrame {
                    Image(decorative: img, scale: 1.0)
                        .interpolation(.none)
                        .resizable()
                        .frame(width: geo.size.width, height: geo.size.height)
                        .opacity(officeBrightnessOpacity)
                        .animation(phase == .resting ? nil : .easeOut(duration: 0.18), value: phase)
                } else {
                    Text("正在准备办公室…")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }

                // Hide nameplates while resting/waking so stale titles never flash before confirmation.
                if phase == .ready || phase == .cached {
                    deskNameplateOverlays(layout: store.layout)
                        .opacity(phase == .cached ? 0.78 : 1.0)
                        .animation(.easeOut(duration: 0.18), value: phase)
                }

                #if DEBUG
                // Minimal corner status pill (stale age stays solely in bottom HUD to avoid covering plant canopy!).
                VStack {
                    HStack {
                        if store.summary.isDemo && phase == .ready {
                            Text("DEMO")
                                .font(.system(size: 8, weight: .bold, design: .monospaced))
                                .padding(.horizontal, 4)
                                .padding(.vertical, 1)
                                .background(Color.black.opacity(0.68), in: Capsule())
                                .foregroundStyle(Color(red: 0.31, green: 0.94, blue: 1.0))
                        }
                        Spacer()
                    }
                    .padding(.leading, 14)
                    .padding(.top, 12)
                    Spacer()
                }
                #endif

                // Crisp single-line bottom HUD (hidden on resting/AOD, calm syncing/cached labels during wake/timeout).
                let showConnectionLED = !store.summary.isDemo || store.hasDebugHudOverride
                Group {
                    switch phase {
                    case .resting:
                        EmptyView()
                    case .waking:
                        HStack(spacing: 5) {
                            Circle()
                                .fill(Color(red: 0xfa / 255.0, green: 0xcc / 255.0, blue: 0x15 / 255.0).opacity(0.75))
                                .frame(width: 4.5, height: 4.5)
                            Text(store.wakePhrase)
                                .font(.system(size: 10, weight: .medium))
                                .foregroundStyle(.white.opacity(0.78))
                        }
                        .frame(maxWidth: .infinity)
                        .frame(height: 22)
                        .background(Color(red: 0x15 / 255.0, green: 0x17 / 255.0, blue: 0x22 / 255.0).opacity(0.92))
                        .overlay(alignment: .top) {
                            Rectangle()
                                .fill(Color(red: 0x35 / 255.0, green: 0x3b / 255.0, blue: 0x54 / 255.0).opacity(0.8))
                                .frame(height: 1)
                        }
                    case .cached:
                        let cachedLabel: String = {
                            if store.summary.isDemo { return "示例预览" }
                            let age = store.hudAgeText.isEmpty ? store.ageText : store.hudAgeText
                            return age.isEmpty ? "先看上次画面" : "上次 · \(age)"
                        }()
                        HStack(spacing: 5) {
                            Circle()
                                .fill(Color(red: 0xfb / 255.0, green: 0x92 / 255.0, blue: 0x3c / 255.0).opacity(0.85))
                                .frame(width: 4.5, height: 4.5)
                            Text(cachedLabel)
                                .font(.system(size: 9.5, weight: .medium))
                                .foregroundStyle(Color(red: 0xfd / 255.0, green: 0xba / 255.0, blue: 0x74 / 255.0))
                                .lineLimit(1)
                        }
                        .frame(maxWidth: .infinity)
                        .frame(height: 22)
                        .background(Color(red: 0x15 / 255.0, green: 0x17 / 255.0, blue: 0x22 / 255.0).opacity(0.94))
                        .overlay(alignment: .top) {
                            Rectangle()
                                .fill(Color(red: 0x35 / 255.0, green: 0x3b / 255.0, blue: 0x54 / 255.0))
                                .frame(height: 1)
                        }
                    case .ready:
                        HStack(spacing: 0) {
                            if showConnectionLED {
                                HStack(spacing: 3.5) {
                                    Circle()
                                        .fill(hudStateColor(store.hudState))
                                        .frame(width: 5, height: 5)
                                    if !store.hudAgeText.isEmpty && (store.hudState == .stale || store.hudState == .offline) {
                                        Text(store.hudAgeText)
                                            .font(.system(size: 9, weight: .semibold, design: .monospaced))
                                            .foregroundStyle(hudAgeColor(store.hudState))
                                            .lineLimit(1)
                                            .fixedSize()
                                    }
                                }
                                .frame(width: 34, alignment: .trailing)
                                Rectangle()
                                    .fill(Color(red: 0x4c / 255.0, green: 0x56 / 255.0, blue: 0x76 / 255.0).opacity(0.85))
                                    .frame(width: 1, height: 10)
                                    .padding(.horizontal, 6)
                            }
                            HStack(spacing: showConnectionLED ? 8 : 10) {
                                hudChip(systemImage: "exclamationmark.triangle.fill", count: store.activeOfficeSummary.requiresActionCount, color: Color(red: 1.0, green: 0.84, blue: 0.27))
                                hudChip(systemImage: "circle.fill", count: store.activeOfficeSummary.runningCount, color: Color(red: 0.34, green: 0.93, blue: 0.46))
                                hudChip(systemImage: "moon.zzz.fill", count: store.activeOfficeSummary.idleCount, color: Color(red: 0.72, green: 0.75, blue: 0.85))
                            }
                            .fixedSize()
                            if store.pageCount > 1 {
                                Spacer(minLength: 4)
                                Text("\(store.currentPage + 1)/\(store.pageCount)")
                                    .font(.system(size: 9, weight: .semibold, design: .monospaced))
                                    .padding(.horizontal, 5)
                                    .padding(.vertical, 1)
                                    .background(Color.white.opacity(0.10), in: Capsule())
                                    .foregroundStyle(.white.opacity(0.9))
                                    .fixedSize()
                            }
                        }
                        .padding(.horizontal, showConnectionLED ? 16 : 18)
                        .frame(maxWidth: .infinity)
                        .frame(height: 22)
                        .background(Color(red: 0x15 / 255.0, green: 0x17 / 255.0, blue: 0x22 / 255.0).opacity(0.96))
                        .overlay(alignment: .top) {
                            Rectangle()
                                .fill(Color(red: 0x35 / 255.0, green: 0x3b / 255.0, blue: 0x54 / 255.0))
                                .frame(height: 1)
                        }
                    }
                }
                .animation(phase == .resting ? nil : .easeOut(duration: 0.18), value: phase)
            }
            .frame(width: geo.size.width, height: geo.size.height)
            .focusable(true)
            .digitalCrownRotation(
                $crownValue,
                from: 0,
                through: Double(max(0, store.pageCount - 1)),
                by: 1,
                sensitivity: .low,
                isContinuous: false,
                isHapticFeedbackEnabled: true
            )
            .onChange(of: crownValue) { _, newVal in
                let p = max(0, min(store.pageCount - 1, Int(newVal.rounded())))
                if p != store.currentPage {
                    store.currentPage = p
                }
            }
            .gesture(
                SpatialTapGesture()
                    .onEnded { value in
                        if let agent = store.agent(at: value.location) {
                            if store.handleDeskTap(agent: agent) {
                                selectedAgent = agent
                            }
                        } else if store.pageCount > 1 {
                            let next = (store.currentPage + 1) % store.pageCount
                            store.currentPage = next
                            crownValue = Double(next)
                        }
                    }
            )
            .onAppear {
                store.updateViewport(widthPt: geo.size.width, heightPt: geo.size.height)
            }
            .onChange(of: geo.size) { _, newSize in
                store.updateViewport(widthPt: newSize.width, heightPt: newSize.height)
            }
        }
        .ignoresSafeArea()
    }

    private func deskNameplateOverlays(layout: OfficeLayout) -> some View {
        let startIdx = max(0, store.currentPage) * layout.desksPerPage
        let w = CGFloat(layout.canvasWidth)
        let hasCornerProps = layout.canvasWidth >= 195
        // Strictly equal-width plaques across ALL rows and columns (zero row-3 shrinkage or short-title drift).
        let plaqueW: CGFloat = hasCornerProps ? 64 : max(54, min(64, w / 2 - 14))
        let pageAgents: [AgentSnapshot] = layout.slots.compactMap { slot in
            let idx = startIdx + slot.index
            return idx < store.activeOfficeSummary.agents.count ? store.activeOfficeSummary.agents[idx] : nil
        }
        let labelsByIndex = deduplicatedDeskLabels(for: pageAgents)
        return ZStack(alignment: .topLeading) {
            ForEach(layout.slots, id: \.index) { slot in
                let idx = startIdx + slot.index
                if idx < store.activeOfficeSummary.agents.count {
                    let agent = store.activeOfficeSummary.agents[idx]
                    let col = slot.index % max(1, layout.columns)
                    // Keep both columns symmetrically inset away from flower pot (x=6..30) and cat rug (x=176..200).
                    let rawCenter = CGFloat(slot.deskOriginX) + 28
                    let centerX: CGFloat = hasCornerProps
                        ? (col == 0 ? max(31 + plaqueW / 2, rawCenter) : min(w - 33 - plaqueW / 2, rawCenter))
                        : rawCenter
                    let displayParts = labelsByIndex[agent.id] ?? (agent.deskTitle, nil)
                    deskNameplateView(agent: agent, stem: displayParts.0, suffix: displayParts.1, width: plaqueW)
                        .position(
                            x: centerX,
                            y: CGFloat(slot.deskOriginY) + 20.5
                        )
                }
            }
        }
        .frame(width: w, height: CGFloat(layout.canvasHeight), alignment: .topLeading)
        .allowsHitTesting(false)
    }

    /// Distinguishes identical truncated prefixes on the same page using a compact 3-char stem
    /// key and page-wide unique `·#N` suffixes so even wide CJK plaques never collide.
    private func deduplicatedDeskLabels(for agents: [AgentSnapshot]) -> [UInt64: (String, String?)] {
        var stemCounts: [String: Int] = [:]
        for a in agents {
            let key = String(a.deskTitle.prefix(3)).lowercased()
            stemCounts[key, default: 0] += 1
        }
        var nextSuffix = 1
        var out: [UInt64: (String, String?)] = [:]
        for a in agents {
            let key = String(a.deskTitle.prefix(3)).lowercased()
            if (stemCounts[key] ?? 0) > 1 {
                out[a.id] = (String(a.deskTitle.prefix(5)), "·#\(nextSuffix)")
                nextSuffix += 1
            } else {
                out[a.id] = (a.deskTitle, nil)
            }
        }
        return out
    }

    private func deskNameplateView(agent: AgentSnapshot, stem: String, suffix: String?, width: CGFloat) -> some View {
        let isAlert = agent.activity.state == .requiresAction
        let isRunning = agent.activity.state == .running
        let borderColor: Color = isAlert
            ? Color(red: 1.0, green: 0.84, blue: 0.27)
            : (isRunning ? Color(red: 0.24, green: 0.60, blue: 0.34) : Color(red: 0.22, green: 0.24, blue: 0.33).opacity(0.85))
        let textColor: Color = isAlert
            ? Color(red: 1.0, green: 0.86, blue: 0.36)
            : (isRunning ? Color(red: 0.40, green: 0.94, blue: 0.52) : Color(red: 0.65, green: 0.68, blue: 0.77))
        let bgColor: Color = isAlert
            ? Color(red: 0x1a / 255.0, green: 0x16 / 255.0, blue: 0x10 / 255.0).opacity(0.97)
            : (isRunning
               ? Color(red: 0x0e / 255.0, green: 0x14 / 255.0, blue: 0x18 / 255.0).opacity(0.96)
               : Color(red: 0x10 / 255.0, green: 0x12 / 255.0, blue: 0x1c / 255.0).opacity(0.88))

        return HStack(spacing: 2.5) {
            Rectangle()
                .fill((isAlert || isRunning)
                      ? providerColor(agent.sourcePrefix)
                      : Color(red: 0x5c / 255.0, green: 0x62 / 255.0, blue: 0x7a / 255.0).opacity(0.65))
                .frame(width: 2.5, height: 8)
            HStack(spacing: 0) {
                Text(stem)
                    .font(.system(size: 8.5, weight: (isAlert || isRunning) ? .semibold : .medium))
                    .foregroundStyle(textColor)
                    .lineLimit(1)
                    .truncationMode(.tail)
                if let suffix {
                    Text(suffix)
                        .font(.system(size: 8.5, weight: (isAlert || isRunning) ? .semibold : .medium, design: .monospaced))
                        .foregroundStyle(textColor)
                        .fixedSize()
                }
            }
            Spacer(minLength: 0)
        }
        .padding(.leading, 3)
        .padding(.trailing, 3)
        .frame(width: width, height: 12)
        .background(bgColor, in: RoundedRectangle(cornerRadius: 1.5))
        .overlay(RoundedRectangle(cornerRadius: 1.5).stroke(borderColor, lineWidth: 1))
    }

    private func providerColor(_ prefix: String) -> Color {
        switch prefix {
        case "cc": return Color(red: 0xc8 / 255.0, green: 0x6e / 255.0, blue: 0x12 / 255.0)
        case "cx": return Color(red: 0x1e / 255.0, green: 0x80 / 255.0, blue: 0xc0 / 255.0)
        case "ag": return Color(red: 0x2e / 255.0, green: 0x9e / 255.0, blue: 0x4a / 255.0)
        case "cp": return Color(red: 0xe0 / 255.0, green: 0x60 / 255.0, blue: 0x9c / 255.0)
        default: return Color(red: 0x62 / 255.0, green: 0x7a / 255.0, blue: 0xb2 / 255.0)
        }
    }

    private func hudStateColor(_ state: WatchConnectionHUDState) -> Color {
        switch state {
        case .live: return Color(red: 0x34 / 255.0, green: 0xd3 / 255.0, blue: 0x99 / 255.0)
        case .syncing: return Color(red: 0xfa / 255.0, green: 0xcc / 255.0, blue: 0x15 / 255.0)
        case .stale: return Color(red: 0xfb / 255.0, green: 0x92 / 255.0, blue: 0x3c / 255.0)
        case .offline: return Color(red: 0xf8 / 255.0, green: 0x71 / 255.0, blue: 0x71 / 255.0)
        }
    }

    private func hudAgeColor(_ state: WatchConnectionHUDState) -> Color {
        switch state {
        case .stale: return Color(red: 0xfd / 255.0, green: 0xba / 255.0, blue: 0x74 / 255.0)
        case .offline: return Color(red: 0xfc / 255.0, green: 0xa5 / 255.0, blue: 0xa5 / 255.0)
        case .live, .syncing: return .secondary
        }
    }

    private func hudChip(systemImage: String, count: Int, color: Color) -> some View {
        HStack(spacing: 3) {
            Image(systemName: systemImage)
                .font(.system(size: 9, weight: .bold))
                .foregroundStyle(color)
            Text("\(count)")
                .font(.system(size: 11, weight: .bold, design: .monospaced))
                .foregroundStyle(.white)
                .lineLimit(1)
                .fixedSize()
        }
        .fixedSize()
    }

    private var agentListPage: some View {
        List {
            Section("\(store.activeOfficeSummary.machineName) · \(store.activeOfficeSummary.agents.count)") {
                ForEach(store.activeOfficeSummary.agents) { agent in
                    NavigationLink {
                        AgentDetailView(agent: agent, summary: store.activeOfficeSummary)
                    } label: {
                        HStack(spacing: 6) {
                            Circle()
                                .fill(statusColor(agent.activity.state))
                                .frame(width: 7, height: 7)
                            VStack(alignment: .leading, spacing: 1) {
                                Text(agent.deskTitle)
                                    .font(.system(size: 12, weight: .semibold))
                                    .lineLimit(1)
                                HStack(spacing: 4) {
                                    Text(agent.sourcePrefix.uppercased())
                                        .font(.system(size: 9, weight: .bold, design: .monospaced))
                                        .foregroundStyle(providerColor(agent.sourcePrefix))
                                    if let cwd = agent.cwdBasename, !cwd.isEmpty, cwd != agent.deskTitle {
                                        Text(cwd)
                                            .font(.system(size: 9))
                                            .foregroundStyle(.secondary)
                                            .lineLimit(1)
                                    } else {
                                        Text(agent.activity.tool?.kind.displayName ?? agent.activity.state.shortLabel)
                                            .font(.system(size: 9, design: .monospaced))
                                            .foregroundStyle(.secondary)
                                    }
                                    let children = store.activeOfficeSummary.childCount(for: agent.id)
                                    if children > 0 {
                                        Text("↳\(children)")
                                            .font(.system(size: 9, design: .monospaced))
                                            .foregroundStyle(.cyan)
                                    }
                                }
                            }
                            Spacer()
                            Text(WatchDisplayState.formatAge(fromMs: agent.stateSinceMs, nowMs: store.activeOfficeSummary.nowMs))
                                .font(.system(size: 10, design: .monospaced))
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            }
        }
    }

    private var statsPage: some View {
        ScrollViewReader { proxy in
            List {
            #if DEBUG
            Section("渲染功耗模式") {
                Picker("模式", selection: $store.powerMode) {
                    ForEach(RenderPowerMode.allCases, id: \.self) { m in
                        Text(m.displayName).tag(m)
                    }
                }
                LabeledContent("帧数", value: "\(store.metrics.framesRendered)")
                LabeledContent("底图烘焙", value: "\(store.metrics.backgroundBakes)")
                LabeledContent("平均耗时", value: String(format: "%.1fms", store.metrics.avgFrameMs))
            }
            #endif
            Section("数据与状态") {
                LabeledContent("数据来源", value: store.summary.isDemo ? "示例" : "iPhone")
                    .id("summary_ages")
                TimelineView(.periodic(from: .now, by: 1.0)) { context in
                    let nowMs = store.summary.isDemo ? store.summary.nowMs : Int64(context.date.timeIntervalSince1970 * 1000)
                    LabeledContent("上次更新") {
                        Text(store.snapshotAgeText(nowMs: nowMs))
                            .monospacedDigit()
                    }
                    LabeledContent("最近动态") {
                        Text(store.lastAgentActivityText(nowMs: nowMs))
                            .monospacedDigit()
                    }
                }
                LabeledContent("当前状态", value: store.syncStatusText.isEmpty ? "就绪" : store.syncStatusText)
                #if DEBUG
                LabeledContent("已收/忽略", value: "\(store.acceptedCount)/\(store.ignoredDuplicateCount)")
                LabeledContent("视觉变更", value: "\(store.visualChangeCount)")
                #endif
                NavigationLink {
                    SyncSettingsView(store: store)
                } label: {
                    HStack {
                        Text("更新方式")
                        Spacer()
                        Text(store.syncMode.shortLabel)
                            .font(.system(size: 11))
                            .foregroundStyle(store.syncMode == .balanced ? Color(red: 0x34 / 255.0, green: 0xd3 / 255.0, blue: 0x99 / 255.0) : .secondary)
                            .lineLimit(1)
                    }
                }
                Button {
                    store.requestRefreshFromPhone(force: true)
                } label: {
                    Label(store.isRefreshingFromPhone ? store.wakePhrase : "立即更新", systemImage: "arrow.clockwise")
                }
                .disabled(store.isRefreshingFromPhone)
                if store.isStale && !store.summary.isDemo {
                    Text("暂未收到新动态，请保持手机端在后台运行。")
                        .font(.system(size: 10))
                        .foregroundStyle(.yellow)
                }
            }
            Section("办公室与休息区") {
                NavigationLink {
                    LoungeView(store: store)
                } label: {
                    HStack {
                        Text("休息区")
                        Spacer()
                        Text(store.loungeSummaryText)
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
                LabeledContent("下班/保留", value: "\(store.idleToLoungeMinutes)m / \(store.loungeExpireHours)h")
                    .font(.system(size: 11))
                Toggle("触觉反馈", isOn: $store.hapticsEnabled)
                    .font(.system(size: 11.5))
                Picker("环境光", selection: $store.ambientMode) {
                    ForEach(AmbientTimeMode.allCases, id: \.self) { m in
                        Text(m.label).tag(m)
                    }
                }
                .font(.system(size: 11.5))
            }
            if !store.availableDLCs.isEmpty {
                Section("DLC 与手办柜") {
                    if let pinned = store.pinnedDLCCharacter {
                        HStack {
                            Image(systemName: "pin.fill")
                                .font(.system(size: 10))
                                .foregroundStyle(Color(red: 1.0, green: 0.84, blue: 0.27))
                            Text("已上桌 · \(pinned.resolvedTitle)")
                                .font(.system(size: 11))
                                .lineLimit(1)
                            Spacer()
                            Button("取消") { store.pinnedDLCId = nil }
                                .font(.system(size: 10))
                                .buttonStyle(.plain)
                                .foregroundStyle(.secondary)
                        }
                    }
                    NavigationLink {
                        DLCSettingsView(store: store)
                    } label: {
                        HStack {
                            Text("DLC 角色")
                            Spacer()
                            Text(dlcSummaryText)
                                .font(.system(size: 11))
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                    }
                    Toggle("显示手办柜", isOn: $store.isShowcaseEnabled)
                    if store.isShowcaseEnabled {
                        Button {
                            showCoverFlow = true
                        } label: {
                            Label("手办柜 Cover Flow", systemImage: "square.stack.3d.down.right")
                        }
                    }
                }
            }
        }
        .onAppear {
            #if DEBUG
            if ProcessInfo.processInfo.arguments.contains("-wwScrollStatsSummary") {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) {
                    proxy.scrollTo("summary_ages", anchor: .top)
                }
            }
            #endif
        }
        }
    }

    private var dlcSummaryText: String {
        let count = store.enabledDLCIds.intersection(Set(store.availableDLCs.map { $0.id })).count
        let total = store.availableDLCs.count
        return store.allowDLCForUnmatched ? "\(count)/\(total) 混池" : "\(count)/\(total)"
    }

    private func statusColor(_ state: AgentState) -> Color {
        switch state {
        case .requiresAction: return Color(red: 1.0, green: 0.84, blue: 0.27)
        case .running: return Color(red: 0.24, green: 0.86, blue: 0.24)
        case .idle: return .gray
        case .unknown: return .secondary
        }
    }
}

struct DLCSettingsView: View {
    @ObservedObject var store: WatchSessionReceiver
    @State private var thumbCache: [String: CGImage] = [:]
    @State private var expandedGroups: Set<String> = []

    var body: some View {
        ScrollViewReader { proxy in
            List {
                Section {
                    Toggle("允许非对应模型", isOn: $store.allowDLCForUnmatched)
                        .font(.system(size: 11, weight: .medium))
                        .listRowInsets(EdgeInsets(top: 4, leading: 8, bottom: 4, trailing: 8))
                    HStack(spacing: 6) {
                        Button("全开") { store.setAllDLCsEnabled(true) }
                            .font(.system(size: 11, weight: .semibold))
                            .frame(maxWidth: .infinity, minHeight: 26)
                            .background(Color.white.opacity(0.14), in: Capsule())
                            .buttonStyle(.plain)
                        Button("全关") { store.setAllDLCsEnabled(false) }
                            .font(.system(size: 11, weight: .semibold))
                            .frame(maxWidth: .infinity, minHeight: 26)
                            .background(Color.white.opacity(0.08), in: Capsule())
                            .buttonStyle(.plain)
                    }
                    .listRowBackground(Color.clear)
                    .listRowInsets(EdgeInsets(top: 2, leading: 0, bottom: 2, trailing: 0))
                } header: {
                    Text("规则 · 已开 \(store.enabledDLCIds.intersection(Set(store.availableDLCs.map { $0.id })).count)/\(store.availableDLCs.count)")
                } footer: {
                    Text("关：按模型匹配；开：混入随机池（各最多 1 席）。点图钉可直接设为 0 号工位主角。")
                        .font(.system(size: 9))
                }

                ForEach(store.groupedDLCs, id: \.group) { entry in
                    let groupEnabledCount = entry.items.filter { store.enabledDLCIds.contains($0.id) }.count
                    let open = expandedGroups.contains(entry.group)
                    Section {
                        Button {
                            if open {
                                expandedGroups.remove(entry.group)
                            } else {
                                expandedGroups.insert(entry.group)
                            }
                        } label: {
                            HStack(spacing: 4) {
                                Image(systemName: open ? "chevron.down" : "chevron.right")
                                    .font(.system(size: 9, weight: .bold))
                                    .foregroundStyle(.secondary)
                                    .frame(width: 10)
                                Text(entry.group)
                                    .font(.system(size: 11, weight: .semibold))
                                    .lineLimit(1)
                                Spacer()
                                Text("\(groupEnabledCount)/\(entry.items.count)")
                                    .font(.system(size: 10, design: .monospaced))
                                    .foregroundStyle(.secondary)
                            }
                        }
                        .buttonStyle(.plain)

                        if open {
                            HStack(spacing: 6) {
                                Button("本组全开") { store.setGroupDLCsEnabled(entry.group, enabled: true) }
                                    .font(.system(size: 10, weight: .semibold))
                                    .frame(maxWidth: .infinity, minHeight: 22)
                                    .background(Color.white.opacity(0.12), in: Capsule())
                                    .buttonStyle(.plain)
                                Button("本组全关") { store.setGroupDLCsEnabled(entry.group, enabled: false) }
                                    .font(.system(size: 10, weight: .semibold))
                                    .frame(maxWidth: .infinity, minHeight: 22)
                                    .background(Color.white.opacity(0.06), in: Capsule())
                                    .buttonStyle(.plain)
                            }
                            .padding(.vertical, 2)
                            ForEach(entry.items) { ch in
                                let binding = Binding<Bool>(
                                    get: { store.enabledDLCIds.contains(ch.id) },
                                    set: { store.setDLCEnabled(ch.id, enabled: $0) }
                                )
                                let isPinned = (store.pinnedDLCId == ch.id)
                                HStack(spacing: 4) {
                                    Button {
                                        store.togglePinDLC(ch.id)
                                    } label: {
                                        Image(systemName: isPinned ? "pin.fill" : "pin")
                                            .font(.system(size: 10, weight: .bold))
                                            .foregroundStyle(isPinned ? Color(red: 1.0, green: 0.84, blue: 0.27) : .secondary)
                                            .frame(width: 20, height: 24)
                                    }
                                    .buttonStyle(.plain)
                                    Toggle(isOn: binding) {
                                        HStack(spacing: 5) {
                                            if let img = thumbnail(for: ch) {
                                                Image(decorative: img, scale: 1.0)
                                                    .interpolation(.none)
                                                    .resizable()
                                                    .aspectRatio(contentMode: .fit)
                                                    .frame(width: 22, height: 24)
                                                    .background(Color(red: 0x1a / 255.0, green: 0x16 / 255.0, blue: 0x26 / 255.0), in: RoundedRectangle(cornerRadius: 4))
                                            }
                                            VStack(alignment: .leading, spacing: 1) {
                                                Text(ch.resolvedTitle)
                                                    .font(.system(size: 11, weight: .medium))
                                                    .lineLimit(1)
                                                Text(ch.matchKeywords.prefix(2).joined(separator: " / "))
                                                    .font(.system(size: 8.5))
                                                    .foregroundStyle(.secondary)
                                                    .lineLimit(1)
                                            }
                                        }
                                    }
                                }
                                .id(ch.id)
                            }
                        }
                    }
                }
            }
            .navigationTitle("DLC 定制")
            .onAppear {
                if expandedGroups.isEmpty, let firstGroup = store.groupedDLCs.first?.group {
                    expandedGroups.insert(firstGroup)
                }
                #if DEBUG
                if ProcessInfo.processInfo.arguments.contains("-wwScrollDLCList"),
                   let firstId = store.availableDLCs.first?.id {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
                        proxy.scrollTo(firstId, anchor: .top)
                    }
                }
                #endif
            }
        }
    }

    private func thumbnail(for ch: ChibiCharacterData) -> CGImage? {
        if let hit = thumbCache[ch.id] { return hit }
        let img = PixelOfficeRenderer.renderStandaloneChibi(ch, stateKey: "working", dimIdle: false)
        if let img {
            DispatchQueue.main.async { thumbCache[ch.id] = img }
        }
        return img
    }
}

struct AgentDetailView: View {
    let agent: AgentSnapshot
    let summary: WatchSummary

    var body: some View {
        List {
            LabeledContent("名称", value: agent.deskTitle)
            if let cwd = agent.cwdBasename, !cwd.isEmpty {
                LabeledContent("项目", value: cwd)
            }
            LabeledContent("来源", value: agent.source)
            LabeledContent("状态", value: agent.activity.state.shortLabel)
            LabeledContent("工具", value: agent.activity.tool?.kind.displayName ?? "-")
            LabeledContent("调用数", value: "\(agent.toolCalls)")
            LabeledContent("Tokens", value: "\(agent.tokens)")
            if let pid = agent.parent {
                let parentName = summary.agents.first(where: { $0.id == pid })?.deskTitle ?? String(format: "%04x", pid & 0xFFFF)
                LabeledContent("父 Agent", value: parentName)
            }
            let children = summary.childCount(for: agent.id)
            if children > 0 {
                LabeledContent("子 Agent", value: "\(children)")
            }
        }
        .navigationTitle(agent.deskTitle)
    }
}

struct LoungeView: View {
    @ObservedObject var store: WatchSessionReceiver

    var body: some View {
        List {
            Section {
                if store.officeMode == .workOnly {
                    Text("纯上班模式：超时直接下班删除，不进入休息区。")
                        .font(.system(size: 10))
                        .foregroundStyle(.secondary)
                } else if store.loungeAgents.isEmpty {
                    Text("暂无休息中的 Agent")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(store.loungeAgents) { agent in
                        NavigationLink {
                            AgentDetailView(agent: agent, summary: store.summary)
                        } label: {
                            HStack(spacing: 6) {
                                if let img = store.avatarThumbnail(for: agent) {
                                    Image(decorative: img, scale: 1.0)
                                        .interpolation(.none)
                                        .resizable()
                                        .aspectRatio(contentMode: .fit)
                                        .frame(width: 24, height: 26)
                                } else {
                                    RoundedRectangle(cornerRadius: 4)
                                        .fill(Color.white.opacity(0.08))
                                        .frame(width: 24, height: 26)
                                }
                                VStack(alignment: .leading, spacing: 1) {
                                    Text(agent.deskTitle)
                                        .font(.system(size: 11, weight: .semibold))
                                        .lineLimit(1)
                                    Text("\(agent.sourcePrefix.uppercased()) · 离岗 \(OfficeLifecycleEngine.formatElapsed(from: agent.stateSinceMs, nowMs: store.lifecycleReferenceNowMs))")
                                        .font(.system(size: 9))
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                }
                            }
                        }
                    }
                }
            } header: {
                Text(store.officeMode == .workOnly ? "休息区（已关闭）" : "休息区 · \(store.loungeAgents.count) 人")
            }

            Section {
                Picker("工作模式", selection: $store.officeMode) {
                    ForEach(OfficeWorkMode.allCases, id: \.self) { m in
                        Text(m.displayName).tag(m)
                    }
                }
                .font(.system(size: 11))

                Toggle("待处理视同为更新", isOn: $store.treatRequiresActionAsUpdated)
                    .font(.system(size: 11))

                Picker("下班时长", selection: $store.idleToLoungeMinutes) {
                    ForEach(OfficeLifecycleConfig.idleMinutePresets, id: \.self) { mins in
                        Text(OfficeLifecycleConfig.formatMinutes(mins)).tag(mins)
                    }
                }
                .font(.system(size: 11))

                if store.officeMode == .loungeEnabled {
                    Picker("休息区保留", selection: $store.loungeExpireHours) {
                        ForEach(OfficeLifecycleConfig.loungeHourPresets, id: \.self) { hrs in
                            Text(OfficeLifecycleConfig.formatHours(hrs)).tag(hrs)
                        }
                    }
                    .font(.system(size: 11))
                }
            } header: {
                Text("规则设置")
            } footer: {
                Text(store.officeMode == .loungeEnabled
                     ? "超过保留时间后删除，下次再来重新随机形象。"
                     : "超时直接下班删除，下次再来重新随机形象。")
                    .font(.system(size: 9))
            }
        }
        .navigationTitle("休息区")
        .onAppear {
            store.refreshLifecycle()
        }
    }
}

struct SyncSettingsView: View {
    @ObservedObject var store: WatchSessionReceiver

    var body: some View {
        List {
            Section {
                ForEach(WatchSyncMode.allCases, id: \.self) { mode in
                    let isSelected = (store.syncMode == mode)
                    Button {
                        store.syncMode = mode
                    } label: {
                        HStack(spacing: 6) {
                            VStack(alignment: .leading, spacing: 2) {
                                HStack(spacing: 4) {
                                    Text(mode.displayName)
                                        .font(.system(size: 11.5, weight: .semibold))
                                        .foregroundStyle(.primary)
                                        .lineLimit(1)
                                    if let badge = mode.badgeText {
                                        Text(badge)
                                            .font(.system(size: 8.5, weight: .semibold))
                                            .padding(.horizontal, 4)
                                            .padding(.vertical, 1)
                                            .background(Color(red: 0x34 / 255.0, green: 0xd3 / 255.0, blue: 0x99 / 255.0).opacity(0.22), in: Capsule())
                                            .foregroundStyle(Color(red: 0x34 / 255.0, green: 0xd3 / 255.0, blue: 0x99 / 255.0))
                                    }
                                }
                                Text(mode.subtitle)
                                    .font(.system(size: 9.5))
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                            Spacer(minLength: 2)
                            if isSelected {
                                Image(systemName: "checkmark")
                                    .font(.system(size: 11, weight: .bold))
                                    .foregroundStyle(Color(red: 0x34 / 255.0, green: 0xd3 / 255.0, blue: 0x99 / 255.0))
                            }
                        }
                        .padding(.vertical, 2)
                    }
                    .listRowBackground(
                        RoundedRectangle(cornerRadius: 10)
                            .fill(isSelected ? Color(red: 0x16 / 255.0, green: 0x26 / 255.0, blue: 0x22 / 255.0) : Color(red: 0x1c / 255.0, green: 0x1c / 255.0, blue: 0x1e / 255.0))
                            .overlay(
                                RoundedRectangle(cornerRadius: 10)
                                    .stroke(isSelected ? Color(red: 0x34 / 255.0, green: 0xd3 / 255.0, blue: 0x99 / 255.0).opacity(0.85) : Color.clear, lineWidth: 1)
                            )
                    )
                }
            } header: {
                Text("亮屏更新方式")
            } footer: {
                Text(store.syncMode == .eco ? "仅在抬腕时更新一次，落腕后自动休眠省电。" : "抬腕亮屏时自动保持最新，落腕后自动休眠省电。")
                    .font(.system(size: 9.5))
                    .foregroundStyle(.secondary)
            }
        }
        .navigationTitle("更新方式")
    }
}
