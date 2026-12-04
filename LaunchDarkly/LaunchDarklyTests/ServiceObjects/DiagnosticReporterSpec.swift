import Foundation
import XCTest

@testable import LaunchDarkly

final class DiagnosticReporterSpec: XCTestCase {
    final class TestContext {
        let awaiter = DispatchSemaphore(value: 0)
        let cachingMock = DiagnosticCachingMock()
        let diagnosticId = DiagnosticId(diagnosticId: "abc", sdkKey: "fake_mobile_key")
        var queuedResponses: [ServiceResponse] = []
        /// Guards `receivedEvents`. A publish and its retry append from the reporter's queue back to back, so the
        /// second append can land while the test thread, woken by the first, is removing.
        private let receivedLock = NSLock()
        private var receivedEvents: [DiagnosticEvent] = []
        var subject: DiagnosticReporter
        var service: DarklyServiceMock

        init() {
            service = DarklyServiceMock()
            subject = DiagnosticReporter(service: service, environmentReporting: EnvironmentReportingMock())

            cachingMock.getDiagnosticIdReturnValue = diagnosticId
            service.diagnosticCache = cachingMock
            service.publishDiagnosticCallback = {
                if self.queuedResponses.first != nil {
                    self.service.stubbedDiagnosticResponse = self.queuedResponses.removeFirst()
                } else {
                    XCTFail("Unexpected request to diagnostic endpoint during test")
                }
                XCTAssertNotNil(self.service.stubbedDiagnosticResponse)
                self.receivedLock.lock()
                self.receivedEvents.append(self.service.publishedDiagnostic!)
                self.receivedLock.unlock()
                self.awaiter.signal()
            }
        }

        func queueResponse(status: Int? = nil, withError: Bool = false) {
            var response: HTTPURLResponse? = nil
            var error: Error? = nil
            if let status = status {
                response = HTTPURLResponse(url: service.config.eventsUrl,
                                           statusCode: status,
                                           httpVersion: DarklyServiceMock.Constants.httpVersion,
                                           headerFields: [:])
            }
            if withError {
                error = DarklyServiceMock.Constants.error
            }
            queuedResponses.append((nil, response, error, nil))
        }

        func takeEvent() -> DiagnosticEvent {
            awaiter.wait()
            receivedLock.lock()
            defer { receivedLock.unlock() }
            if receivedEvents.first == nil {
                XCTFail("Missing expected diagnostic event")
            }
            return receivedEvents.remove(at: 0)
        }

        func expectNoEvent() {
            XCTAssertEqual(awaiter.wait(timeout: DispatchTime.now() + 0.1), .timedOut)
            receivedLock.lock()
            defer { receivedLock.unlock() }
            XCTAssertTrue(receivedEvents.isEmpty)
        }

        func stop() {
            subject.setMode(.background, online: false)
        }
    }

    func testInitEvent() {
        let tst = TestContext()
        tst.queueResponse(status: 202)
        tst.subject.setMode(.foreground, online: true)

        let published = tst.takeEvent()
        XCTAssertEqual(published.kind, .diagnosticInit)
        XCTAssertEqual(published.id.diagnosticId, tst.diagnosticId.diagnosticId)
        XCTAssertEqual(published.id.sdkKeySuffix, tst.diagnosticId.sdkKeySuffix)
        XCTAssertTrue(published is DiagnosticInit)

        // Test that init is not sent again when client changes online state
        tst.subject.setMode(.foreground, online: true)
        tst.subject.setMode(.foreground, online: false)
        tst.subject.setMode(.foreground, online: true)

        tst.expectNoEvent()
        tst.stop()
    }

    func testInitInBackground() {
        let tst = TestContext()
        tst.queueResponse(status: 202)
        tst.subject.setMode(.background, online: true)
        // Should not send init event while in background, even if set to background again.
        tst.subject.setMode(.background, online: true)

        tst.expectNoEvent()

        // Should sent init once in foreground
        tst.subject.setMode(.foreground, online: true)
        let published = tst.takeEvent()
        XCTAssertEqual(published.kind, .diagnosticInit)
        XCTAssertEqual(published.id.diagnosticId, tst.diagnosticId.diagnosticId)
        XCTAssertEqual(published.id.sdkKeySuffix, tst.diagnosticId.sdkKeySuffix)
        XCTAssertTrue(published is DiagnosticInit)
        tst.stop()
    }

    func testInitEventWaitsForTheLaunchGateWhereEventsDoNotPersist() {
        let tst = TestContext()
        tst.queueResponse(status: 202)
        let events = DirectEventProcessor(service: tst.service, onSyncComplete: nil,
                                          store: EventStore.temporary(capacity: 10, persistEvents: false),
                                          pacing: DirectEventProcessor.Pacing(launchDelay: 0.5, gap: 0)).started()
        tst.subject.sendInitAfterLaunchGate(of: events)
        events.isOnline = true
        tst.subject.setMode(.foreground, online: true)

        tst.expectNoEvent()
        XCTAssertEqual(tst.takeEvent().kind, .diagnosticInit)
        events.isOnline = false
        tst.stop()
    }

    func testInitEventGoingOfflineBeforeTheLaunchGateOpensWaitsForOnline() {
        let tst = TestContext()
        tst.queueResponse(status: 202)
        let events = DirectEventProcessor(service: tst.service, onSyncComplete: nil,
                                          store: EventStore.temporary(capacity: 10, persistEvents: false),
                                          pacing: DirectEventProcessor.Pacing(launchDelay: 0.3, gap: 0)).started()
        tst.subject.sendInitAfterLaunchGate(of: events)
        events.isOnline = true
        tst.subject.setMode(.foreground, online: true)
        events.isOnline = false

        Thread.sleep(forTimeInterval: 0.5)
        tst.expectNoEvent()

        events.isOnline = true
        XCTAssertEqual(tst.takeEvent().kind, .diagnosticInit)
        events.isOnline = false
        tst.stop()
    }

    func testInitEventHeldAtTheLaunchGateLetsAProcessorClosedMeanwhileGo() {
        let tst = TestContext()
        weak var closedProcessor: DirectEventProcessor?
        autoreleasepool {
            let events = DirectEventProcessor(service: tst.service, onSyncComplete: nil,
                                              store: EventStore.temporary(capacity: 10, persistEvents: false),
                                              pacing: DirectEventProcessor.Pacing(launchDelay: 60, gap: 0)).started()
            closedProcessor = events
            tst.subject.sendInitAfterLaunchGate(of: events)
            events.isOnline = true
            tst.subject.setMode(.foreground, online: true)
            events.flushAtClose {}
            events.isOnline = false
        }

        let deadline = Date().addingTimeInterval(2)
        while closedProcessor != nil && Date() < deadline {
            Thread.sleep(forTimeInterval: 0.01)
        }
        XCTAssertNil(closedProcessor)
        tst.expectNoEvent()
        tst.stop()
    }

    func testRetries() {
        let tst = TestContext()
        tst.queueResponse(status: 500)
        tst.queueResponse(withError: true)
        tst.subject.setMode(.foreground, online: true)

        var published = tst.takeEvent()
        XCTAssertEqual(published.kind, .diagnosticInit)
        published = tst.takeEvent()
        XCTAssertEqual(published.kind, .diagnosticInit)

        tst.expectNoEvent()
        tst.stop()
    }
}
