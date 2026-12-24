import AppKit
import Carbon.HIToolbox
import SwiftUI

/// 轮盘配置里的临时唤起设置；默认关闭，不弹系统授权。
struct WheelSummonSettingsView: View {
    @ObservedObject var store: SettingsStore
    @State private var recording = false
    @State private var permissionNotice: String?

    var body: some View {
        VStack(alignment: .leading, spacing: T.s2) {
            SettingsRow(label: L10n.t("Enable temporary summon shortcut")) {
                MiniSwitch(isOn: $store.wheelSummonEnabled, label: L10n.t("Enable temporary summon shortcut"))
            }
            if store.wheelSummonEnabled {
                Hairline()
                SettingsRow(label: L10n.t("Shortcut")) {
                    HStack(spacing: T.s2) {
                        Text(store.wheelSummonShortcut.display).font(T.mono).foregroundStyle(T.fg2)
                        Button(recording ? L10n.t("Press keys…") : L10n.t("Record shortcut")) {
                            recording.toggle()
                        }
                        .buttonStyle(PillButtonStyle(kind: .secondary))
                    }
                }
                if store.wheelSummonShortcut.conflictsWithQuickPanel {
                    Hairline()
                    Text(L10n.t("This shortcut is already used for the quick panel."))
                        .font(T.small).foregroundStyle(T.red)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, T.s3).padding(.vertical, T.s2)
                }
                if let error = store.wheelSummonError {
                    Hairline()
                    Text(error).font(T.small).foregroundStyle(T.red)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, T.s3).padding(.vertical, T.s2)
                }
            }
            if recording {
                Text(L10n.t("Press a shortcut with ⌘/⌥/⌃/⇧; Esc cancels."))
                    .font(T.micro).foregroundStyle(T.muted)
                    .padding(.horizontal, T.s3).padding(.bottom, T.s1)
            }
            Hairline()
            SettingsRow(label: L10n.t("Middle mouse button"),
                        hint: L10n.t("Mouse buttons need Input Monitoring or Accessibility permission; until granted only the shortcut works.")) {
                MiniSwitch(isOn: $store.wheelSummonMiddleButtonEnabled, label: L10n.t("Middle mouse button"))
            }
            Hairline()
            SettingsRow(label: L10n.t("Side mouse buttons")) {
                MiniSwitch(isOn: $store.wheelSummonSideButtonEnabled, label: L10n.t("Side mouse buttons"))
            }
            if let permissionNotice {
                Hairline()
                Text(permissionNotice).font(T.small).foregroundStyle(T.muted)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, T.s3).padding(.vertical, T.s2)
            }
        }
        .background(ShortcutRecorderMonitor(active: recording) { event in
            if event.keyCode == 53 {
                recording = false
                return true
            }
            let modifiers = Self.carbonModifiers(event.modifierFlags)
            guard modifiers != 0 else { return true }
            store.wheelSummonShortcut = KeyShortcut(keyCode: UInt32(event.keyCode), modifiers: modifiers)
            recording = false
            return true
        })
        .onAppear { refreshPermission() }
        .onChange(of: store.wheelSummonMiddleButtonEnabled) { _, _ in refreshPermission() }
        .onChange(of: store.wheelSummonSideButtonEnabled) { _, _ in refreshPermission() }
    }

    private static func carbonModifiers(_ flags: NSEvent.ModifierFlags) -> UInt32 {
        var value: UInt32 = 0
        if flags.contains(.control) { value |= UInt32(controlKey) }
        if flags.contains(.option) { value |= UInt32(optionKey) }
        if flags.contains(.shift) { value |= UInt32(shiftKey) }
        if flags.contains(.command) { value |= UInt32(cmdKey) }
        return value
    }

    private func refreshPermission() {
        guard store.wheelSummonMiddleButtonEnabled || store.wheelSummonSideButtonEnabled else {
            permissionNotice = nil
            return
        }
        permissionNotice = WheelSummonCoordinator.mousePermissionGranted
            ? nil
            : L10n.t("Mouse buttons need Input Monitoring or Accessibility permission; until granted only the shortcut works.")
    }
}

/// 只在用户点击录制期间安装本地按键监听，不改动其他时间或全局输入。
private struct ShortcutRecorderMonitor: NSViewRepresentable {
    let active: Bool
    let onKeyDown: (NSEvent) -> Bool

    func makeNSView(context: Context) -> MonitorView {
        let view = MonitorView()
        view.onKeyDown = onKeyDown
        view.active = active
        return view
    }

    func updateNSView(_ view: MonitorView, context: Context) {
        view.onKeyDown = onKeyDown
        view.active = active
    }

    final class MonitorView: NSView {
        var onKeyDown: ((NSEvent) -> Bool)?
        var active = false {
            didSet {
                if active, monitor == nil {
                    monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                        guard let self, let onKeyDown = self.onKeyDown else { return event }
                        return onKeyDown(event) ? nil : event
                    }
                } else if !active, let monitor {
                    NSEvent.removeMonitor(monitor)
                    self.monitor = nil
                }
            }
        }
        private var monitor: Any?

        deinit { if let monitor { NSEvent.removeMonitor(monitor) } }
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }
}
