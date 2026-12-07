import XCTest

@testable import PhotosCore

/// Guards for the Core memory-pressure coordination mechanism: pressure and thermal conditions determine the tier policy,
/// is deterministic, the fan-out only fires on a real tier change, and registrations sync + unwind
/// cleanly. Platform event sources (DispatchSource / memory warnings) live in adapters and are not
/// exercised here - this proves the portable core the adapters feed.
@MainActor
final class MemoryPressureGovernorTests: XCTestCase {
    func testPolicyMapsConditionsToTierDeterministically() {
        func tier(
            _ p: MemoryConditions.Pressure, _ t: MemoryConditions.Thermal = .nominal, lpm: Bool = false
        ) -> MemoryBudgetTier {
            MemoryBudgetPolicy.tier(for: MemoryConditions(pressure: p, thermal: t, lowPowerMode: lpm))
        }
        // Pressure drives it.
        XCTAssertEqual(tier(.normal), .normal)
        XCTAssertEqual(tier(.warning), .reduced)
        XCTAssertEqual(tier(.critical), .minimal)
        // Thermal escalates independently.
        XCTAssertEqual(tier(.normal, .serious), .reduced)
        XCTAssertEqual(tier(.normal, .critical), .minimal)
        // Critical anywhere wins over a milder signal on the other axis.
        XCTAssertEqual(tier(.warning, .critical), .minimal)
        XCTAssertEqual(tier(.critical, .nominal), .minimal)
        // `.fair` thermal and Low Power Mode never shrink caches (documented: avoids re-decode churn).
        XCTAssertEqual(tier(.normal, .fair), .normal)
        XCTAssertEqual(tier(.normal, .nominal, lpm: true), .normal)
    }

    func testRegistrationEndFromDetachedTaskRunsOnMainActor() async {
        let governor = MemoryPressureGovernor()
        var received: [MemoryBudgetTier] = []
        let token = governor.register { received.append($0) }

        await Task.detached {
            await token.end()
        }.value

        XCTAssertEqual(governor.responderCount, 0)
        governor.update(MemoryConditions(pressure: .warning))
        XCTAssertEqual(received, [.normal])
    }

    func testResponderCanEndItselfDuringFanOutWithoutSkippingPeer() {
        let governor = MemoryPressureGovernor()
        var first: [MemoryBudgetTier] = []
        var second: [MemoryBudgetTier] = []
        var firstRegistration: MemoryPressureRegistration?
        firstRegistration = governor.register { tier in
            first.append(tier)
            if tier == .reduced {
                firstRegistration?.end()
            }
        }
        governor.register { second.append($0) }

        governor.update(MemoryConditions(pressure: .warning))

        XCTAssertEqual(first, [.normal, .reduced])
        XCTAssertEqual(second, [.normal, .reduced])
        XCTAssertEqual(governor.responderCount, 1)

        governor.update(MemoryConditions(pressure: .critical))
        XCTAssertEqual(first, [.normal, .reduced])
        XCTAssertEqual(second, [.normal, .reduced, .minimal])
    }

    func testResponderAddedDuringFanOutJoinsCurrentTierOnce() {
        let governor = MemoryPressureGovernor()
        var existing: [MemoryBudgetTier] = []
        var added: [MemoryBudgetTier] = []
        var addedRegistration: MemoryPressureRegistration?
        governor.register { tier in
            existing.append(tier)
            if tier == .reduced, addedRegistration == nil {
                addedRegistration = governor.register { added.append($0) }
            }
        }

        governor.update(MemoryConditions(pressure: .warning))

        XCTAssertEqual(existing, [.normal, .reduced])
        XCTAssertEqual(added, [.reduced], "the new responder receives only register()'s immediate sync")

        governor.update(MemoryConditions(pressure: .critical))
        XCTAssertEqual(existing, [.normal, .reduced, .minimal])
        XCTAssertEqual(added, [.reduced, .minimal])
    }

    func testSharedRuntimeStateReceivesEveryConditionEvenWithoutTierChange() {
        let runtimeState = LibraryRuntimeState()
        let governor = MemoryPressureGovernor(runtimeState: runtimeState)

        governor.update(MemoryConditions(pressure: .normal, thermal: .fair, lowPowerMode: true))

        let snapshot = runtimeState.snapshot()
        XCTAssertEqual(snapshot.thermalLevel, .fair)
        XCTAssertEqual(snapshot.memoryBudgetTier, .normal)
        XCTAssertEqual(snapshot.memoryHeadroom, .healthy)
        XCTAssertTrue(snapshot.isLowPowerMode)

        governor.update(MemoryConditions(pressure: .warning))
        XCTAssertEqual(runtimeState.snapshot().memoryHeadroom, .constrained)
        governor.update(MemoryConditions(pressure: .critical))
        XCTAssertEqual(runtimeState.snapshot().memoryHeadroom, .critical)
    }

    func testBackgroundCacheTierDoesNotMaskRealPressureTransitions() {
        let state = LibraryRuntimeState()
        let governor = MemoryPressureGovernor(runtimeState: state)
        var tiers: [MemoryBudgetTier] = []
        governor.register { tiers.append($0) }

        governor.update(MemoryConditions(isBackgrounded: true))
        XCTAssertEqual(state.snapshot().memoryBudgetTier, .reduced)
        XCTAssertEqual(state.snapshot().memoryPressure, .normal)
        XCTAssertEqual(state.snapshot().memoryHeadroom, .healthy)
        governor.update(MemoryConditions(pressure: .warning, isBackgrounded: true))
        XCTAssertEqual(tiers, [.normal, .reduced])
        XCTAssertEqual(state.snapshot().memoryPressure, .warning)
        XCTAssertEqual(state.snapshot().memoryHeadroom, .constrained)
        governor.update(MemoryConditions(pressure: .critical, isBackgrounded: true))
        XCTAssertTrue(governor.tier.requiresImmediatePurge)
        governor.update(MemoryConditions(isBackgrounded: true))
        XCTAssertEqual(state.snapshot().memoryPressure, .normal)
        XCTAssertEqual(state.snapshot().memoryHeadroom, .healthy)
        governor.update(MemoryConditions())
        XCTAssertEqual(tiers, [.normal, .reduced, .minimal, .reduced, .normal])
    }
}
