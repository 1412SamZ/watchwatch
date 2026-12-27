import SwiftUI
#if canImport(WatchWatchCore)
import WatchWatchCore
#endif

/// Midnight-slate iPhone relay dashboard.
/// Watch remains the primary pixel-office display; iPhone shows clear link health,
/// stacked multi-channel endpoints, TLS pin state, collapsed diagnostics, and honest kill-resilience copy.
struct RelayStatusView: View {
    @ObservedObject var relay: RelayService
    @State private var showConnectionSettings = false
    #if DEBUG
    @State private var showDiagnostics = false
    #endif
    @State private var showFullFingerprint = false
    @State private var showResetConfirm = false

    private let bg = Color(red: 0x0e / 255.0, green: 0x10 / 255.0, blue: 0x18 / 255.0)
    private let cardBg = Color(red: 0x17 / 255.0, green: 0x1a / 255.0, blue: 0x26 / 255.0)
    private let cardBorder = Color(red: 0x2a / 255.0, green: 0x30 / 255.0, blue: 0x46 / 255.0)
    private let amber = Color(red: 1.0, green: 0.84, blue: 0.27)
    private let emerald = Color(red: 0.34, green: 0.93, blue: 0.46)
    private let slateText = Color(red: 0.70, green: 0.73, blue: 0.84)

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 14) {
                    heroStatusCard
                    primaryActionButton
                    connectionCard
                    #if DEBUG
                    diagnosticsCard
                    #endif
                    backgroundNoteCard
                    resetButton
                }
                .padding(.horizontal, 16)
                .padding(.top, 8)
                .padding(.bottom, 28)
            }
            .background(bg.ignoresSafeArea())
            .navigationTitle("WatchWatch")
            .confirmationDialog(
                "确认重置配对？",
                isPresented: $showResetConfirm,
                titleVisibility: .visible
            ) {
                Button("清除配对信息与缓存", role: .destructive) {
                    relay.resetPairing()
                }
                Button("取消", role: .cancel) {}
            } message: {
                Text("会清空已保存的电脑地址、安全凭证与缓存，之后需重新扫码配对。")
            }
        }
    }

    private var heroStatusCard: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .center, spacing: 10) {
                ZStack {
                    Circle()
                        .fill(beaconColor.opacity(0.20))
                        .frame(width: 18, height: 18)
                    Circle()
                        .fill(beaconColor)
                        .frame(width: 9, height: 9)
                }
                VStack(alignment: .leading, spacing: 2) {
                    Text(heroTitle)
                        .font(.headline)
                        .foregroundStyle(.white)
                    Text("\(relay.activeHost):\(relay.portText) · \(relay.useTLS ? "安全连接" : "本地直连")")
                        .font(.caption.monospaced())
                        .foregroundStyle(slateText)
                        .lineLimit(1)
                }
                Spacer()
                if relay.dataAgeLabel != "--" {
                    Text("\(relay.dataAgeLabel) 前")
                        .font(.caption2.monospaced().bold())
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(Color.white.opacity(0.08), in: Capsule())
                        .foregroundStyle(relay.isConnected ? emerald : amber)
                }
            }

            // 3-up Watch office summary strip with uniform SF Symbols & baseline
            HStack(spacing: 10) {
                kpiTile(title: "待处理", systemImage: "exclamationmark.triangle.fill", value: relay.latestSummary?.requiresActionCount ?? 0, tint: amber)
                kpiTile(title: "运行中", systemImage: "circle.fill", value: relay.latestSummary?.runningCount ?? 0, tint: emerald)
                kpiTile(title: "空闲", systemImage: "moon.zzz.fill", value: relay.latestSummary?.idleCount ?? 0, tint: slateText)
            }

            HStack(spacing: 8) {
                statusPill(
                    icon: "applewatch",
                    text: relay.watchPaired && relay.watchInstalled ? "手表已装" : (relay.watchPaired ? "待装手表" : "未配对"),
                    active: relay.watchPaired && relay.watchInstalled
                )
                statusPill(
                    icon: relay.watchReachable ? "dot.radiowaves.left.and.right" : "tray.and.arrow.down",
                    text: relay.watchReachable ? "手表直达" : "后台投递",
                    active: relay.watchReachable
                )
                Spacer()
                #if DEBUG
                if let s = relay.latestSummary {
                    Text("seq \(s.seq)")
                        .font(.caption2.monospaced())
                        .foregroundStyle(slateText)
                }
                #endif
            }

            // Only show amber/orange error strip when an ENTIRE candidate cycle fails.
            if let err = relay.lastError, !err.isEmpty {
                HStack(alignment: .top, spacing: 6) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.caption)
                        .foregroundStyle(.orange)
                    Text(err)
                        .font(.caption)
                        .foregroundStyle(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 10))
            }
        }
        .padding(16)
        .background(cardBg, in: RoundedRectangle(cornerRadius: 18))
        .overlay(RoundedRectangle(cornerRadius: 18).stroke(cardBorder, lineWidth: 1))
    }

    private var heroTitle: String {
        if relay.isConnected { return "已连接 · \(relay.activeChannelLabel)" }
        if relay.isSwitchingChannel { return "切换备用通道中…" }
        if relay.lastError != nil { return "暂未连上电脑" }
        return "正在连接\(relay.activeChannelLabel)…"
    }

    private var beaconColor: Color {
        if relay.isConnected { return emerald }
        if relay.isSwitchingChannel { return amber }
        if relay.lastError != nil { return .orange }
        return amber.opacity(0.85)
    }

    private func kpiTile(title: String, systemImage: String, value: Int, tint: Color) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 4) {
                Image(systemName: systemImage)
                    .font(.system(size: 10, weight: .bold))
                    .foregroundStyle(tint)
                Text(title)
                    .font(.caption2)
                    .foregroundStyle(slateText)
            }
            Text("\(value)")
                .font(.title3.monospacedDigit().bold())
                .foregroundStyle(.white)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 9)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.black.opacity(0.24), in: RoundedRectangle(cornerRadius: 12))
    }

    private func statusPill(icon: String, text: String, active: Bool) -> some View {
        HStack(spacing: 4) {
            Image(systemName: icon)
                .font(.caption2)
            Text(text)
                .font(.caption2.weight(.medium))
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .background((active ? emerald : Color.white).opacity(active ? 0.14 : 0.07), in: Capsule())
        .foregroundStyle(active ? emerald : slateText)
    }

    private var primaryActionButton: some View {
        Button {
            relay.connect(advanceEndpoint: false)
        } label: {
            Label("重新连接", systemImage: "arrow.triangle.2.circlepath")
                .font(.subheadline.weight(.semibold))
                .frame(maxWidth: .infinity)
                .padding(.vertical, 12)
        }
        .buttonStyle(.borderedProminent)
        .tint(Color(red: 0x3b / 255.0, green: 0x82 / 255.0, blue: 0xf6 / 255.0))
    }

    private var connectionCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            Button {
                withAnimation(.easeInOut(duration: 0.2)) {
                    showConnectionSettings.toggle()
                }
            } label: {
                HStack {
                    Label("连接与安全", systemImage: "network")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.white)
                    Spacer()
                    Text(relay.useTLS ? "加密 \(shortPinCompact(relay.pinnedFingerprintHex))" : "本地")
                        .font(.caption2.monospaced())
                        .foregroundStyle(relay.useTLS ? emerald : amber)
                    Image(systemName: showConnectionSettings ? "chevron.up" : "chevron.down")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(slateText)
                }
            }
            .buttonStyle(.plain)

            // Stacked channel rows (never clips on narrow phones, clear active dot!)
            VStack(spacing: 6) {
                ForEach(relay.candidateHosts, id: \.self) { h in
                    let isActive = (h.caseInsensitiveCompare(relay.activeHost) == .orderedSame && relay.isConnected)
                    HStack(spacing: 8) {
                        Circle()
                            .fill(isActive ? emerald : slateText.opacity(0.4))
                            .frame(width: 6, height: 6)
                        Text(RelayEndpointPlan.channelLabel(for: h))
                            .font(.caption.weight(.medium))
                            .foregroundStyle(isActive ? .white : slateText)
                        Spacer()
                        Text(h)
                            .font(.caption.monospaced())
                            .foregroundStyle(isActive ? emerald : slateText)
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 7)
                    .background((isActive ? emerald : Color.white).opacity(isActive ? 0.10 : 0.05), in: RoundedRectangle(cornerRadius: 10))
                }
            }

            if showConnectionSettings {
                Divider().overlay(cardBorder)
                labeledField("主地址", placeholder: "例如 192.168.1.10", text: $relay.host)
                labeledField("备用地址", placeholder: "可选，多个地址用逗号分隔", text: $relay.fallbackHostsText)
                labeledField("端口", placeholder: "47822", text: $relay.portText, keyboard: .numberPad)

                Toggle(isOn: $relay.useTLS) {
                    Text("局域网安全校验")
                        .font(.subheadline)
                        .foregroundStyle(.white)
                }
                .tint(emerald)

                if relay.useTLS {
                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Text("设备配对指纹")
                                .font(.caption)
                                .foregroundStyle(slateText)
                            Spacer()
                            Button(showFullFingerprint ? "收起" : "完整查看") {
                                showFullFingerprint.toggle()
                            }
                            .font(.caption2)
                            .foregroundStyle(Color.cyan)
                        }
                        if showFullFingerprint {
                            TextField("64 位 hex 指纹", text: Binding(
                                get: { relay.pinnedFingerprintHex },
                                set: { relay.saveStoredPin($0) }
                            ), axis: .vertical)
                            .font(.caption2.monospaced())
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .padding(8)
                            .background(Color.black.opacity(0.28), in: RoundedRectangle(cornerRadius: 8))
                        } else {
                            Text(shortPin(relay.pinnedFingerprintHex))
                                .font(.caption.monospaced())
                                .foregroundStyle(.white.opacity(0.9))
                                .padding(8)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .background(Color.black.opacity(0.28), in: RoundedRectangle(cornerRadius: 8))
                        }
                    }
                }
            }

            if !relay.discoveredServices.isEmpty {
                Text("附近电脑：\(relay.discoveredServices.joined(separator: "、"))")
                    .font(.caption2)
                    .foregroundStyle(slateText)
            }
        }
        .padding(16)
        .background(cardBg, in: RoundedRectangle(cornerRadius: 18))
        .overlay(RoundedRectangle(cornerRadius: 18).stroke(cardBorder, lineWidth: 1))
    }

    #if DEBUG
    private var diagnosticsCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            Button {
                withAnimation(.easeInOut(duration: 0.2)) {
                    showDiagnostics.toggle()
                }
            } label: {
                HStack {
                    Label("诊断与调试", systemImage: "waveform.path.ecg")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.white)
                    Spacer()
                    Text("重连 \(relay.falseReconnectCount) · 重置 \(relay.sessionReinitCount)")
                        .font(.caption2.monospaced())
                        .foregroundStyle((relay.falseReconnectCount == 0 && relay.sessionReinitCount == 0) ? emerald : amber)
                    Image(systemName: showDiagnostics ? "chevron.up" : "chevron.down")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(slateText)
                }
            }
            .buttonStyle(.plain)

            if showDiagnostics {
                Divider().overlay(cardBorder)
                LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], spacing: 8) {
                    statCell("本次收包", "\(relay.appliedCount)")
                    statCell("Watch 推送", "\(relay.watchPushCount)")
                    statCell("物理静默续传", "\(relay.physicalResumeCount)")
                    statCell("忽略旧/乱序", "\(relay.ignoredStaleCount)")
                    statCell("误触发重连", "\(relay.falseReconnectCount)", highlightZero: true)
                    statCell("会话重初始化", "\(relay.sessionReinitCount)", highlightZero: true)
                }
                Button {
                    relay.pushDemoSnapshotToWatch()
                } label: {
                    Label("推送演示快照到 Watch", systemImage: "applewatch.radiowaves.left.and.right")
                        .font(.caption.weight(.semibold))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 9)
                }
                .buttonStyle(.bordered)
                .tint(slateText)
            }
        }
        .padding(16)
        .background(cardBg, in: RoundedRectangle(cornerRadius: 18))
        .overlay(RoundedRectangle(cornerRadius: 18).stroke(cardBorder, lineWidth: 1))
    }
    #endif

    private func labeledField(
        _ title: String,
        placeholder: String,
        text: Binding<String>,
        keyboard: UIKeyboardType = .default
    ) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title)
                .font(.caption)
                .foregroundStyle(slateText)
            TextField(placeholder, text: text)
                .font(.subheadline.monospaced())
                .keyboardType(keyboard)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .padding(.horizontal, 10)
                .padding(.vertical, 8)
                .background(Color.black.opacity(0.28), in: RoundedRectangle(cornerRadius: 8))
        }
    }

    private func shortPin(_ pin: String) -> String {
        guard pin.count > 16 else { return pin.isEmpty ? "未配置（请扫码配对）" : pin }
        return "\(pin.prefix(10)) ··· \(pin.suffix(10))"
    }

    private func shortPinCompact(_ pin: String) -> String {
        guard pin.count >= 8 else { return pin.isEmpty ? "未配" : pin }
        return "\(pin.prefix(4))…\(pin.suffix(4))"
    }

    private func statCell(_ label: String, _ value: String, highlightZero: Bool = false) -> some View {
        HStack {
            Text(label)
                .font(.caption)
                .foregroundStyle(slateText)
            Spacer()
            Text(value)
                .font(.caption.monospacedDigit().bold())
                .foregroundStyle(highlightZero && value == "0" ? emerald : .white)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(Color.black.opacity(0.22), in: RoundedRectangle(cornerRadius: 10))
    }

    private var backgroundNoteCard: some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "info.circle")
                .font(.caption)
                .foregroundStyle(slateText)
                .padding(.top, 1)
            Text("手机退到后台后仍会按需为手表取回最新动态，手表落腕息屏后自动休眠省电。若手动上滑关闭了手机 App，手表会保留上次画面，重新打开即可恢复。")
                .font(.caption2)
                .foregroundStyle(slateText)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(cardBg.opacity(0.65), in: RoundedRectangle(cornerRadius: 12))
    }

    private var resetButton: some View {
        Button(role: .destructive) {
            showResetConfirm = true
        } label: {
            Text("重置配对")
                .font(.footnote.weight(.medium))
                .foregroundStyle(Color.red.opacity(0.85))
                .padding(.vertical, 8)
                .padding(.horizontal, 18)
        }
        .buttonStyle(.plain)
        .padding(.top, 2)
    }
}
