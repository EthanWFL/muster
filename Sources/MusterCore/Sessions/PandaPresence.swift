import Foundation

/// 桌面熊猫的 Agent 状态，只根据 Muster 已确认的数据推导。
/// 活动来自受管会话扫描，待处理来自会话库标注；「刚停下」只表示运行中的会话变为空闲，
/// 不代表任务真正完成。受管会话目前没有可靠的执行失败信号（transcript 只解码会话 ID、
/// 目录和时间，进程扫描只有存活状态），因此失败只接受显式确证，不做猜测。
public struct PandaPresence: Equatable, Sendable {
    public enum Phase: Equatable, Sendable {
        case inactive   // 无活动
        case working    // 开始或正在工作
        case completed  // 刚停下（短暂）
        case pending    // 有待处理
        case failed     // 确有执行异常（短暂）
    }

    public struct Transition: Equatable, Sendable {
        public var phase: Phase
        public var startedWork = false
        public var finishedWork = false
        public var failed = false
        public var pending = 0
    }

    /// 长时间空闲后闭眼休息的阈值。
    public let restAfter: TimeInterval
    /// 「刚停下」与「确证失败」各自保留的短暂提示时长。
    public let noticeDuration: TimeInterval

    public private(set) var phase: Phase = .inactive
    public private(set) var pending = 0
    public private(set) var resting = false
    public private(set) var idleSince: Date?
    private var previousRunning: Set<String> = []
    private var completedUntil: Date?
    private var failedUntil: Date?

    public init(restAfter: TimeInterval = 300, noticeDuration: TimeInterval = 3) {
        self.restAfter = restAfter
        self.noticeDuration = noticeDuration
    }

    /// 下一次需要刷新状态的时刻：短暂提示结束，或空闲进入休息。
    public var nextDeadline: Date? {
        var dates: [Date] = []
        if let completedUntil { dates.append(completedUntil) }
        if let failedUntil { dates.append(failedUntil) }
        if !resting, completedUntil == nil, failedUntil == nil, phase == .inactive, let idleSince {
            dates.append(idleSince.addingTimeInterval(restAfter))
        }
        return dates.min()
    }

    @discardableResult
    public mutating func update(sessions: [Session], pending: Int, now: Date) -> Transition {
        let live = sessions.filter { $0.state != .ended }
        let running = Set(live.filter { $0.hasTranscript && $0.state == .running }.map(\.key))
        let idle = Set(live.filter { $0.hasTranscript && $0.state == .idle }.map(\.key))
        let started = !running.isEmpty && previousRunning.isEmpty
        let finished = !previousRunning.subtracting(running).isDisjoint(with: idle)
        previousRunning = running
        self.pending = max(0, pending)
        if finished { completedUntil = now.addingTimeInterval(noticeDuration) }
        if let end = completedUntil, now >= end { completedUntil = nil }
        if let end = failedUntil, now >= end { failedUntil = nil }
        let active = !running.isEmpty || self.pending > 0 || completedUntil != nil || failedUntil != nil
        if active {
            idleSince = nil
            resting = false
        } else {
            if let latest = live.map(\.lastActivityAt).max().map({ min($0, now) }) {
                idleSince = latest
            } else if idleSince == nil {
                idleSince = now
            }
            resting = now.timeIntervalSince(idleSince ?? now) >= restAfter
        }
        phase = currentPhase(working: !running.isEmpty)
        return Transition(phase: phase, startedWork: started, finishedWork: finished, failed: false, pending: self.pending)
    }

    /// 只有确证的执行异常才摇头；受管会话数据没有可靠信号，所以不存在自动推断。
    @discardableResult
    public mutating func confirmFailure(now: Date) -> Transition {
        failedUntil = now.addingTimeInterval(noticeDuration)
        phase = .failed
        return Transition(phase: .failed, startedWork: false, finishedWork: false, failed: true, pending: pending)
    }

    private func currentPhase(working: Bool) -> Phase {
        if failedUntil != nil { return .failed }
        if working { return .working }
        if completedUntil != nil { return .completed }
        if pending > 0 { return .pending }
        return .inactive
    }
}
