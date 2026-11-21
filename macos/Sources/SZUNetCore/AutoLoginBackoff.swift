import Foundation
import OSLog

public struct AutoLoginBackoff: Equatable {
    public let intervals: [TimeInterval]
    public private(set) var failureIndex = 0
    public private(set) var nextAttempt: Date

    public init(
        intervals: [TimeInterval] = [120, 300, 600, 900],
        initialDelay: TimeInterval = 5,
        now: Date = Date()
    ) {
        precondition(!intervals.isEmpty)
        self.intervals = intervals
        self.nextAttempt = now.addingTimeInterval(initialDelay)
    }

    public var currentInterval: TimeInterval { intervals[failureIndex] }

    public func isDue(at date: Date = Date()) -> Bool {
        date >= nextAttempt
    }

    public mutating func consumeIfDue(at date: Date = Date()) -> Bool {
        step("consume", at: date)
    }

    public mutating func recordSuccess(at date: Date = Date()) {
        step("success", at: date)
    }

    public mutating func allowImmediateAttempt(at date: Date = Date()) {
        step("immediate", at: date)
    }

    public mutating func recordFailure(at date: Date = Date()) {
        step("failure", at: date)
    }

    @discardableResult
    private mutating func step(_ event: String, at date: Date) -> Bool {
        do {
            let state = try CampusRust.call("scheduler." + event, [
                "intervals": intervals, "success_interval": intervals[0],
                "advance_before_failure": true, "index": failureIndex, "interval": currentInterval,
                "deadline": nextAttempt.timeIntervalSince1970, "now": date.timeIntervalSince1970,
            ])
            guard let index = state["index"] as? Int, intervals.indices.contains(index),
                  let timestamp = state["deadline"] as? Double, let due = state["due"] as? Bool
            else { throw CocoaError(.coderReadCorrupt) }
            failureIndex = index
            nextAttempt = Date(timeIntervalSince1970: timestamp)
            return due
        } catch {
            Logger(subsystem: "SZUNetCore", category: "scheduler").error("Campus retry scheduler unavailable")
            nextAttempt = .distantFuture
            return false
        }
    }
}
