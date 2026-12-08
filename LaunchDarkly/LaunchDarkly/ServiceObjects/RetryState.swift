import Foundation

private struct Constants {
    static let streamingNormalInitialDelay: TimeInterval = 1
    static let streamingNormalMaxDelay: TimeInterval = 30
    static let extendedInitialDelay: TimeInterval = 5 * 60
    static let extendedMaxDelay: TimeInterval = 60 * 60
    // The consecutive successful polls that clear the backoff.
    static let pollingResetThreshold = 2
    static let deliveryInitialDelay: TimeInterval = 1
    // The first wait after an unexpected failure: 2^9 initial delays, about eight and a half minutes.
    static let deliveryExtendedInitialDelay: TimeInterval = 512
    static let maxServerDirectedWait: TimeInterval = 60 * 60
}

/// The delay bounds for one retry regime.
struct RetryRegime {
    /// The base delay for the first attempt in this regime.
    let initialDelay: TimeInterval
    /// The largest delay this regime produces.
    let maxDelay: TimeInterval
}

/// The exponential backoff for an attempt, less a random amount up to half of it.
private func jitteredBackoff(_ regime: RetryRegime, attempts: Int) -> TimeInterval {
    let delay = min(regime.maxDelay, regime.initialDelay * pow(2, Double(max(0, attempts - 1))))
    return delay - Double.random(in: 0...(delay / 2))
}

/// Computes the wait before the streaming data source reconnects.
/// It is not thread safe.
final class StreamingRetryState {
    private let normal = RetryRegime(initialDelay: Constants.streamingNormalInitialDelay,
                                     maxDelay: Constants.streamingNormalMaxDelay)
    private let extended = RetryRegime(initialDelay: Constants.extendedInitialDelay,
                                       maxDelay: Constants.extendedMaxDelay)

    private var inExtendedRegime = false
    private var attempts = 0

    func recordFailure(unexpected: Bool) {
        if unexpected && !inExtendedRegime {
            inExtendedRegime = true
            attempts = 1
            return
        }
        attempts += 1
    }

    /// Clears the backoff. The next failure starts over in the normal regime.
    func reset() {
        inExtendedRegime = false
        attempts = 0
    }

    func nextDelay() -> TimeInterval {
        jitteredBackoff(inExtendedRegime ? extended : normal, attempts: attempts)
    }
}

/// Computes the wait before the polling data source polls again.
/// It is not thread safe.
final class PollingRetryState {
    private let pollInterval: TimeInterval
    private let extended: RetryRegime

    private var inExtendedRegime = false
    private var attempts = 0
    private var consecutiveSuccesses = 0

    init(pollInterval: TimeInterval) {
        self.pollInterval = pollInterval
        self.extended = RetryRegime(initialDelay: max(Constants.extendedInitialDelay, pollInterval),
                                    maxDelay: max(Constants.extendedMaxDelay, pollInterval))
    }

    func recordFailure(unexpected: Bool) {
        consecutiveSuccesses = 0
        if unexpected && !inExtendedRegime {
            inExtendedRegime = true
            attempts = 1
            return
        }
        attempts += 1
    }

    /// Records a successful poll. The backoff clears after enough consecutive successes.
    func recordSuccess() {
        consecutiveSuccesses += 1
        guard consecutiveSuccesses >= Constants.pollingResetThreshold
        else { return }
        // The service has recovered, so the next unexpected failure starts the backoff over.
        inExtendedRegime = false
        attempts = 0
    }

    func nextDelay() -> TimeInterval {
        // A normal failure does not grow the delay, and a success shows the service works.
        // Only an unresolved unexpected failure waits longer than the poll interval.
        guard inExtendedRegime, consecutiveSuccesses == 0
        else { return pollInterval }
        return max(pollInterval, jitteredBackoff(extended, attempts: attempts))
    }
}

/// When event delivery may post again after a failure, following the SDK Retry Behavior specification as event
/// durability §9 binds it.
///
/// A failure never stops delivery, it only makes the next post wait. There are two kinds of wait:
/// - After an ordinary failure, such as no network or a 5xx without `Retry-After`, the wait grows from a second up to
///   the flush interval, so it is never later than the schedule already would be. Going online again ends it.
/// - The service sets the wait with a `Retry-After`, or with a refusal likely to last, such as a 401 or 403, which
///   waits about eight and a half minutes, doubling up to an hour, rather than deleting the batch: a valid key is
///   sometimes refused for minutes during an incident, and every event the fleet recorded meanwhile would be lost.
///   Once refused, every wait until a delivery is accepted is of this kind. Going online again keeps it.
///
/// One accepted delivery puts everything back.
///
/// One per event processor, so each environment backs off on its own. Held only in memory, so a new run of the
/// application posts at once. Thread safe, though the event processor only uses it on its delivery queue.
final class DeliveryRetryState {
    private let normal: RetryRegime
    private let extended: RetryRegime
    private let random: () -> Double

    private let lock = UnfairLock()
    // Guarded by lock.
    private var attempts = 0
    private var inExtendedRegime = false
    private var nextAttempt: DispatchTime?
    // The wait is a `Retry-After`'s. A refusal's is marked by inExtendedRegime.
    private var serviceSetWait = false

    /// - Parameter flushInterval: the normal ceiling; never below the initial delay, so a short interval does not make
    ///   a failing service be posted to more often than once a second.
    convenience init(flushInterval: TimeInterval) {
        self.init(initialDelay: Constants.deliveryInitialDelay,
                  normalCeiling: max(flushInterval, Constants.deliveryInitialDelay),
                  extendedInitialDelay: Constants.deliveryExtendedInitialDelay,
                  extendedCeiling: Constants.extendedMaxDelay)
    }

