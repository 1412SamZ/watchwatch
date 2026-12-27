# WatchWatch

把正在工作的 AI Agent 变成 Apple Watch 上的像素办公室小同事。

- **Apple Watch（主显示）**：原生像素办公室渲染、落腕暗屏休眠 + 抬腕唤醒防闪变、18 个可爱唤醒词循环、省电 / 均衡两档、休息区与手办柜。零密钥、零直连网络。
- **iPhone（中继端）**：仅负责局域网扫码配对、加密通道转发与缓存、向 Watch 投递最新状态。
- **macOS（状态服务）**：`watchwatch-server` 本地扫描 Agent 状态，经局域网 TLS 证书固定连接推送给 iPhone。

## 外部测试者快速开始（TestFlight）

1. 通过 **TestFlight** 安装 `WatchWatch`（iPhone 会同步安装配套 Apple Watch App）。
2. 在 Mac 上启动配套服务（任选其一）：
   - **原生菜单栏 App（推荐）**：解压 `WatchWatch-Mac-1.0.0.zip`，将 `WatchWatch.app` 拖入「应用程序」并双击打开，点右上角菜单栏手表图标扫码配对（支持「本地实时 / 演示办公室」切换与开机自启；若系统提示来源未识别，先执行 `xattr -dr com.apple.quarantine /Applications/WatchWatch.app`）。
   - **CLI / 源码方式**：`./scripts/run-lan-server.sh --scenario local` 或解压 `WatchWatch-Mac-Server-1.0.0.tar.gz` 运行 `./start.sh`。
3. 确认 Mac 与 iPhone 在同一局域网，用 iPhone **系统相机**扫描终端显示的二维码，打开 WatchWatch 完成配对。
4. 打开 Apple Watch 上的 **WatchWatch**，抬腕即可看到办公室动态。

> 未配对电脑时，Watch 端仍会展示内置示例办公室预览。

## 构建与校验

```bash
# 生成匿名 Xcode 工程（默认 1.0.0 / build 1）
python3 scripts/generate-xcodeproj.py

# 运行 G1 门禁（编译、单测、Gate 4、TLS Pin E2E）
./scripts/check-watchwatch.sh --with-xcode

# 打包 macOS 原生菜单栏 App（WatchWatch.app + zip）
./scripts/build-mac-app.sh --version 1.0.0 --build 1

# 打包 macOS CLI 服务包
./scripts/package-mac-server.sh 1.0.0
```

## App Store Connect / TestFlight 提审备注模板

- **无需账号登录**：Watch 与 iPhone 端均无需注册或登录。
- **未配对状态可体验**：Watch 启动后默认展示内置示例像素办公室画面。
- **配套 Mac 服务**：实时模式需在同一局域网的 Mac 上运行随附的 `watchwatch-server` 并扫码配对；仅使用系统 `Network.framework` / `Security.framework` 标准 TLS（`ITSAppUsesNonExemptEncryption = NO`）。

## 致谢与许可

- 像素办公室基础语义与精灵资产基于开源项目 **Pixtuoid（MIT License）**，详见 [LICENSE-pixtuoid-MIT](Assets/PixtuoidSprites/LICENSE-pixtuoid-MIT)。
- Watch 端与中继端为原生 Swift / SwiftUI 独立实现。
