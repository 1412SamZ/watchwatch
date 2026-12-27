import AppKit
import CoreImage
import SwiftUI

final class MacAppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        _ = MacServerController.shared
    }

    func applicationWillTerminate(_ notification: Notification) {
        MainActor.assumeIsolated {
            MacServerController.shared.shutdownForAppTermination()
        }
    }
}

@main
struct WatchWatchMacApp: App {
    @NSApplicationDelegateAdaptor(MacAppDelegate.self) private var appDelegate
    @ObservedObject private var controller = MacServerController.shared

    var body: some Scene {
        MenuBarExtra {
            MenuBarPopoverView(controller: controller)
                .onAppear {
                    controller.setPopoverOpen(true)
                }
                .onDisappear {
                    controller.setPopoverOpen(false)
                }
        } label: {
            Image(systemName: menuBarSymbolName)
                .symbolRenderingMode(.hierarchical)
        }
        .menuBarExtraStyle(.window)
    }

    private var menuBarSymbolName: String {
        if !controller.isRunning {
            return "applewatch.slash"
        }
        return controller.connectedClients > 0 ? "applewatch.radiowaves.left.and.right" : "applewatch"
    }
}

private struct MenuBarPopoverView: View {
    @ObservedObject var controller: MacServerController
    @State private var copiedHint = false
    @State private var confirmRotate = false

    private let emerald = Color(red: 0.20, green: 0.83, blue: 0.60)
    private let amber = Color(red: 0.98, green: 0.72, blue: 0.22)

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            headerRow
            statusCard
            modePicker
            pairingCard
            footerRow
        }
        .padding(14)
        .frame(width: 316)
        .confirmationDialog("重新生成配对证书？", isPresented: $confirmRotate, titleVisibility: .visible) {
            Button("重新生成并重启服务", role: .destructive) {
                controller.rotateCertificate()
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("重新生成后，已配对的 iPhone 需要重新扫码。")
        }
    }

    private var headerRow: some View {
        HStack(spacing: 8) {
            Circle()
                .fill(statusDotColor)
                .frame(width: 8, height: 8)
            Text("WatchWatch")
                .font(.headline)
            Text("v1.0.0")
                .font(.caption2.monospaced())
                .foregroundStyle(.secondary)
            Spacer()
            Button(controller.isRunning ? "停止" : "启动") {
                if controller.isRunning {
                    controller.stop()
                } else {
                    controller.start()
                }
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.small)
            .tint(controller.isRunning ? .secondary : emerald)
        }
    }

    private var statusCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(statusHeadline)
                    .font(.subheadline.weight(.medium))
                Spacer()
                if let id = controller.identity {
                    Text("\(id.primaryHost):\(id.port)")
                        .font(.caption2.monospaced())
                        .foregroundStyle(.secondary)
                }
            }

            if let err = controller.lastError, !err.isEmpty {
                Text(err)
                    .font(.caption)
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            } else if controller.scenario == .local {
                if controller.sourceCounts.isEmpty {
                    HStack(spacing: 6) {
                        Text("暂未识别到活跃工具会话，可先切到「演示办公室」体验。")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                } else {
                    HStack(spacing: 6) {
                        Text("已识别 \(controller.detectedAgentCount) 个会话")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Spacer()
                        Button {
                            controller.refreshSourcesNow()
                        } label: {
                            Image(systemName: "arrow.clockwise")
                                .font(.caption2)
                        }
                        .buttonStyle(.plain)
                        .foregroundStyle(.secondary)
                    }
                    HStack(spacing: 6) {
                        ForEach(controller.sourceCounts) { src in
                            Text("\(src.name) · \(src.count)")
                                .font(.caption2.weight(.medium))
                                .padding(.horizontal, 7)
                                .padding(.vertical, 2)
                                .background(Color.primary.opacity(0.08), in: Capsule())
                        }
                    }
                }
            } else {
                Text("正在推送演示办公室画面，方便随时体验手表效果。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 10))
    }

    private var modePicker: some View {
        Picker("模式", selection: $controller.scenario) {
            ForEach(MacServerScenario.allCases) { m in
                Text(m.displayName).tag(m)
            }
        }
        .pickerStyle(.segmented)
        .labelsHidden()
    }

    private var pairingCard: some View {
        VStack(spacing: 8) {
            if let qr = qrImage {
                Image(nsImage: qr)
                    .interpolation(.none)
                    .resizable()
                    .frame(width: 184, height: 184)
                    .padding(10)
                    .background(Color.white, in: RoundedRectangle(cornerRadius: 12))
                Text("用 iPhone 系统相机扫码配对（手表无需密钥）")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            } else {
                Text("正在准备配对二维码…")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .frame(height: 120)
            }

            HStack(spacing: 8) {
                Button {
                    controller.copyPairingURL()
                    copiedHint = true
                    Task { @MainActor in
                        try? await Task.sleep(for: .seconds(1.6))
                        copiedHint = false
                    }
                } label: {
                    Label(copiedHint ? "已复制" : "复制配对链接", systemImage: copiedHint ? "checkmark" : "doc.on.doc")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(controller.identity == nil)

                Button("重签证书") {
                    confirmRotate = true
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(10)
        .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 10))
    }

    private var footerRow: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Toggle("开机自启", isOn: Binding(
                    get: { controller.launchAtLoginEnabled },
                    set: { controller.setLaunchAtLogin($0) }
                ))
                .toggleStyle(.checkbox)
                .font(.caption)
                Spacer()
                Button("退出") {
                    NSApp.terminate(nil)
                }
                .buttonStyle(.plain)
                .font(.caption)
                .foregroundStyle(.secondary)
            }
            if let note = controller.launchAtLoginNote {
                Text(note)
                    .font(.caption2)
                    .foregroundStyle(.orange)
            }
        }
    }

    private var statusDotColor: Color {
        if !controller.isRunning { return .gray }
        if controller.scanHealthy == false { return amber }
        return emerald
    }

    private var statusHeadline: String {
        if !controller.isRunning { return "已停止" }
        if controller.scanHealthy == false { return "运行中 · 扫描异常" }
        if controller.connectedClients > 0 { return "运行中 · iPhone 已连接" }
        return "运行中 · 等待配对"
    }

    private var qrImage: NSImage? {
        guard let payload = controller.identity?.pairingURLString,
              let data = payload.data(using: .utf8),
              let filter = CIFilter(name: "CIQRCodeGenerator") else {
            return nil
        }
        filter.setValue(data, forKey: "inputMessage")
        filter.setValue("M", forKey: "inputCorrectionLevel")
        guard let output = filter.outputImage else { return nil }
        let scaled = output.transformed(by: CGAffineTransform(scaleX: 8, y: 8))
        let ctx = CIContext()
        guard let cg = ctx.createCGImage(scaled, from: scaled.extent) else { return nil }
        return NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
    }
}
