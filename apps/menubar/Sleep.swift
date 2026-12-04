import Foundation
import IOKit.pwr_mgt

/// 「阻止系统休眠」的电源断言。
///
/// 只拦**空闲睡眠**（`PreventUserIdleSystemSleep`）：合盖、用户手动睡眠、电量告急
/// 仍然照常睡，屏幕也可以按用户设定熄灭。这样云端定时任务与远程会话不会因为
/// Mac 一段时间没人动就整台中继断线，同时不会把电池耗光。
final class SleepAssertionManager {
    /// 偏好键：和菜单栏其它开关一样放在 UserDefaults，重启后自动恢复。
    static let defaultsKey = "preventSystemSleep"

    /// 当前持有的断言；0 表示没持有。IOKit 的断言 id 本身就保证非 0。
    private var assertionID: IOPMAssertionID = 0

    var isActive: Bool { assertionID != 0 }

    /// 按偏好应用：开启时幂等获取，关闭时释放。
    /// 返回是否与请求状态一致（系统拒绝创建断言时返回 false，调用方据此提示）。
    @discardableResult
    func apply(_ enabled: Bool) -> Bool {
        enabled ? acquire() : releaseAndReport()
    }

    /// 幂等获取：已经持有就直接返回成功，避免每次进设置页都多建一条断言。
    @discardableResult
    func acquire() -> Bool {
        if assertionID != 0 { return true }
        var id: IOPMAssertionID = 0
        let reason = "Agent Bridge keeping Mac awake for remote sessions" as CFString
        let result = IOPMAssertionCreateWithName(
            kIOPMAssertionTypePreventUserIdleSystemSleep as CFString,
            IOPMAssertionLevel(kIOPMAssertionLevelOn),
            reason,
            &id
        )
        guard result == kIOReturnSuccess else { return false }
        assertionID = id
        return true
    }

    /// 幂等释放：没持有时是空操作。
    func release() {
        guard assertionID != 0 else { return }
        IOPMAssertionRelease(assertionID)
        assertionID = 0
    }

    private func releaseAndReport() -> Bool {
        release()
        return true
    }

    deinit {
        // App 退出走 applicationWillTerminate，这里只是兜底，避免断言跟着进程泄漏。
        release()
    }
}
