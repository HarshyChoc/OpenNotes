import UIKit

@MainActor enum DeviceShortcutRouter {
    enum Target: String, Identifiable { case report, recovery; var id: String { rawValue } }
    static let requested = Notification.Name("OpenNotesDeviceShortcutRequested")
    private static let key = "opennotes.pendingShortcut"
    static func install() {
        UIApplication.shared.shortcutItems = [
            UIApplicationShortcutItem(type: "build.opennotes.ios.report", localizedTitle: "Report a problem", localizedSubtitle: nil, icon: .init(systemImageName: "ladybug"), userInfo: nil),
            UIApplicationShortcutItem(type: "build.opennotes.ios.recovery", localizedTitle: "Recover failed notes", localizedSubtitle: nil, icon: .init(systemImageName: "arrow.clockwise"), userInfo: nil)
        ]
    }
    @discardableResult static func receive(_ shortcut: UIApplicationShortcutItem) -> Bool {
        let prefix = "build.opennotes.ios."
        guard shortcut.type.hasPrefix(prefix), let target = Target(rawValue: String(shortcut.type.dropFirst(prefix.count))) else { return false }
        UserDefaults.standard.set(target.rawValue, forKey: key)
        NotificationCenter.default.post(name: requested, object: nil)
        return true
    }
    static func consume() -> Target? {
        guard let raw = UserDefaults.standard.string(forKey: key), let target = Target(rawValue: raw) else { return nil }
        UserDefaults.standard.removeObject(forKey: key)
        return target
    }
}

final class DeviceShortcutSceneDelegate: NSObject, UIWindowSceneDelegate {
    func scene(_ scene: UIScene, willConnectTo session: UISceneSession, options: UIScene.ConnectionOptions) {
        if let shortcut = options.shortcutItem { DeviceShortcutRouter.receive(shortcut) }
    }
    func windowScene(_ windowScene: UIWindowScene, performActionFor shortcutItem: UIApplicationShortcutItem,
                     completionHandler: @escaping (Bool) -> Void) {
        completionHandler(DeviceShortcutRouter.receive(shortcutItem))
    }
}
