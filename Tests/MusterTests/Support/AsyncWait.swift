import Foundation
import Testing

/// Polls `condition` until it holds, then returns; the test fails with the last observed
/// state once `timeout` passes. Use this instead of sleeping for a fixed time and hoping
/// the asynchronous work finished — slow CI machines make fixed sleeps flaky.
///
/// The first observation happens after one `interval`, never in the same runloop turn as
/// the state change that triggered it: forcing SwiftUI to draw mid-transaction freezes its
/// update scheduling.
@MainActor
func waitUntil(
    _ expectation: String,
    timeout: Duration = .seconds(1),
    interval: Duration = .milliseconds(20),
    observing state: @escaping @MainActor () -> String = { "" },
    _ condition: @MainActor () throws -> Bool
) async throws {
    let deadline = ContinuousClock.now + timeout
    while true {
        try await Task.sleep(for: interval)
        if try condition() { return }
        guard ContinuousClock.now < deadline else {
            let observed = state()
            throw WaitTimeout("Timed out after \(timeout) waiting for \(expectation)"
                + (observed.isEmpty ? "" : "; last observed: \(observed)"))
        }
    }
}

struct WaitTimeout: Error, CustomStringConvertible {
    let description: String

    init(_ description: String) { self.description = description }
}
