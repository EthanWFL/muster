import Foundation
import Testing
@testable import MusterCore

@Suite struct PandaPresenceTests {
    private func expectClose(_ date: Date?, _ expected: Date, sourceLocation: SourceLocation = #_sourceLocation) {
        guard let date else {
            Issue.record("Expected a deadline near \(expected)", sourceLocation: sourceLocation)
            return
        }
        #expect(abs(date.timeIntervalSince(expected)) < 0.001, sourceLocation: sourceLocation)
    }

    private func session(_ id: String, _ state: SessionState, minutesAgo: TimeInterval = 0,
                         now: Date, agent: AgentKind = .claude, cwd: String = "/tmp/p") -> Session {
        Session(id: id, agent: agent, cwd: cwd, startedAt: now,
                lastActivityAt: now.addingTimeInterval(-minutesAgo * 60), state: state)
    }

    @Test func workStartLiftsOnceAndStoppingOnlyBlinksOnce() {
        let now = Date()
        var presence = PandaPresence(restAfter: 300, noticeDuration: 3)
        let idle = session("a", .idle, minutesAgo: 10, now: now)
        var transition = presence.update(sessions: [idle], pending: 0, now: now)
        #expect(transition.phase == .inactive && !transition.startedWork && !transition.finishedWork)
        #expect(presence.pending == 0)

        let running = session("a", .running, now: now)
        transition = presence.update(sessions: [running], pending: 0, now: now.addingTimeInterval(1))
        #expect(transition.phase == .working && transition.startedWork && !transition.finishedWork)
        transition = presence.update(sessions: [running], pending: 0, now: now.addingTimeInterval(2))
        #expect(transition.phase == .working && !transition.startedWork)

        let stopped = session("a", .idle, now: now)
        transition = presence.update(sessions: [stopped], pending: 0, now: now.addingTimeInterval(3))
        #expect(transition.phase == .completed && transition.finishedWork)
        expectClose(presence.nextDeadline, now.addingTimeInterval(6))
        transition = presence.update(sessions: [stopped], pending: 0, now: now.addingTimeInterval(4))
        #expect(transition.phase == .completed && !transition.finishedWork)
        transition = presence.update(sessions: [stopped], pending: 0, now: now.addingTimeInterval(7))
        #expect(transition.phase == .inactive && !transition.finishedWork)
    }

    @Test func disappearedSessionsAreNotReportedAsCompleted() {
        let now = Date()
        var presence = PandaPresence()
        let running = session("a", .running, now: now)
        presence.update(sessions: [running], pending: 0, now: now)
        let transition = presence.update(sessions: [], pending: 0, now: now.addingTimeInterval(1))
        #expect(transition.phase == .inactive && !transition.finishedWork)
    }

    @Test func pendingIsDistinctFromWorkAndInactivity() {
        let now = Date()
        var presence = PandaPresence()
        var transition = presence.update(sessions: [], pending: 2, now: now)
        #expect(transition.phase == .pending && transition.pending == 2 && !transition.startedWork)
        #expect(!presence.resting && presence.nextDeadline == nil)
        transition = presence.update(sessions: [], pending: 0, now: now.addingTimeInterval(1))
        #expect(transition.phase == .inactive && transition.pending == 0)
        expectClose(presence.nextDeadline, now.addingTimeInterval(301))
    }

    @Test func failureOnlyFollowsAConfirmedSignal() {
        let now = Date()
        var presence = PandaPresence(noticeDuration: 3)
        let samples: [[Session]] = [
            [session("a", .idle, minutesAgo: 1, now: now)],
            [session("a", .unknown, now: now)],
            [session("a", .ended, now: now), session("proc-9-1", .unknown, now: now)],
            []
        ]
        for list in samples {
            let transition = presence.update(sessions: list, pending: 0, now: now)
            #expect(transition.phase != .failed && !transition.failed)
        }
        let confirmed = presence.confirmFailure(now: now)
        #expect(confirmed.phase == .failed && confirmed.failed)
        let still = presence.update(sessions: [], pending: 0, now: now.addingTimeInterval(1))
        #expect(still.phase == .failed && !still.failed)
        expectClose(presence.nextDeadline, now.addingTimeInterval(3))
        let expired = presence.update(sessions: [], pending: 0, now: now.addingTimeInterval(4))
        #expect(expired.phase == .inactive && !expired.failed)
    }

    @Test func longIdleRestsAndWorkOrPendingCancelsIt() {
        let now = Date()
        var presence = PandaPresence(restAfter: 300)
        let old = session("a", .idle, minutesAgo: 10, now: now)
        var transition = presence.update(sessions: [old], pending: 0, now: now)
        #expect(transition.phase == .inactive && presence.resting)
        #expect(presence.nextDeadline == nil)

        let recent = session("a", .idle, minutesAgo: 1, now: now)
        transition = presence.update(sessions: [recent], pending: 0, now: now)
        #expect(transition.phase == .inactive && !presence.resting)
        expectClose(presence.nextDeadline, now.addingTimeInterval(240))
        transition = presence.update(sessions: [recent], pending: 0, now: now.addingTimeInterval(241))
        #expect(transition.phase == .inactive && presence.resting)

        let running = session("a", .running, now: now.addingTimeInterval(242))
        presence.update(sessions: [running], pending: 0, now: now.addingTimeInterval(242))
        #expect(!presence.resting)
        presence.update(sessions: [], pending: 1, now: now.addingTimeInterval(243))
        #expect(!presence.resting)
    }

    @Test func processOnlySessionsNeverClaimActivity() {
        let now = Date()
        var presence = PandaPresence()
        let proc = session("proc-42-1", .running, now: now)
        let transition = presence.update(sessions: [proc], pending: 0, now: now)
        #expect(transition.phase == .inactive && !transition.startedWork)
    }
}
