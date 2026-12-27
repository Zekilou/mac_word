import AppKit
import SwiftUI
import WordRecitingCore
import WordRecitingUI

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.regular)
app.run()

final class AppDelegate: NSObject, NSApplicationDelegate {
    private var window: NSWindow?

    /// 安装标准主菜单（在窗口出现前完成，保证 ⌘Q/⌘W/⌘C/⌘V 从第一刻起可用）。
    /// @ai: 纯 AppKit 壳不会自动获得标准菜单；不装会让复制/粘贴/退出全部失效（见 AppMainMenu）。
    func applicationWillFinishLaunching(_ notification: Notification) {
        AppMainMenu.install()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        let visualEffectView = NSVisualEffectView()
        visualEffectView.material = .headerView
        visualEffectView.blendingMode = .behindWindow
        visualEffectView.state = .active

        let world: World
        do {
            world = try makeWorld()
        } catch {
            // Do not enter an apparently usable learning session backed by a disposable database.
            let alert = NSAlert()
            alert.alertStyle = .critical
            alert.messageText = "无法打开学习数据库"
            alert.informativeText = "为保护你的学习记录，应用不会使用临时内存数据库。请检查数据目录、磁盘空间及文件权限，必要时恢复备份，再重新打开应用。\n\n\(error.localizedDescription)"
            alert.addButton(withTitle: "退出应用")
            _ = alert.runModal()
            NSApplication.shared.terminate(nil)
            return
        }
        let hostingView = NSHostingView(rootView: ContentView(world: world))
        hostingView.translatesAutoresizingMaskIntoConstraints = false
        visualEffectView.addSubview(hostingView)
        NSLayoutConstraint.activate([
            hostingView.topAnchor.constraint(equalTo: visualEffectView.topAnchor),
            hostingView.bottomAnchor.constraint(equalTo: visualEffectView.bottomAnchor),
            hostingView.leadingAnchor.constraint(equalTo: visualEffectView.leadingAnchor),
            hostingView.trailingAnchor.constraint(equalTo: visualEffectView.trailingAnchor),
        ])

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1200, height: 800),
            styleMask: [.titled, .fullSizeContentView, .miniaturizable, .closable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        window.isMovableByWindowBackground = true
        window.contentView = visualEffectView
        window.center()
        window.makeKeyAndOrderFront(nil)
        self.window = window
    }

    /// 关闭最后一个窗口即退出应用。
    /// @ai: 本项目是单一内容窗口的应用（非文档型）。不实现此回调时，关窗后进程仍在后台运行，
    ///      而窗口实例一次性创建、没有 reopen 处理 → 用户既看不到窗口也无法再用 ⌘W 关掉它，
    ///      只能去活动监视器杀进程。
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        true
    }

    /// 点击 Dock 图标且无可见窗口时重新开窗（配合上面的「关窗即退出」，此路径用于
    /// 窗口被最小化/隐藏等仍存活的情形，保证用户点 Dock 能找回窗口）。
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag, let window {
            window.makeKeyAndOrderFront(nil)
        }
        return true
    }

    /// 退出前释放重量资源：停 llama-server 子进程 + 释放进程内模型缓存。
    /// @ai: llama.framework 的 Metal device 全局析构在 macOS 27 beta 上有竞态崩溃
    ///     （ggml_metal_rsets_free abort，exit() 全局析构与后台 residency 线程竞态）。
    ///      这里先释放模型权重 + 停子进程，减少占用与竞态窗口；backend 析构竞态是
    ///      llama.cpp 已知问题，非本应用可修，彻底解决需等 llama.cpp 适配 macOS 27。
    @MainActor
    func applicationWillTerminate(_ notification: Notification) {
        LlamaServerProcess.shared.stopIdleWatcher()
        LlamaServerProcess.shared.stop()
        LlamaModelCache.shared.releaseAll()
    }

    /// 构建持久化 World：~/Library/Application Support/wordincontxt/db.sqlite。
    /// 失败时让启动调用方处理错误；绝不能伪装成可持久化的内存学习会话。
    private func makeWorld() throws -> World {
        let dir = try AppIdentity.ensureSupportDirectory()
        return try PersistentWorldLoader.open(directory: dir)
    }
}
