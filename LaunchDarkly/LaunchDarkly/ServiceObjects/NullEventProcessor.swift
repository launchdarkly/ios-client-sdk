import Foundation

class NullEventProcessor: EventProcessor {
    var isOnline: Bool = true
    var lastEventResponseDate: Date = Date()

    func record(_ event: Event) {
    }

    // swiftlint:disable:next function_parameter_count
    func recordFlagEvaluationEvents(flagKey: LDFlagKey,
                                    value: LDValue,
                                    defaultValue: LDValue,
                                    featureFlag: FeatureFlag?,
                                    context: LDContext,
                                    includeReason: Bool) {
    }

    // There is never anything to send, but a completion still answers on a background queue, as
    // `DirectEventProcessor`'s does. Were it answered inline, the threading a caller sees would depend on whether events
    // are turned on, and a caller doing what the contract allows -- taking a lock it already holds, say -- would
    // deadlock only there.
    func flush(completion: CompletionClosure?) {
        guard let completion
        else { return }
        DispatchQueue.global(qos: .userInitiated).async { completion() }
    }

    func flushReportingOutcome(completion: @escaping FlushOutcomeClosure) {
        DispatchQueue.global(qos: .userInitiated).async { completion(true) }
    }

    func flushBypassingBackoff(completion: @escaping FlushOutcomeClosure) {
        flushReportingOutcome(completion: completion)
    }

    func flushAtClose(closed: @escaping () -> Void) {
        closed()
    }

    func commitRecordedEvents() {
    }

    func commitWherePersisting() {
    }
}
