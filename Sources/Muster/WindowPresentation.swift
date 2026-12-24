import AppKit

/// 供测试按标识找到真实创建的窗口，不依赖窗口是否已经显示。
enum MusterWindowID {
    static let wheelPanel = NSUserInterfaceItemIdentifier("MusterWheelPanel")
    static let wheelFlyout = NSUserInterfaceItemIdentifier("MusterWheelFlyout")
    static let wheelNotice = NSUserInterfaceItemIdentifier("MusterWheelNotice")
    static let managementWindow = NSUserInterfaceItemIdentifier("MusterManagementWindow")
}

/// 窗口展示策略。正式运行调用 AppKit 的真实展示；测试默认注入离屏策略，
/// 只记录展示、隐藏、取 key 和激活请求，不调用 AppKit，也不弹出窗口或抢焦点。
@MainActor
struct WindowPresentation {
    var show: (NSWindow) -> Void
    var hide: (NSWindow) -> Void
    var makeKey: (NSWindow) -> Void
    var activateAndShow: (NSWindow) -> Void

    static let desktop = WindowPresentation(
        show: { $0.orderFrontRegardless() },
        hide: { $0.orderOut(nil) },
        makeKey: { $0.makeKey() },
        activateAndShow: { window in
            NSApp.activate(ignoringOtherApps: true)
            window.makeKeyAndOrderFront(nil)
        })
}

/// 打开外部目录或网站。正式运行使用 NSWorkspace；测试注入模拟实现，不启动外部 App。
@MainActor
struct ExternalOpener {
    var applicationURL: (String) -> URL?
    var openURL: (URL) -> Bool
    var openWithApplication: (URL, URL, @escaping @MainActor (Bool, String?) -> Void) -> Void

    static let workspace = ExternalOpener(
        applicationURL: { NSWorkspace.shared.urlForApplication(withBundleIdentifier: $0) },
        openURL: { NSWorkspace.shared.open($0) },
        openWithApplication: { url, app, completion in
            NSWorkspace.shared.open([url], withApplicationAt: app, configuration: NSWorkspace.OpenConfiguration()) { opened, error in
                let ok = error == nil && opened != nil
                let reason = (error as NSError?)?.localizedFailureReason
                Task { @MainActor in completion(ok, reason) }
            }
        })
}