    /// The extended delays are never below the initial delay (RETRY 1.5.4.1).
    init(initialDelay: TimeInterval,
         normalCeiling: TimeInterval,
         extendedInitialDelay: TimeInterval,
         extendedCeiling: TimeInterval,
         random: @escaping () -> Double = { Double.random(in: 0..<1) }) {
        self.normal = RetryRegime(initialDelay: initialDelay, maxDelay: normalCeiling)
        self.extended = RetryRegime(initialDelay: max(extendedInitialDelay, initialDelay),
                                    maxDelay: max(extendedCeiling, initialDelay))
        self.random = random
    }

    /// The wait after a first failure, which a flush waiting on the delivery that failed sits out.
    var initialDelay: TimeInterval { normal.initialDelay }

    /// An accepted delivery, which is all it takes for the next failure to start from a second again.
    func recordSuccess() {
        lock.withLock {
            attempts = 0
            inExtendedRegime = false
            nextAttempt = nil
            serviceSetWait = false
        }
    }

    /// Going online again:
    /// - ends the wait after an ordinary failure, which is most often the network that just came back.
    /// - keeps a wait the service set, either a `Retry-After` or the longer backoff after a refusal, as the network
    ///   coming back does not change the service's answer.
    ///
    /// The attempt count stays either way, as only an accepted delivery puts it back.
    ///
    /// - Returns: true when a post has failed since the last accepted one and no wait holds the next back any more, so
    ///   a delivery may go now rather than at the next report interval.
    func endOrdinaryWait() -> Bool {
        lock.withLock {
            guard attempts > 0
            else { return false }
            if let nextAttempt, DispatchTime.now() < nextAttempt, serviceSetWait || inExtendedRegime {
                return false
            }
            nextAttempt = nil
            return true
        }
    }

    /// - Parameters:
    ///   - unexpected: true when the failure calls for the extended backoff, as `AnalyticsEventSender.Failure` decides
    ///     it. Otherwise the normal backoff applies.
    ///   - retryAfter: the wait the response asked for, or nil where it gave none.
    /// - Returns: how long nothing may be posted.
    @discardableResult
    func recordFailure(unexpected: Bool, retryAfter: TimeInterval?) -> TimeInterval {
        lock.withLock {
            if unexpected && !inExtendedRegime {
                // The first wait of the extended regime is its initial delay, however many failures came before.
                inExtendedRegime = true
                attempts = 1
            } else {
                attempts += 1
            }
            let wait: TimeInterval
            serviceSetWait = retryAfter.map { $0 >= 0 } ?? false
            if let retryAfter, retryAfter >= 0 {
                wait = directedWait(retryAfter)
            } else {
                // Not jittered: each instance's failures follow its own history, which already spreads them.
                let regime = inExtendedRegime ? extended : normal
                wait = min(regime.maxDelay, regime.initialDelay * pow(2, Double(min(attempts - 1, 40))))
            }
            nextAttempt = .now() + wait
            return wait
        }
    }

    /// A failure of a post that went through a wait, as `flushAtClose(closed:)` and the blocking `flushAndWait` may: an
    /// extra try, not a step of the backoff. It leaves the attempt count and the ceiling as they were, so a caller
    /// flushing through a refusal several times does not push flush, the periodic delivery and the retry out to the
    /// hour. A `Retry-After` can still make the wait longer, never shorter. Once the wait has run out it is the next
    /// step of the backoff.
    ///
    /// - Parameters: as `recordFailure(unexpected:retryAfter:)`.
    /// - Returns: how long nothing may be posted.
    @discardableResult
    func recordFailureDuringWait(unexpected: Bool, retryAfter: TimeInterval?) -> TimeInterval {
        let stillWaiting: TimeInterval? = lock.withLock {
            let now = DispatchTime.now()
            guard let waitingUntil = nextAttempt, now < waitingUntil
            else { return nil }
            var until = waitingUntil
            if let retryAfter, retryAfter >= 0 {
                let directed = now + directedWait(retryAfter)
                if directed > until {
                    until = directed
                    serviceSetWait = true
                }
            }
            nextAttempt = until
            return TimeInterval(until.uptimeNanoseconds - now.uptimeNanoseconds) / 1_000_000_000
        }
        return stillWaiting ?? recordFailure(unexpected: unexpected, retryAfter: retryAfter)
    }

    /// The wait a `Retry-After` sets. Every instance hears the same value at the same moment, so it is jittered to keep
    /// them from posting together when it runs out: up, by as much as half, so it is never shorter than the service
    /// asked, but no further than the hour a server-directed wait is capped at. A wait asked for of an hour or more is
    /// jittered down from the hour instead, as nothing above it is left to spread over.
    private func directedWait(_ retryAfter: TimeInterval) -> TimeInterval {
        let cap = Constants.maxServerDirectedWait
        guard retryAfter < cap
        else { return cap - random() * (cap / 2) }
        return retryAfter + random() * (min(retryAfter * 1.5, cap) - retryAfter)
    }

    /// How long until a post is allowed; zero once it is.
    var remainingWait: TimeInterval {
        lock.withLock {
            guard let nextAttempt
            else { return 0 }
            let now = DispatchTime.now()
            guard now < nextAttempt
            else {
                self.nextAttempt = nil
                return 0
            }
            return TimeInterval(nextAttempt.uptimeNanoseconds - now.uptimeNanoseconds) / 1_000_000_000
        }
    }
}
