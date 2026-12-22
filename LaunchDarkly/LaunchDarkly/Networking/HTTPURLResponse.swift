import Foundation

extension HTTPURLResponse {

    struct HeaderKeys {
        static let date = "Date"
        static let etag = "Etag"
        static let retryAfter = "Retry-After"
    }

    struct StatusCodes {
        // swiftlint:disable:next identifier_name
        static let ok = 200
        static let accepted = 202
        static let notModified = 304
        static let badRequest = 400
        static let unauthorized = 401
        static let methodNotAllowed = 405
        static let requestTimeout = 408
        static let contentTooLarge = 413
        static let unsupportedMediaType = 415
        static let unprocessableContent = 422
        static let tooManyRequests = 429
        static let internalServerError = 500
        static let notImplemented = 501

        // The 4xx statuses the SDK keeps retrying on. Any other 4xx is terminal.
        static let recoverableClientErrors = [badRequest, requestTimeout, tooManyRequests]

        // Returns true for a 4xx status the SDK should not retry.
        static func isTerminalStatusCode(_ statusCode: Int) -> Bool {
            (400..<500).contains(statusCode) && !recoverableClientErrors.contains(statusCode)
        }

        /// Whether the events service refused an event payload for what it holds rather than for who sent it: one it
        /// cannot read, too large for it, of a type it does not take, or read but not accepted. Posting the same body
        /// again will not change the answer, though another body may be taken. One too large is dropped at once; the
        /// others are dropped on the second refusal in a row.
        static func isEventPayloadRefused(_ statusCode: Int) -> Bool {
            [badRequest, contentTooLarge, unsupportedMediaType, unprocessableContent].contains(statusCode)
        }
    }

    var headerDate: Date? {
        guard let dateHeader = self.allHeaderFields[HeaderKeys.date] as? String
        else { return nil }
        return DateFormatter.httpUrlHeaderFormatter.date(from: dateHeader)
    }

    var headerEtag: String? {
        self.allHeaderFields[HeaderKeys.etag] as? String
    }

    /// The wait a `Retry-After` header asks for, in delta-seconds or as an HTTP date; nil where there is none, or it
    /// cannot be read. A date already past is no wait at all.
    var headerRetryAfter: TimeInterval? {
        guard let value = value(forHTTPHeaderField: HeaderKeys.retryAfter)?.trimmingCharacters(in: .whitespaces)
        else { return nil }
        if let seconds = Int(value) {
            return seconds >= 0 ? TimeInterval(seconds) : nil
        }
        guard let date = DateFormatter.httpUrlHeaderFormatter.date(from: value)
        else { return nil }
        return max(0, date.timeIntervalSinceNow)
    }
}
