import CoreGraphics
import Foundation
import IOKit.ps

/// Read-only local state used to keep an unattended Mac from authenticating
/// while it is asleep on battery power.  The fallback is deliberately
/// permissive: if macOS does not expose a definitive power or display state,
/// automatic recovery is still allowed so a headless, plugged-in Mac cannot
/// be stranded by an observation failure.
public enum SZUNETAutomaticAuthenticationGate {
    public enum PowerSource: Equatable, Sendable {
        case external
        case battery
        case unknown
    }

    public static func isEligible() -> Bool {
        guard let powerSource = currentPowerSource() else { return true }
        return isEligible(
            powerSource: powerSource,
            displaysAsleep: powerSource == .battery ? allOnlineDisplaysAreAsleep() : nil
        )
    }

    public static func isEligible(
        powerSource: PowerSource,
        displaysAsleep: Bool?
    ) -> Bool {
        switch powerSource {
        case .external, .unknown:
            return true
        case .battery:
            guard let displaysAsleep else { return true }
            return !displaysAsleep
        }
    }

    private static func currentPowerSource() -> PowerSource? {
        guard let snapshot = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
              let value = IOPSGetProvidingPowerSourceType(snapshot)?
                  .takeUnretainedValue() else {
            return nil
        }

        let source = String(value)
        if source == kIOPSACPowerValue {
            return .external
        }
        if source == kIOPSBatteryPowerValue {
            return .battery
        }
        return .unknown
    }

    private static func allOnlineDisplaysAreAsleep() -> Bool? {
        var displayCount: UInt32 = 0
        guard CGGetOnlineDisplayList(0, nil, &displayCount) == .success else {
            return nil
        }
        // A successful zero count is a known headless/lid-closed state, so it
        // is treated as "all displays asleep" rather than as an unknown read.
        guard displayCount > 0 else { return true }

        var displays = Array(repeating: CGDirectDisplayID(), count: Int(displayCount))
        guard CGGetOnlineDisplayList(displayCount, &displays, &displayCount) == .success else {
            return nil
        }
        guard displayCount > 0 else { return true }

        return displays.prefix(Int(displayCount)).allSatisfy {
            CGDisplayIsAsleep($0) != 0
        }
    }
}
