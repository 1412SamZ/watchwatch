import SwiftUI
#if canImport(WatchWatchCore)
import WatchWatchCore
#endif

/// Primary Watch display: crisp Pixtuoid pixel-office view + vertical/paged List, Detail, and Power stats.
struct OfficeMainView: View {
    @ObservedObject var store: WatchSessionReceiver
    @Environment(\.scenePhase) private var scenePhase
    @State private var crownValue: Double = 0
    @State private var selectedTab: Int = OfficeMainView.initialTabFromArgs()
    @State private var selectedAgent: AgentSnapshot?

    private static func initialTabFromArgs() -> Int {
        #if DEBUG
        let args = ProcessInfo.processInfo.arguments
        if let idx = args.firstIndex(of: "-wwTab"), idx + 1 < args.count {
            switch args[idx + 1] {
            case "list": return 1
            case "stats": return 2
            default: return 0
            }
        }
        #endif
        return 0
    }

    private func initialDebugAgent() -> AgentSnapshot? {
        #if DEBUG
        if ProcessInfo.processInfo.arguments.contains("-wwOpenFirstDetail") {
            return store.summary.agents.first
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
                        AgentDetailView(agent: agent, summary: store.summary)
                    }
            }
            .tag(0)
            // Page 2: Compact Agent List (tap for parent/child/tool details)
            NavigationStack {
                agentListPage
            }
            .tag(1)
            // Page 3: Power & Zero-Reinit Stats + v0/v1 Benchmark Toggle
            NavigationStack {
                statsPage
            }
            .tag(2)
        }
        .tabViewStyle(.verticalPage)
        .onAppear {
            if selectedAgent == nil, let dbg = initialDebugAgent() {
                selectedAgent = dbg
            }
        }
        .onChange(of: scenePhase) { _, phase in
            store.isSceneActive = (phase == .active)
        }
    }

    private var pixelOfficePage: some View {
        GeometryReader { geo in
            ZStack(alignment: .bottom) {
                Color(red: 0x12 / 255.0, green: 0x12 / 255.0, blue: 0x26 / 255.0)
                    .ignoresSafeArea()

                if let img = store.renderedFrame {
                    Image(decorative: img, scale: 1.0)
                        .interpolation(.none)
                        .resizable()
                        .frame(width: geo.size.width, height: geo.size.height)
                } else {
                    Text("加载像素图集")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }

                // Crisp Retina SwiftUI desk nameplates (supports real Chinese + English session titles at 0 FPS!)
                deskNameplateOverlays(layout: store.layout)

                // Minimal corner status pill (never flashes "Reconnecting / Initializing")
                VStack {
                    HStack {
                        if store.summary.isDemo {
                            Text("DEMO")
                                .font(.system(size: 8, weight: .bold, design: .monospaced))
                                .padding(.horizontal, 4)
                                .padding(.vertical, 1)
                                .background(Color.black.opacity(0.68), in: Capsule())
                                .foregroundStyle(Color(red: 0.31, green: 0.94, blue: 1.0))
                        } else if store.isStale {
                            Text(store.ageText)
                                .font(.system(size: 8, weight: .bold, design: .monospaced))
                                .padding(.horizontal, 4)
                                .padding(.vertical, 1)
                                .background(Color.black.opacity(0.68), in: Capsule())
                                .foregroundStyle(.yellow)
                        }
                        Spacer()
                    }
                    .padding(.leading, 14)
                    .padding(.top, 12)
                    Spacer()
                }

                // Crisp single-line bottom HUD inset safely away from rounded Watch corners
                HStack(spacing: 10) {
                    hudChip(systemImage: "exclamationmark.triangle.fill", count: store.summary.requiresActionCount, color: Color(red: 1.0, green: 0.84, blue: 0.27))
                    hudChip(systemImage: "circle.fill", count: store.summary.runningCount, color: Color(red: 0.34, green: 0.93, blue: 0.46))
                    hudChip(systemImage: "moon.zzz.fill", count: store.summary.idleCount, color: Color(red: 0.72, green: 0.75, blue: 0.85))
                    if store.isStale && !store.summary.isDemo {
                        Text(store.ageText)
                            .font(.system(size: 8, weight: .bold, design: .monospaced))
                            .foregroundStyle(.yellow.opacity(0.9))
                    }
                    if store.pageCount > 1 {
                        Spacer(minLength: 2)
                        Text("\(store.currentPage + 1)/\(store.pageCount)")
                            .font(.system(size: 9, weight: .semibold, design: .monospaced))
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(Color.white.opacity(0.10), in: Capsule())
                            .foregroundStyle(.white.opacity(0.9))
                    }
                }
                .padding(.horizontal, 18)
                .frame(maxWidth: .infinity)
                .frame(height: 22)
                .background(Color(red: 0x15 / 255.0, green: 0x17 / 255.0, blue: 0x22 / 255.0).opacity(0.96))
                .overlay(alignment: .top) {
                    Rectangle()
                        .fill(Color(red: 0x35 / 255.0, green: 0x3b / 255.0, blue: 0x54 / 255.0))
                        .frame(height: 1)
                }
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
                            selectedAgent = agent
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
        let lastRow = max(0, layout.rows - 1)
        let hasCornerProps = layout.canvasWidth >= 195
        return ZStack(alignment: .topLeading) {
            ForEach(layout.slots, id: \.index) { slot in
                let idx = startIdx + slot.index
                if idx < store.summary.agents.count {
                    let agent = store.summary.agents[idx]
                    let col = slot.index % max(1, layout.columns)
                    let row = slot.index / max(1, layout.columns)
                    // Keep bottom-row plaques strictly clear of the flower pot (left) and cat rug (right).
                    let minX: CGFloat = (col == 0)
                        ? ((row == lastRow && hasCornerProps) ? CGFloat(slot.deskOriginX) + 1 : 4)
                        : (w / 2 + 2)
                    let maxX: CGFloat = (col == 0)
                        ? (w / 2 - 2)
                        : ((row == lastRow && hasCornerProps) ? w - 41 : w - 4)
                    let slotMaxW = max(54, min(82, maxX - minX))
                    let centerX = max(minX + slotMaxW / 2, min(maxX - slotMaxW / 2, CGFloat(slot.deskOriginX) + 28))
                    deskNameplateView(agent: agent, maxWidth: slotMaxW)
                        .position(
                            x: centerX,
                            y: CGFloat(slot.deskOriginY) + 30.5
                        )
                }
            }
        }
        .frame(width: w, height: CGFloat(layout.canvasHeight), alignment: .topLeading)
        .allowsHitTesting(false)
    }

    private func deskNameplateView(agent: AgentSnapshot, maxWidth: CGFloat) -> some View {
        let isAlert = agent.activity.state == .requiresAction
        let isRunning = agent.activity.state == .running
        let borderColor: Color = isAlert
            ? Color(red: 1.0, green: 0.84, blue: 0.27)
            : (isRunning ? Color(red: 0.23, green: 0.56, blue: 0.31) : Color(red: 0.24, green: 0.27, blue: 0.38))
        let textColor: Color = isAlert
            ? Color(red: 1.0, green: 0.84, blue: 0.27)
            : (isRunning ? Color(red: 0.34, green: 0.93, blue: 0.46) : Color(red: 0.88, green: 0.90, blue: 0.96))

        return HStack(spacing: 2.5) {
            RoundedRectangle(cornerRadius: 1)
                .fill(providerColor(agent.sourcePrefix))
                .frame(width: 2.5, height: 8.5)
            Text(agent.deskTitle)
                .font(.system(size: 8.5, weight: .semibold))
                .foregroundStyle(textColor)
                .lineLimit(1)
                .truncationMode(.tail)
        }
        .padding(.leading, 3)
        .padding(.trailing, 4)
        .padding(.vertical, 1)
        .frame(maxWidth: maxWidth)
        .background(Color(red: 0x10 / 255.0, green: 0x12 / 255.0, blue: 0x1c / 255.0).opacity(0.96), in: RoundedRectangle(cornerRadius: 3))
        .overlay(RoundedRectangle(cornerRadius: 3).stroke(borderColor, lineWidth: 1))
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

    private func hudChip(systemImage: String, count: Int, color: Color) -> some View {
        HStack(spacing: 3) {
            Image(systemName: systemImage)
                .font(.system(size: 9, weight: .bold))
                .foregroundStyle(color)
            Text("\(count)")
                .font(.system(size: 11, weight: .bold, design: .monospaced))
                .foregroundStyle(.white)
        }
    }

    private var agentListPage: some View {
        List {
            Section("\(store.summary.machineName) · \(store.summary.agents.count)") {
                ForEach(store.summary.agents) { agent in
                    NavigationLink {
                        AgentDetailView(agent: agent, summary: store.summary)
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
                                    let children = store.summary.childCount(for: agent.id)
                                    if children > 0 {
                                        Text("↳\(children)")
                                            .font(.system(size: 9, design: .monospaced))
                                            .foregroundStyle(.cyan)
                                    }
                                }
                            }
                            Spacer()
                            Text(WatchDisplayState.formatAge(fromMs: agent.stateSinceMs, nowMs: store.summary.nowMs))
                                .font(.system(size: 10, design: .monospaced))
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            }
        }
    }

    private var statsPage: some View {
        List {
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
            Section("摘要接收") {
                LabeledContent("数据来源", value: store.summary.isDemo ? "DEMO" : "iPhone 中继")
                LabeledContent("数据距今", value: store.ageText)
                LabeledContent("已收/忽略", value: "\(store.acceptedCount)/\(store.ignoredDuplicateCount)")
                LabeledContent("视觉变更", value: "\(store.visualChangeCount)")
                if store.isStale && !store.summary.isDemo {
                    Text("中继数据暂未刷新（保留最后画面）；打开 iPhone 端即可无感续传。")
                        .font(.system(size: 10))
                        .foregroundStyle(.yellow)
                }
            }
        }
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
