import Foundation
import IOKit.pwr_mgt

@MainActor
public final class SleepAssertionManager {
    private var assertionID: IOPMAssertionID = 0
    public private(set) var isActive: Bool = false

    public init() {}

    public func setActive(_ active: Bool, reason: String = "Leash is connected to a Collar room") {
        if active == isActive { return }
        if active {
            var id: IOPMAssertionID = 0
            let status = IOPMAssertionCreateWithName(
                kIOPMAssertionTypePreventUserIdleSystemSleep as CFString,
                IOPMAssertionLevel(kIOPMAssertionLevelOn),
                reason as CFString,
                &id
            )
            if status == kIOReturnSuccess {
                assertionID = id
                isActive = true
            }
        } else {
            release()
        }
    }

    public func release() {
        guard isActive else { return }
        IOPMAssertionRelease(assertionID)
        assertionID = 0
        isActive = false
    }

    deinit {
        if isActive {
            IOPMAssertionRelease(assertionID)
        }
    }
}
