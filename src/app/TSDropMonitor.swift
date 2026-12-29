// 独立收件进程，仅在主隧道运行时展示系统浮窗。
import SwiftUI

@main
@MainActor
final class TSDropMonitor {
    private let window: UIWindow
    private let transfer: TSFileTransfer
    private let clips = TSClipMonitor()
    private var pending: TSDropBatch?
    private var muted: Set<TSDropFile> = []
    private var mutedID: String?
    private var decision: Bool?

    // 使用与主程序同目录的 CLI。
    private init(_ window: UIWindow) {
        self.window = window
        let directory = URL(fileURLWithPath: CommandLine.arguments[0]).deletingLastPathComponent()
        transfer = TSFileTransfer(executable: directory.appendingPathComponent("tailscale").path)
    }

    // 进程持有唯一窗口锁，锁屏时立即撤下卡片并放弃旧决定。
    static func main() {
        guard let group = TSShareState.container,
              let lock = try? TSAccountLease(file: group.appendingPathComponent(TSDropBatch.windowLock), exclusive: true) else { return }
        var monitor: TSDropMonitor?
        let result = withExtendedLifetime(lock) {
            tsdrprn { window, unlocked in
                if monitor == nil {
                    let instance = TSDropMonitor(window)
                    monitor = instance
                    instance.clips.start()
                    Task { await instance.mntr() }
                } else if unlocked { monitor?.clips.reload() }
                if !unlocked {
                    monitor?.clips.pause(clear: false)
                    monitor?.hd()
                }
            }
        }
        exit(result)
    }

    // 每轮只发一个等待请求，断开隧道或切换至认证进程后退出。
    private func mntr() async {
        while let state = try? TSShareState.load(), state.socket == TSLocalAPI.defaultSocketPath(),
              state.account.isActive, !state.account.isExpired, FileManager.default.fileExists(atPath: state.socket) {
            do {
                guard try await TSDropBatch.cnnctd(state.socket) else { break }
                if tsnlckd() {
                    if let batch = try await TSDropBatch.rqst(state, wait: true) {
                        if tsnlckd(), mutedID != state.account.id || muted != Set(batch.files) {
                            await prmt(batch)
                        }
                    } else {
                        muted.removeAll()
                        mutedID = nil
                    }
                }
            } catch {
                TSLogs.trace("inbox check failed code=\((error as NSError).code)", in: nil)
            }
            try? await Task.sleep(nanoseconds: tsnlckd() ? 1_000_000_000 : 4_000_000_000)
        }
        hd()
        exit(EXIT_SUCCESS)
    }

    // 同一时刻只展示一批，超时保留原件，可在文件页再次确认。
    private func prmt(_ batch: TSDropBatch) async {
        let state = batch.source
        TSLogs.trace("inbox offer count=\(batch.files.count)", in: nil)
        pending = batch
        decision = nil
        let card = TSDropCard(files: batch.files) { [weak self] accept in self?.pck(accept) }
            .environment(\.scenePhase, .active)
        shw(card, interactive: true)
        let deadline = ProcessInfo.processInfo.systemUptime + 45
        while pending != nil {
            try? await Task.sleep(nanoseconds: 500_000_000)
            guard pending != nil else { break }
            guard tsnlckd(), let current = try? TSShareState.load(), batch.mtchs(current),
                  FileManager.default.fileExists(atPath: state.socket) else { hd(); return }
            if ProcessInfo.processInfo.systemUptime >= deadline {
                muted = Set(batch.files)
                mutedID = state.account.id
                hd()
                return
            }
        }
        guard let accepted = decision else { return }
        // 短操作不闪窗，较慢的本地保存沿用原 HUD 材质，不拦截触摸。
        let started = ProcessInfo.processInfo.systemUptime
        var shown = false
        while transfer.busy {
            if accepted, !shown, ProcessInfo.processInfo.systemUptime - started >= 1,
               tsnlckd(), let current = try? TSShareState.load(), batch.mtchs(current) {
                shown = true
                shw(TSFileProgressView(transfer: transfer).frame(maxWidth: 288)
                    .padding(TSTheme.margin).background(TSDropGlass()), interactive: false)
            }
            try? await Task.sleep(nanoseconds: 250_000_000)
        }
        if shown { hd() }
        notify_post(TSDropBatch.changed)
        let success = transfer.resolved
        if !success {
            muted = Set(batch.files)
            mutedID = state.account.id
        } else {
            muted.removeAll()
            mutedID = nil
        }
        guard tsnlckd(), let current = try? TSShareState.load(), batch.mtchs(current) else { return }
        if accepted, success, let directory = transfer.received, await TSDropBatch.shwfls(directory) { return }
        let title = TSLocalization.tr(success ? (accepted ? "Accepted" : "Declined") : "Try again")
        let feedback = Text(title).font(TSTheme.menuFont)
            .padding(TSTheme.margin)
            .background(TSDropGlass())
        shw(feedback, interactive: false)
        try? await Task.sleep(nanoseconds: 1_500_000_000)
        hd()
    }

    // 只消费一次选择，再由传输层在账户锁内核对原生 Profile。
    private func pck(_ accept: Bool) {
        guard let batch = pending, tsnlckd(), let current = try? TSShareState.load(), batch.mtchs(current) else { hd(); return }
        hd()
        decision = accept
        transfer.configure(account: current.account, socketPath: current.socket, downloads: TSDropBatch.downloads, history: TSDropBatch.history)
        transfer.rslv(batch, accept: accept)
    }

    // 把现有 SwiftUI 视图挂到托管的安全窗口。
    private func shw<V: View>(_ content: V, interactive: Bool) {
        let controller = UIHostingController(rootView: content.tsthm())
        controller.view.backgroundColor = .clear
        window.rootViewController = controller
        tsdrpshw(true, interactive)
    }

    // 关闭窗口后清空文件名和点击目标。
    private func hd() {
        tsdrpshw(false, false)
        pending = nil
        window.rootViewController = nil
    }
}
