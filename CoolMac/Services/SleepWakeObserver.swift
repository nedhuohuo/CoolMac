import AppKit
import Foundation

/// 监听系统休眠与唤醒通知；在主队列同步执行休眠前归还自动温控，避免异步 Task 推迟错过休眠窗口
@MainActor
final class SleepWakeObserver {
    private let onWillSleep: @MainActor () -> Void
    private let onDidWake: @MainActor () -> Void
    private var sleepToken: NSObjectProtocol?
    private var wakeToken: NSObjectProtocol?

    init(
        onWillSleep: @escaping @MainActor () -> Void,
        onDidWake: @escaping @MainActor () -> Void
    ) {
        self.onWillSleep = onWillSleep
        self.onDidWake = onDidWake
    }

    func start() {
        guard sleepToken == nil, wakeToken == nil else { return }
        let center = NSWorkspace.shared.notificationCenter
        // queue: .main 保证回调已在主线程，直接同步进入 MainActor 执行归还与清窗
        sleepToken = center.addObserver(
            forName: NSWorkspace.willSleepNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.onWillSleep()
            }
        }
        wakeToken = center.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.onDidWake()
            }
        }
    }

    func stop() {
        let center = NSWorkspace.shared.notificationCenter
        if let sleepToken {
            center.removeObserver(sleepToken)
            self.sleepToken = nil
        }
        if let wakeToken {
            center.removeObserver(wakeToken)
            self.wakeToken = nil
        }
    }
}
