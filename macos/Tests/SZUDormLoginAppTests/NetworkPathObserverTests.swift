import Foundation
import Network
import Testing
@testable import SZUDormLoginApp

@Suite("Network path observer")
struct NetworkPathObserverTests {
    /// Feeds synthetic statuses only; this Mac's real network is not observed.
    @MainActor
    private func eventCount(after statuses: [NWPath.Status]) async throws -> Int {
        let queue = DispatchQueue(label: "test.network-path")
        let observer = NetworkPathObserver(monitor: nil, queue: queue, debounce: 0.05)
        var events = 0
        observer.start { events += 1 }
        queue.sync { statuses.forEach(observer.handle(status:)) }
        try await Task.sleep(for: .milliseconds(300))
        observer.stop()
        return events
    }

    @Test("the launch snapshot is not a network change")
    @MainActor
    func ignoresInitialPath() async throws {
        #expect(try await eventCount(after: [.satisfied]) == 0)
    }

    @Test("switching networks without losing the path is reported")
    @MainActor
    func reportsSatisfiedToSatisfied() async throws {
        #expect(try await eventCount(after: [.satisfied, .satisfied]) == 1)
    }

    @Test("a burst of updates is reported once")
    @MainActor
    func debouncesBurst() async throws {
        #expect(try await eventCount(after: [.satisfied, .unsatisfied, .satisfied, .satisfied]) == 1)
    }

    @Test("losing the network is not reported until it returns")
    @MainActor
    func ignoresLostPath() async throws {
        #expect(try await eventCount(after: [.satisfied, .satisfied, .unsatisfied]) == 0)
    }
}
