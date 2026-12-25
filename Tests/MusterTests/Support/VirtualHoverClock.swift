import Foundation
@testable import Muster

/// 虚拟单调时钟：接管 `ProjectWheelController` 的悬停停留计时与等待，
/// 让“慢速横移仍保持列表”这类断言按虚拟时间精确推进，不再依赖真实的
/// `Task.sleep`——慢机器上真实等待一旦越过 210ms 保护窗口，列表就会在横移途中被切走。
/// 只接管悬停停留计时；收起延时、面板动画等其它时序仍是真实时间。
@MainActor
final class VirtualHoverClock {
    private let sleepers = SleeperTable()
    private var current: ContinuousClock.Instant

    init(start: ContinuousClock.Instant = .now) { current = start }

    /// 注入到轮盘控制器；注入后悬停停留只按 `advance` 推进。
    func install(on wheel: ProjectWheelController) {
        wheel.hoverClock = { [self] in current }
        wheel.hoverSleep = { [self] deadline in try await sleep(until: deadline) }
    }

    /// 推进虚拟时间：按到期先后唤醒悬停任务，每次都等它跑到下一个挂起点或结束，
    /// 所以返回后控制器状态已经稳定，可以直接断言。
    func advance(by duration: Duration) async {
        let target = current + duration
        // 先让刚创建的悬停任务登记它的等待，否则这次推进对它不可见。
        await settle()
        while let deadline = sleepers.nextDeadline(), deadline <= target {
            current = max(current, deadline)
            sleepers.resume(upTo: current)
            await settle()
        }
        current = max(current, target)
    }

    private func sleep(until deadline: ContinuousClock.Instant) async throws {
        if Task.isCancelled { throw CancellationError() }
        // 已到期的等待立即返回，与真实 `Task.sleep` 一致。
        guard deadline > current else { return }
        let table = sleepers
        let waiter = table.makeWaiter(deadline: deadline)
        defer { table.consume(waiter) }
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                table.attach(waiter, continuation)
            }
        } onCancel: {
            // `onCancel` 可能在主 actor 之外运行；以 `CancellationError` 唤醒与真实语义一致。
            table.cancel(waiter)
        }
    }

    /// 被唤醒的任务与测试同在主 actor 上：让出执行权，直到它安静下来——要么跑到下一个
    /// 挂起点（重新登记等待），要么结束或取消退出。
    private func settle() async {
        for _ in 0..<64 {
            let before = sleepers.activity
            await Task.yield()
            if sleepers.activity == before { return }
        }
    }
}

/// 睡眠登记表：状态全部由锁保护，因为取消回调可能在主 actor 之外运行。
private final class SleeperTable: @unchecked Sendable {
    private let lock = NSLock()
    private var pending: [Waiter] = []
    /// 每次登记、唤醒、取消或消费都会推进，用来判断任务是否又跑了下一步。
    private var ticks = 0

    final class Waiter: @unchecked Sendable {
        let deadline: ContinuousClock.Instant
        fileprivate var continuation: CheckedContinuation<Void, Error>?
        fileprivate var cancelled = false
        fileprivate var resolved = false
        fileprivate var consumed = false

        init(deadline: ContinuousClock.Instant) { self.deadline = deadline }
    }

    var activity: Int {
        lock.lock(); defer { lock.unlock() }
        return ticks
    }

    func makeWaiter(deadline: ContinuousClock.Instant) -> Waiter { Waiter(deadline: deadline) }

    func nextDeadline() -> ContinuousClock.Instant? {
        lock.lock(); defer { lock.unlock() }
        return pending.map(\.deadline).min()
    }

    func attach(_ waiter: Waiter, _ continuation: CheckedContinuation<Void, Error>) {
        lock.lock()
        ticks += 1
        guard !waiter.cancelled else {
            waiter.resolved = true
            lock.unlock()
            continuation.resume(throwing: CancellationError())
            return
        }
        waiter.continuation = continuation
        pending.append(waiter)
        lock.unlock()
    }

    func cancel(_ waiter: Waiter) {
        lock.lock()
        waiter.cancelled = true
        pending.removeAll { $0 === waiter }
        ticks += 1
        guard let continuation = waiter.continuation else {
            lock.unlock()
            return
        }
        waiter.continuation = nil
        waiter.resolved = true
        lock.unlock()
        continuation.resume(throwing: CancellationError())
    }

    func resume(upTo instant: ContinuousClock.Instant) {
        lock.lock()
        let due = pending.filter { $0.deadline <= instant }
        pending.removeAll { $0.deadline <= instant }
        var continuations: [CheckedContinuation<Void, Error>] = []
        for waiter in due {
            guard let continuation = waiter.continuation else { continue }
            waiter.continuation = nil
            waiter.resolved = true
            ticks += 1
            continuations.append(continuation)
        }
        lock.unlock()
        for continuation in continuations { continuation.resume() }
    }

    /// 由等待方在 `sleep` 返回时调用，标记这次唤醒已经被任务消费。
    func consume(_ waiter: Waiter) {
        lock.lock(); defer { lock.unlock() }
        guard waiter.resolved, !waiter.consumed else { return }
        waiter.consumed = true
        ticks += 1
    }
}
