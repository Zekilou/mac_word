import AppKit
import Foundation
import Observation
import SwiftUI
import WordRecitingCore

/// App-lifetime owner for the one registered chord and one transient lookup panel.
/// Preference is independent from model/study settings; registration is confirmed
/// before saving a new value. No clipboard, screen, or cross-app selection access.
@MainActor
@Observable
public final class QuickLookupController {
    public static let shared = QuickLookupController()
    static let preferenceKey = "quickLookup.shortcut.v1"

    private(set) var preference: QuickLookupShortcut
    private(set) var activeShortcut: QuickLookupShortcut?
    private(set) var warningMessage: String?
    public var isListening: Bool { activeShortcut != nil }

    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let hotKey: any QuickLookupHotKeyBinding
    @ObservationIgnored private var world: World?
    @ObservationIgnored private var panel: LookupPanel?
    @ObservationIgnored private var panelDelegate: LookupPanelDelegate?
    @ObservationIgnored private var session: QuickLookupSession?
    @ObservationIgnored private var previousApp: NSRunningApplication?
    @ObservationIgnored private weak var previousWindow: NSWindow?
    @ObservationIgnored private var isShowing = false

    init(defaults: UserDefaults = .standard,
         hotKey: any QuickLookupHotKeyBinding = CarbonQuickLookupHotKey()) {
        self.defaults = defaults
        self.hotKey = hotKey
        self.preference = defaults.string(forKey: Self.preferenceKey)
            .flatMap(QuickLookupShortcut.init(rawValue:)) ?? .defaultValue
    }

    /// Start only after the real persistent World has opened successfully.
    /// Return a warning for the first launch so a missing shortcut isn't silent.
    @discardableResult
    public func start(world: World) -> String? {
        self.world = world
        apply(preference)
        return warningMessage
    }

    func setShortcut(_ candidate: QuickLookupShortcut) {
        guard world != nil else {
            warningMessage = "学习数据库尚未就绪，无法启用快速查词。"
            return
        }
        apply(candidate)
    }

    private func apply(_ candidate: QuickLookupShortcut) {
        switch hotKey.bind(candidate, onFire: { [weak self] in self?.toggle() }) {
        case .applied:
            preference = candidate
            activeShortcut = candidate == .disabled ? nil : candidate
            warningMessage = nil
            defaults.set(candidate.rawValue, forKey: Self.preferenceKey)
        case .failed(let stage, let status):
            let fallback = activeShortcut.map { "原快捷键 \($0.label) 仍生效。" }
                ?? "当前无生效的全局快捷键。"
            warningMessage = "\(stage) \(candidate.label) 失败（系统状态 \(status)）。快捷键可能已被系统或其他应用占用；请选择其他组合。\(fallback)"
        }
    }

    private func toggle() {
        if isShowing { dismiss(restoreFocus: true) }
        else { show() }
    }

    /// Menu and settings always provide an explicit fallback, even when registration fails.
    public func show() {
        guard let world else { return }
        if isShowing, let panel {
            panel.makeKeyAndOrderFront(nil)
            return
        }

        let frontmost = NSWorkspace.shared.frontmostApplication
        let currentPID = ProcessInfo.processInfo.processIdentifier
        previousApp = frontmost?.processIdentifier == currentPID ? nil : frontmost
        previousWindow = previousApp == nil ? NSApp.keyWindow : nil

        let lookup = QuickLookupSession(world: world)
        session = lookup
        let panel = self.panel ?? makePanel()
        self.panel = panel

        // Each presentation receives a fresh query/focus state and a fresh result session.
        panel.contentViewController = NSHostingController(
            rootView: QuickLookupView(session: lookup) { [weak self] in
                self?.dismiss(restoreFocus: true)
            })
        isShowing = true
        if let screen = NSScreen.screens.first(where: { $0.frame.contains(NSEvent.mouseLocation) }) ?? NSScreen.main {
            let visible = screen.visibleFrame
            let size = panel.frame.size
            panel.setFrameOrigin(NSPoint(x: visible.midX - size.width / 2,
                                         y: visible.midY - size.height / 2))
        } else {
            panel.center()
        }
        NSApp.activate()
        panel.makeKeyAndOrderFront(nil)
    }

    private func makePanel() -> LookupPanel {
        let panel = LookupPanel(contentRect: NSRect(x: 0, y: 0, width: 540, height: 420),
                                styleMask: [.titled, .closable, .resizable, .utilityWindow],
                                backing: .buffered, defer: false)
        panel.title = "快速查词"
        panel.minSize = NSSize(width: 380, height: 260)
        panel.isFloatingPanel = true
        panel.level = .floating
        panel.hidesOnDeactivate = true
        panel.isReleasedWhenClosed = false
        panel.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
        panel.onRequestClose = { [weak self] in self?.dismiss(restoreFocus: true) }
        let delegate = LookupPanelDelegate(onExplicitClose: { [weak self] in
            self?.dismiss(restoreFocus: true)
        }, onResign: { [weak self] in
            // If the user switches away or clicks another window, do not steal focus back.
            self?.dismiss(restoreFocus: false)
        })
        panelDelegate = delegate
        panel.delegate = delegate
        return panel
    }

    private func dismiss(restoreFocus: Bool) {
        guard isShowing else { return }
        // Reset before ordering out: resign-key notifications may reenter this method.
        isShowing = false
        let appToRestore = previousApp
        let windowToRestore = previousWindow
        previousApp = nil
        previousWindow = nil
        session?.close()
        session = nil
        panel?.orderOut(nil)
        panel?.contentViewController = nil

        guard restoreFocus, NSApp.isActive else { return }
        if let appToRestore, !appToRestore.isTerminated {
            // Only explicit closure can return focus to the app we actually interrupted.
            _ = appToRestore.activate(options: [])
        } else if let windowToRestore, windowToRestore.isVisible {
            windowToRestore.makeKeyAndOrderFront(nil)
        }
    }

    public func stop() {
        dismiss(restoreFocus: false)
        hotKey.stop()
        activeShortcut = nil
        world = nil
        panel?.delegate = nil
        panel = nil
        panelDelegate = nil
    }
}

@MainActor
private final class LookupPanel: NSPanel {
    var onRequestClose: (() -> Void)?

    override func performClose(_ sender: Any?) {
        if let onRequestClose { onRequestClose() }
        else { super.performClose(sender) }
    }
}

@MainActor
private final class LookupPanelDelegate: NSObject, NSWindowDelegate {
    private let onExplicitClose: () -> Void
    private let onResign: () -> Void

    init(onExplicitClose: @escaping () -> Void, onResign: @escaping () -> Void) {
        self.onExplicitClose = onExplicitClose
        self.onResign = onResign
        super.init()
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        onExplicitClose()
        return false // Keep the reusable panel; the controller orders it out.
    }

    func windowDidResignKey(_ notification: Notification) { onResign() }
    func windowWillClose(_ notification: Notification) { onResign() }
}
