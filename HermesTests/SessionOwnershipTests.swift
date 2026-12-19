import Testing
@testable import Hermes

struct SessionOwnershipTests {
    @Test func busy4090WithBusyReasonIsUnsent() {
        let outcome = OwnershipPolicy.classify(rpcCode: 4090, code: "SESSION_OWNER_BUSY")
        #expect(outcome == .sessionOwnerBusy)
        #expect(
            OwnershipPolicy.disposition(for: outcome)
                == .unsent(manualRetryAllowed: true, automaticRetryAllowed: false)
        )
        #expect(
            OwnershipPolicy.disposition(for: outcome)
                != .unconfirmed(manualRetryAllowed: false, automaticRetryAllowed: false)
        )
        let fromError = OwnershipPolicy.classify(
            TransportError(rpcCode: 4090, code: "SESSION_OWNER_BUSY")
        )
        #expect(fromError == .sessionOwnerBusy)
    }

    @Test func busyRPCWithUnconfirmedReasonIsUnconfirmedNoRetry() {
        let outcome = OwnershipPolicy.classify(rpcCode: 4090, code: "SESSION_OWNER_UNCONFIRMED")
        #expect(outcome == .sessionOwnerUnconfirmed)
        #expect(
            OwnershipPolicy.disposition(for: outcome)
                == .unconfirmed(manualRetryAllowed: false, automaticRetryAllowed: false)
        )
    }

    @Test func busyRPCWithMissingOrUnknownReasonIsUnconfirmedNoRetry() {
        let missingReason = OwnershipPolicy.classify(rpcCode: 4090, code: nil)
        #expect(missingReason == .unknown(rpcCode: 4090, code: nil))
        #expect(
            OwnershipPolicy.disposition(for: missingReason)
                == .unconfirmed(manualRetryAllowed: false, automaticRetryAllowed: false)
        )

        let newReason = OwnershipPolicy.classify(rpcCode: 4090, code: "NEW_REASON")
        #expect(newReason == .unknown(rpcCode: 4090, code: "NEW_REASON"))
        #expect(
            OwnershipPolicy.disposition(for: newReason)
                == .unconfirmed(manualRetryAllowed: false, automaticRetryAllowed: false)
        )
    }

    @Test func busyReasonWithout4090RPCIsNotUnsent() {
        let outcome = OwnershipPolicy.classify(rpcCode: 409, code: "SESSION_OWNER_BUSY")
        #expect(outcome == .unknown(rpcCode: 409, code: "SESSION_OWNER_BUSY"))
        #expect(
            OwnershipPolicy.disposition(for: outcome)
                == .unconfirmed(manualRetryAllowed: false, automaticRetryAllowed: false)
        )
    }

    @Test func unconfirmedCodeWithOtherRPCIsUnconfirmedNoRetry() {
        let outcome = OwnershipPolicy.classify(rpcCode: 409, code: "SESSION_OWNER_UNCONFIRMED")
        #expect(outcome == .sessionOwnerUnconfirmed)
        #expect(
            OwnershipPolicy.disposition(for: outcome)
                == .unconfirmed(manualRetryAllowed: false, automaticRetryAllowed: false)
        )
    }

    @Test func unknownFailuresNeverRetry() {
        let outcome = OwnershipPolicy.classify(rpcCode: 503, code: "SOMETHING_ELSE")
        #expect(outcome == .unknown(rpcCode: 503, code: "SOMETHING_ELSE"))
        #expect(
            OwnershipPolicy.disposition(for: outcome)
                == .unconfirmed(manualRetryAllowed: false, automaticRetryAllowed: false)
        )

        let emptyOutcome = OwnershipPolicy.classify(rpcCode: nil, code: nil)
        #expect(emptyOutcome == .unknown(rpcCode: nil, code: nil))
        #expect(
            OwnershipPolicy.disposition(for: emptyOutcome)
                == .unconfirmed(manualRetryAllowed: false, automaticRetryAllowed: false)
        )
    }

    @Test func noFailureOutcomeAllowsAutomaticRetryOrManualRetryExceptBusy() {
        let outcomes: [SessionOwnershipOutcome] = [
            .sessionOwnerBusy,
            .sessionOwnerUnconfirmed,
            .unknown(rpcCode: 500, code: nil),
            .unknown(rpcCode: 4090, code: nil),
            .unknown(rpcCode: 4090, code: "NEW_REASON")
        ]
        for outcome in outcomes {
            switch OwnershipPolicy.disposition(for: outcome) {
            case .delivered:
                Issue.record("Failure outcome must never be reported as delivered")
            case .unsent(let manual, let automatic):
                #expect(!automatic)
                #expect(manual)
                #expect(outcome == .sessionOwnerBusy)
            case .unconfirmed(let manual, let automatic):
                #expect(!automatic)
                #expect(!manual)
                #expect(outcome != .sessionOwnerBusy)
            }
        }
    }
}
