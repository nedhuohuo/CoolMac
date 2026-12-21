import AppKit
import Foundation

/// 应用生命周期代理：挂载 StatusBarController，退出前同步归还系统自动温控
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private let store = CoolMacStore()
    private var statusBarController: StatusBarController?

    func applicationDidFinishLaunching(_ notification: Notification) {
        let controller = StatusBarController(store: store)
        statusBarController = controller
        store.configureNotifications { [weak controller] pid in
            controller?.openAndHighlight(pid: pid)
        }
        store.start()
    }

    func applicationWillTerminate(_ notification: Notification) {
        store.stopForTermination()
        statusBarController?.tearDown()
        statusBarController = nil
    }
}
