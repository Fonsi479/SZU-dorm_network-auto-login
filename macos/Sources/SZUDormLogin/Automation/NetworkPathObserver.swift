import Foundation
import Network

/// Converts macOS route changes into a single main-actor event.
///
/// The first snapshot is intentionally ignored because `AppModel.start()`
/// already performs the startup probe. Every later update that leaves a usable
/// path is reported, not only a down -> up flip: switching Wi-Fi networks or
/// moving from Ethernet to Wi-Fi can stay `.satisfied` throughout. A burst of
/// updates is reported once, after it has been quiet for `debounce`. All path
/// callbacks and mutable route state are confined to the private serial queue;
/// the callback itself hops to MainActor.
final class NetworkPathObserver: @unchecked Sendable {
    private let monitor: NWPathMonitor?
    private let queue: DispatchQueue
    private let debounce: TimeInterval
    private var observedInitialPath = false
    private var pendingEvent: DispatchWorkItem?
    private var callback: (@MainActor @Sendable () -> Void)?

    /// Tests pass no monitor and call `handle(status:)` themselves.
    init(
        monitor: NWPathMonitor? = NWPathMonitor(),
        queue: DispatchQueue = DispatchQueue(label: "com.szu-netlogin.network-path"),
        debounce: TimeInterval = 1.5
    ) {
        self.monitor = monitor
        self.queue = queue
        self.debounce = debounce
    }

    func start(callback: @escaping @MainActor @Sendable () -> Void) {
        queue.sync { self.callback = callback }
        monitor?.pathUpdateHandler = { [weak self] path in
            self?.handle(status: path.status)
        }
        monitor?.start(queue: queue)
    }

    func stop() {
        monitor?.pathUpdateHandler = nil
        monitor?.cancel()
        queue.sync {
            pendingEvent?.cancel()
            pendingEvent = nil
            callback = nil
        }
    }

    /// Must run on `queue`.
    func handle(status: NWPath.Status) {
        guard observedInitialPath else {
            observedInitialPath = true
            return
        }
        pendingEvent?.cancel()
        pendingEvent = nil
        guard status == .satisfied, let callback else { return }
        let event = DispatchWorkItem {
            Task { @MainActor in callback() }
        }
        pendingEvent = event
        queue.asyncAfter(deadline: .now() + debounce, execute: event)
    }
}
