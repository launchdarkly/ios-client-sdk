import Foundation
import Quick
import Nimble
@testable import LaunchDarkly

final class EventStoreSpec: QuickSpec {
    override func spec() {
        stagingSpec()
        recoverySpec()
        corruptionSpec()
        batchSpec()
        capacitySpec()
        byteCapacitySpec()
        batchSizeSpec()
        expirySpec()
        fallbackSpec()
        optOutSpec()
        multiProcessSpec()
        spellingSpec()
        withoutPersistenceSpec()
        if SystemCapabilities.sharesContainerWithOtherInstances {
            lockedInstancesSpec()
        }
    }

    private func lockedInstancesSpec() {
        // A Mac runs a second instance of an application over the same directory on request.
        describe("live instances holding their logs locked") {
            var first: EventStore!
            afterEach {
                first.deleteEverything()
            }

            func instance() -> EventStore {
                EventStore(directory: first.directory!, capacity: 100, logger: .disabled)
            }

            beforeEach {
                first = EventStore(directory: EventStore.temporary().directory!, capacity: 100, logger: .disabled)
            }

            it("gives each a log of its own, and leaves the first's alone") {
                _ = first.stage(EventStoreSpec.payload("first"))
                first.commit()

                let second = instance()
                second.preparePayloadsFromInterruptedLogs()
                expect(second.pendingBatches()).to(beEmpty())

                _ = second.stage(EventStoreSpec.payload("second"))
                second.commit()
                expect(second.openLogUrl!) != first.openLogUrl!

                _ = first.stage(EventStoreSpec.payload("first-again"))
                first.commit()
                let fromFirst = first.closeBatch()
                let fromSecond = second.closeBatch()
                expect(EventStoreSpec.keys(ofBody: fromFirst.flatMap { try? first.body(of: $0) })) == ["first", "first-again"]
                expect(EventStoreSpec.keys(ofBody: fromSecond.flatMap { try? second.body(of: $0) })) == ["second"]
            }

            it("leaves a log another process holds locked alone until the lock is let go") {
                var ended: EventStore? = instance()
                _ = ended?.stage(EventStoreSpec.payload("held"))
                ended?.commit()
                let log = ended!.openLogUrl!
                ended = nil
                // A descriptor of its own, as another live instance's would be, so nothing in this process knows of it.
                let held = EventLogFile.openLocked(log, flags: O_RDONLY)!

                first.preparePayloadsFromInterruptedLogs()
                expect(first.pendingBatches()).to(beEmpty())

                held.close()
                first.preparePayloadsFromInterruptedLogs()
                expect(EventStoreSpec.keys(ofBody: first.pendingBatches().first.flatMap { try? first.body(of: $0) })) == ["held"]
            }

            it("recovers the log an instance that has ended left open") {
                _ = first.stage(EventStoreSpec.payload("first"))
                first.commit()

                var ended: EventStore? = instance()
                _ = ended?.stage(EventStoreSpec.payload("from-the-ended-instance"))
                ended?.commit()
                // Going away closes its descriptor, which releases the lock, as the process dying would.
                ended = nil

                let next = instance()
                next.preparePayloadsFromInterruptedLogs()
                let batches = next.pendingBatches()
                expect(batches.count) == 1
                expect(EventStoreSpec.keys(ofBody: batches.first.flatMap { try? next.body(of: $0) })) == ["from-the-ended-instance"]
            }

            it("closes its log into a batch at close, and stages, writes and closes nothing afterwards, at its end included") {
                var closing: EventStore? = instance()
                _ = closing?.stage(EventStoreSpec.payload("before-close"))
                closing?.close()

                expect(closing?.admitsEvent(heldElsewhere: 0, capacity: 100)) == false
                expect(closing?.stage(EventStoreSpec.payload("after-close"))) == false
                closing?.commit()
                expect(closing?.closeBatch()).to(beNil())
                closing = nil

                let files = try FileManager.default.contentsOfDirectory(atPath: first.directory!.path)
                expect(files.filter { $0.hasPrefix(EventDirectory.logPrefix) }).to(beEmpty())
                // Listed by a store in this process at once, with no recovery run.
                let batches = first.pendingBatches()
                expect(batches.count) == 1
                expect(EventStoreSpec.keys(ofBody: batches.first.flatMap { try? first.body(of: $0) })) == ["before-close"]
            }

            it("recovers the log a previous run left open, once nothing holds it") {
                _ = first.stage(EventStoreSpec.payload("left-open"))
                first.commit()
                let directory = first.directory!
                first = nil
                first = EventStore(directory: directory, capacity: 100, logger: .disabled)

                first.preparePayloadsFromInterruptedLogs()
                let batches = first.pendingBatches()
                expect(batches.count) == 1
                expect(EventStoreSpec.keys(ofBody: batches.first.flatMap { try? first.body(of: $0) })) == ["left-open"]
            }
        }
    }

    private func multiProcessSpec() {
        describe("several processes sharing a directory") {
            var app: EventStore!
            afterEach {
                app.deleteEverything()
            }

            /// Another process of the same application, using the same directory. Unlocked, as on an iPhone or iPad,
            /// where the logs a live store has open are known without one.
            func otherProcess() -> EventStore {
                EventStore.sharing(app.directory!)
            }

            beforeEach {
                app = EventStore.sharing(EventStore.temporary().directory!)
            }

            it("leaves a log another process still has open where it is, so that process's later events reach it") {
                _ = app.stage(EventStoreSpec.payload("before"))
                app.commit()

                // Starting up, the other process recovers what no live process holds, and nothing else.
                let widget = otherProcess()
                widget.preparePayloadsFromInterruptedLogs()
                expect(widget.pendingBatches()).to(beEmpty())

                _ = app.stage(EventStoreSpec.payload("after"))
                app.commit()
                let batch = app.closeBatch()
                expect(batch?.eventCount) == 2
                expect(EventStoreSpec.keys(ofBody: batch.flatMap { try? app.body(of: $0) })) == ["before", "after"]
            }

            it("keeps each process's events in a log of its own") {
                let widget = otherProcess()
                _ = app.stage(EventStoreSpec.payload("from-app"))
                app.commit()
                _ = widget.stage(EventStoreSpec.payload("from-widget"))
                widget.commit()

                expect(app.openLogUrl!) != widget.openLogUrl!
                let fromApp = app.closeBatch()
                let fromWidget = widget.closeBatch()
                expect(EventStoreSpec.keys(ofBody: fromApp.flatMap { try? app.body(of: $0) })) == ["from-app"]
                expect(EventStoreSpec.keys(ofBody: fromWidget.flatMap { try? widget.body(of: $0) })) == ["from-widget"]
            }

            it("delivers a batch another process closed, since that process may never run again") {
                _ = app.stage(EventStoreSpec.payload("closed-by-app"))
                let closed = app.closeBatch()

                let widget = otherProcess()
                widget.preparePayloadsFromInterruptedLogs()
                expect(closed).toNot(beNil())
                expect(widget.pendingBatches().map(\.payloadId)) == [closed?.payloadId].compactMap { $0 }
            }

            it("recovers the log a process that has ended left open, whichever process it was") {
                var widget: EventStore? = otherProcess()
                _ = widget?.stage(EventStoreSpec.payload("left-open"))
                widget?.commit()
                // Going away closes its log, as the process ending would.
                widget = nil

                app.preparePayloadsFromInterruptedLogs()
                let batches = app.pendingBatches()
                expect(batches.count) == 1
                expect(EventStoreSpec.keys(ofBody: batches.first.flatMap { try? app.body(of: $0) })) == ["left-open"]
            }

            it("names a log for a UUID rather than for the process") {
                _ = app.stage(EventStoreSpec.payload("named"))
                app.commit()

                let logs = try FileManager.default.contentsOfDirectory(atPath: app.directory!.path)
                    .filter { $0.hasPrefix(EventDirectory.logPrefix) }
                expect(logs.count) == 1
                expect(logs.first.flatMap { UUID(uuidString: String($0.dropFirst(EventDirectory.logPrefix.count))) }).toNot(beNil())
                expect(try FileManager.default.contentsOfDirectory(atPath: app.directory!.path)
                    .filter { $0.hasPrefix(EventDirectory.openingLogPrefix) }).to(beEmpty())
            }
        }
    }

    /// A directory spelled otherwise than a listing spells what is in it. An iOS device's temporary directory is spelled
    /// through `/private`, which path resolution drops only from a path that exists, and a listing keeps.
    private func spellingSpec() {
        if EventStoreSpec.spelledThroughPrivate(FileManager.default.temporaryDirectory) != nil {
            spellingExamples("a directory spelled through /private") {
                let root = EventStoreSpec.spelledThroughPrivate(EventStore.temporaryDirectory())!
                return (root, [root])
            }
        }
        spellingExamples("a directory reached through a symbolic link") {
            let real = EventStore.temporaryDirectory()
            try FileManager.default.createDirectory(at: real, withIntermediateDirectories: true)
            let link = real.deletingLastPathComponent().appendingPathComponent(real.lastPathComponent + "-link", isDirectory: true)
            try FileManager.default.createSymbolicLink(at: link, withDestinationURL: real)
            return (link, [link, real])
        }
    }

    /// - Parameter makeRoot: where the stores' directories go, and what to remove once the example is done.
    private func spellingExamples(_ description: String, makeRoot: @escaping () throws -> (root: URL, removing: [URL])) {
        describe(description) {
            var removing: [URL] = []
            afterEach {
                removing.forEach { try? FileManager.default.removeItem(at: $0) }
                removing = []
            }
            func root() throws -> URL {
                let made = try makeRoot()
                removing += made.removing
                return made.root
            }

            it("keeps the log another store in this process has open out of recovery") {
                let app = EventStore.sharing(try root().appendingPathComponent("app.current", isDirectory: true))
                _ = app.stage(EventStoreSpec.payload("before"))
                app.commit()

                let widget = EventStore.sharing(app.directory!)
                widget.preparePayloadsFromInterruptedLogs()
                expect(widget.pendingBatches()).to(beEmpty())

                _ = app.stage(EventStoreSpec.payload("after"))
                app.commit()
                let batch = app.closeBatch()
                expect(EventStoreSpec.keys(ofBody: batch.flatMap { try? app.body(of: $0) })) == ["before", "after"]
            }

            it("keeps its own open log from expiry, however long since it was written") {
                let store = EventStore.sharing(try root().appendingPathComponent("app.current", isDirectory: true))
                _ = store.stage(EventStoreSpec.payload("own"))
                store.commit()
                try EventStoreSpec.age(store.openLogUrl!, byDays: 8)

                expect(store.discardExpired()) == 0
                expect(EventStoreSpec.keys(of: store)) == ["own"]
            }

            it("keeps the directory of another environment open in this process from expiry") {
                let environments = try root()
                let open = EventStore.sharing(environments.appendingPathComponent("app.open", isDirectory: true))
                _ = open.stage(EventStoreSpec.payload("open"))
                _ = open.closeBatch()
                try EventStoreSpec.age(contentsOf: open.directory!, byDays: 30)

                let store = EventStore.sharing(environments.appendingPathComponent("app.current", isDirectory: true))
                expect(store.discardExpired()) == 0
                expect(open.pendingBatches().count) == 1
            }
        }
    }

    /// `directory` spelled through `/private`; nil where it is not under `/var`, as in the iOS simulator.
    private static func spelledThroughPrivate(_ directory: URL) -> URL? {
        let path = directory.standardizedFileURL.path
        if path.hasPrefix("/private/var/") {
            return directory
        }
        guard path.hasPrefix("/var/")
        else { return nil }
        return URL(fileURLWithPath: "/private" + path, isDirectory: true)
    }

    private func optOutSpec() {
        describe("a store the application did not ask to persist") {
            var store: EventStore!
            beforeEach {
                store = EventStore.temporary(persistEvents: false)
            }
            afterEach {
                store.deleteEverything()
            }

            it("writes nothing to the disk, so the directory is never even created") {
                // Given the directory rather than asked for it, because this store has none to give: it is told to
                // keep events off the disk, and so is built without anywhere to put them.
                let directory = EventStore.temporaryDirectory()
                let store = EventStore(directory: directory, capacity: 100, persistEvents: false, logger: .disabled)
                defer { try? FileManager.default.removeItem(at: directory) }

                _ = store.stage(EventStoreSpec.payload("held"))
                store.commit()

                expect(store.directory).to(beNil())
                expect(FileManager.default.fileExists(atPath: directory.path)) == false
                expect(EventStoreSpec.keys(of: EventStore.sharing(directory))).to(beEmpty())
            }

            it("delivers the events from memory, so opting out costs durability and nothing else") {
                _ = store.stage(EventStoreSpec.payload("held"))
                let batch = store.closeBatch()!

                expect(batch.eventCount) == 1
                expect(store.pendingEventCount) == 1
                expect(try store.body(of: batch)) == Data("[{\"kind\":\"custom\",\"key\":\"held\"}]".utf8)
            }

            it("asks the filesystem nothing, even about a batch it does not hold") {
                var reads = 0
                let directory = EventStore.temporaryDirectory()
                let store = EventStore(directory: directory,
                                       capacity: 100,
                                       persistEvents: false,
                                       logger: .disabled,
                                       readFile: { _ in
                                           reads += 1
                                           return Data()
                                       })
                defer { try? FileManager.default.removeItem(at: directory) }

                _ = store.stage(EventStoreSpec.payload("held"))
                let batch = store.closeBatch()
                expect(store.pendingBatches().map(\.payloadId)) == [batch?.payloadId]
                expect(EventStoreSpec.keys(ofBody: batch.flatMap { try? store.body(of: $0) })) == ["held"]
                batch.map(store.remove)

                // A batch this store never closed, which is what sends the paths that form a file URL down the branch
                // that would otherwise ask the filesystem about it.
                let stranger = EventBatch(payloadId: UUID().uuidString, eventCount: 1)
                expect(try store.body(of: stranger)).to(beNil())
                store.remove(stranger)

                expect(reads) == 0
                expect(store.directory).to(beNil())
                expect(FileManager.default.fileExists(atPath: directory.path)) == false
            }

            it("leaves alone what a run that did persist left behind, for the next run that persists") {
                let persisting = EventStore.temporary()
                defer { persisting.deleteEverything() }
                _ = persisting.stage(EventStoreSpec.payload("closed"))
                persisting.commit()
                expect(persisting.closeBatch()).toNot(beNil())
                _ = persisting.stage(EventStoreSpec.payload("open"))
                persisting.commit()

                let withoutPersistence = EventStore.sharing(persisting.directory!, persistEvents: false)
                withoutPersistence.preparePayloadsFromInterruptedLogs()
                expect(withoutPersistence.pendingBatches()).to(beEmpty())
                expect(withoutPersistence.pendingEventCount) == 0

                _ = withoutPersistence.stage(EventStoreSpec.payload("in-memory"))
                let own = withoutPersistence.closeBatch()
                expect(withoutPersistence.pendingBatches().map(\.payloadId)) == [own?.payloadId]

                let persistingAgain = persisting.nextRun()
                persistingAgain.preparePayloadsFromInterruptedLogs()
                let bodies = persistingAgain.pendingBatches().map { EventStoreSpec.keys(ofBody: try? persistingAgain.body(of: $0)) }
                expect(bodies) == [["closed"], ["open"]]
            }
        }
    }

    /// A store that can never write, because the directory it was given sits underneath a regular file and so cannot
    /// be created. Standing in for the full disk and the revoked permission, neither of which a test can arrange.
    private static func unwritableStore(capacity: Int = 100) -> EventStore {
        let blocker = FileManager.default.temporaryDirectory
            .appendingPathComponent("com.launchdarkly.tests.events", isDirectory: true)
            .appendingPathComponent(UUID().uuidString)
        try? FileManager.default.createDirectory(at: blocker.deletingLastPathComponent(),
                                                 withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: blocker.path, contents: Data("not a directory".utf8))

        return EventStore(directory: blocker.appendingPathComponent("store", isDirectory: true),
                          capacity: capacity,
                          logger: .disabled)
    }

    /// A store reading the same directory as another, standing in for another process: it sees the batches, and leaves
    /// alone the log the live store appends to. `nextRun()` stands in for the next run of the application.
    private static func reader(sharing store: EventStore,
                               readFile: @escaping (URL) throws -> Data = { try Data(contentsOf: $0) }) -> EventStore {
        EventStore.sharing(store.directory!, readFile: readFile)
    }

    /// The one `ready-` file in a store's directory.
    private static func onlyBatchFile(in store: EventStore) throws -> URL {
        try FileManager.default
            .contentsOfDirectory(at: store.directory!, includingPropertiesForKeys: nil)
            .first { $0.lastPathComponent.hasPrefix("ready-") }!
    }

    /// Renames a batch to the name a version that did not count them in the name gave it, which is what such a
    /// version leaves behind for this one to deliver.
    @discardableResult
    private static func asUncountedName(_ batch: URL) throws -> URL {
        let name = batch.lastPathComponent
        let renamed = batch.deletingLastPathComponent()
            .appendingPathComponent(String(name[..<name.lastIndex(of: "-")!]))
        try FileManager.default.moveItem(at: batch, to: renamed)
        return renamed
    }

    /// Renames a batch to a name a later version might give it, holding events this version would otherwise read.
    @discardableResult
    private static func asAnotherVersionsBatch(_ batch: URL) throws -> URL {
        // Fields this version would take for a payload ID and a count, were the name its own.
        let renamed = batch.deletingLastPathComponent().appendingPathComponent("ready-v2-7.\(UUID().uuidString)")
        try FileManager.default.moveItem(at: batch, to: renamed)
        return renamed
    }

    /// What a process out of file descriptors gets for a file that is perfectly intact.
    private static func readFailing(while failing: @escaping () -> Bool) -> (URL) throws -> Data {
        { url in
            guard !failing()
            else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(EMFILE)) }
            return try Data(contentsOf: url)
        }
    }

    /// Puts a read-only open of the same file behind the log's descriptor, so that cutting it back fails while the file
    /// itself can still be renamed or removed.
    private static func refuseTruncating(_ file: EventLogFile) {
        var path = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        guard fcntl(file.descriptor, F_GETPATH, &path) == 0
        else { return fail("could not find the log's path") }
        let readOnly = open(path, O_RDONLY)
        guard readOnly >= 0
        else { return fail("could not reopen the log") }
        _ = dup2(readOnly, file.descriptor)
        _ = close(readOnly)
    }

    private static func payload(_ key: String) -> Data {
        Data("{\"kind\":\"custom\",\"key\":\"\(key)\"}".utf8)
    }

    /// The events of the page-cache persistence spec's worked example (Appendix A).
    private static let workedExampleEvents = [Data(#"{"kind":"custom","key":"checkout-opened"}"#.utf8),
                                              Data(#"{"kind":"identify","context":{"key":"u"}}"#.utf8)]

    /// The worked example's log, byte for byte: the file header, then a frame per event. The Android SDK's
    /// `EventLogFormatTest` holds the same bytes, so a drift on either side fails one suite or the other.
    private static let workedExample = bytes(hex: """
        4C444556 0001
        0001 00000029 7B226B696E64223A22637573746F6D222C226B6579223A22636865636B6F75742D6F70656E6564227D 194AD1F0
        0001 00000029 7B226B696E64223A226964656E74696679222C22636F6E74657874223A7B226B6579223A2275227D7D C549D122
        """)

    private static let workedExampleBody = Data(#"[{"kind":"custom","key":"checkout-opened"},{"kind":"identify","context":{"key":"u"}}]"#.utf8)

    private static func bytes(hex: String) -> Data {
        let digits = Array(hex.filter { !$0.isWhitespace })
        return Data(stride(from: 0, to: digits.count, by: 2).map { UInt8(String(digits[$0...$0 + 1]), radix: 16)! })
    }

    /// Where each frame of a log written by this version starts.
    private static func frameOffsets(in log: Data) -> [Int] {
        var offsets: [Int] = []
        var cursor = EventLogFormat.fileHeaderSize
        while cursor + EventLogFormat.frameOverhead <= log.count {
            offsets.append(cursor)
            cursor += EventLogFormat.frameOverhead + Int(EventLogFormat.readUInt32(log, at: cursor + 2))
        }
        return offsets
    }

    /// An event whose frame is exactly `frameBytes` long, padded out in a `data` field.
    private static func payload(framedIn frameBytes: Int, key: String) -> Data {
        let bare = "{\"kind\":\"custom\",\"key\":\"\(key)\",\"data\":\"\"}"
        let padding = frameBytes - EventLogFormat.frameOverhead - bare.utf8.count
        precondition(padding >= 0, "\(key) does not fit in \(frameBytes) bytes")
        return Data("{\"kind\":\"custom\",\"key\":\"\(key)\",\"data\":\"\(String(repeating: "x", count: padding))\"}".utf8)
    }

    private static func keys(of store: EventStore) -> [String] {
        keys(in: store.pendingEventPayloads())
    }

    private static func keys(in payloads: [Data]) -> [String] {
        payloads.compactMap {
            guard case .object(let fields) = try? JSONDecoder().decode(LDValue.self, from: $0),
                  case .string(let key) = fields["key"]
            else { return nil }
            return key
        }
    }

    private func stagingSpec() {
        describe("staging") {
            var store: EventStore!
            beforeEach {
                store = EventStore.temporary()
            }
            afterEach {
                store.deleteEverything()
            }

            it("keeps a staged event out of the log until it is committed") {
                _ = store.stage(EventStoreSpec.payload("staged-only"))

                expect(EventStoreSpec.keys(in: store.payloadsOnDisk)).to(beEmpty())
                expect(store.pendingEventCount) == 1
            }

            it("puts a committed event where another process would find it") {
                _ = store.stage(EventStoreSpec.payload("committed"))
                store.commit()

                expect(EventStoreSpec.keys(in: store.payloadsOnDisk)) == ["committed"]
            }

            it("never writes on its own, however much is staged") {
                // When to write is the caller's decision. 64 KB is well past what a store that wrote on its own would
                // let build up.
                let event = EventStoreSpec.payload(String(repeating: "p", count: 1_024))
                for _ in 0..<64 {
                    _ = store.stage(event)
                }

                expect(store.payloadsOnDisk).to(beEmpty())
                expect(store.pendingEventCount) == 64

                store.commit()

                expect(store.payloadsOnDisk.count) == 64
            }

            it("keeps events in the order they were recorded") {
                for index in 0..<5 {
                    _ = store.stage(EventStoreSpec.payload("event-\(index)"))
                }
                store.commit()

                expect(EventStoreSpec.keys(in: store.payloadsOnDisk)) == ["event-0", "event-1", "event-2", "event-3", "event-4"]
            }
        }
    }

    private func recoverySpec() {
        describe("recovering a log a previous run left open") {
            var store: EventStore!
            afterEach {
                store.deleteEverything()
            }

            it("delivers the events as a batch") {
                store = EventStore.temporary()
                _ = store.stage(EventStoreSpec.payload("survived"))
                store.commit()

                // Nothing closed the log, as nothing would if the process had died here.
                let next = store.nextRun()
                next.preparePayloadsFromInterruptedLogs()

                let batches = next.pendingBatches()
                expect(batches.count) == 1
                expect(batches.first?.eventCount) == 1
                expect(try next.body(of: batches[0])) == Data("[{\"kind\":\"custom\",\"key\":\"survived\"}]".utf8)
            }

            it("delivers the worked example's log, as the Android SDK writes it") {
                store = EventStore.temporary()
                _ = store.stage(EventStoreSpec.payload("replaced"))
                store.commit()
                try EventStoreSpec.workedExample.write(to: store.openLogUrl!)

                let next = store.nextRun()
                next.preparePayloadsFromInterruptedLogs()

                let batches = next.pendingBatches()
                expect(batches.map { $0.eventCount }) == [2]
                expect(try next.body(of: batches[0])) == EventStoreSpec.workedExampleBody
            }

            it("closes off a log in a format this version does not read as one event, for the delivery to count the loss") {
                store = EventStore.temporary()
                _ = store.stage(EventStoreSpec.payload("unreadable"))
                store.commit()
                let log = store.openLogUrl!
                var corrupted = try Data(contentsOf: log)
                corrupted[4] = 0xFF
                corrupted[5] = 0xFF
                try corrupted.write(to: log)

                let next = store.nextRun()
                next.preparePayloadsFromInterruptedLogs()

                let leftOpen = next.directory!.appendingPathComponent(log.lastPathComponent)
                expect(FileManager.default.fileExists(atPath: leftOpen.path)) == false
                let batches = next.pendingBatches()
                expect(batches.map { $0.eventCount }) == [1]
                expect(next.pendingEventCount) == 1
                guard let batch = batches.first
                else { return }
                expect { try next.body(of: batch) }.to(throwError(errorType: UnreadableBatch.self))
            }

            it("leaves nothing behind when the log held no events") {
                store = EventStore.temporary()
                _ = store.stage(EventStoreSpec.payload("only"))
                store.commit()
                let batch = store.closeBatch()
                store.remove(batch!)

                let next = store.nextRun()
                next.preparePayloadsFromInterruptedLogs()

                expect(next.pendingBatches()).to(beEmpty())
                expect(next.pendingEventCount) == 0
            }

            it("keeps this run's events out of it, even when this run commits before recovery is asked for") {
                store = EventStore.temporary()
                for index in 0..<2 {
                    _ = store.stage(EventStoreSpec.payload("previous-\(index)"))
                }
                store.commit()
                // The previous run died partway through writing its last frame.
                let log = store.openLogUrl!
                try Data(contentsOf: log).dropLast(3).write(to: log)

                let next = store.nextRun()
                _ = next.stage(EventStoreSpec.payload("this-run"))
                next.commit()
                next.preparePayloadsFromInterruptedLogs()
                _ = next.stage(EventStoreSpec.payload("later"))
                next.commit()
                _ = next.closeBatch()

                let bodies = next.pendingBatches().map { EventStoreSpec.keys(ofBody: try? next.body(of: $0)) }
                expect(bodies) == [["previous-0"], ["this-run", "later"]]
                expect(next.pendingEventCount) == 3
            }

            it("reads the log without holding up a commit") {
                store = EventStore.temporary()
                _ = store.stage(EventStoreSpec.payload("from-the-previous-run"))
                store.commit()

                let reading = DispatchSemaphore(value: 0)
                let release = DispatchSemaphore(value: 0)
                let next = store.nextRun(readFile: { url in
                    if url.lastPathComponent.hasPrefix(EventDirectory.logPrefix) {
                        reading.signal()
                        _ = release.wait(timeout: .now() + 5)
                    }
                    return try Data(contentsOf: url)
                })
                let recovered = DispatchSemaphore(value: 0)
                DispatchQueue.global().async {
                    next.preparePayloadsFromInterruptedLogs()
                    recovered.signal()
                }
                expect(reading.wait(timeout: .now() + 5)) == .success

                // Recovery is partway through reading the log, which a commit does not wait for.
                let committed = DispatchSemaphore(value: 0)
                DispatchQueue.global().async {
                    _ = next.stage(EventStoreSpec.payload("this-run"))
                    next.commit()
                    committed.signal()
                }
                expect(committed.wait(timeout: .now() + 2)) == .success
                release.signal()
                expect(recovered.wait(timeout: .now() + 5)) == .success

                expect(next.pendingEventCount) == 2
                let batches = next.pendingBatches()
                expect(batches.count) == 1
                expect(EventStoreSpec.keys(ofBody: try next.body(of: batches[0]))) == ["from-the-previous-run"]
                expect(EventStoreSpec.keys(in: next.payloadsOnDisk)) == ["from-the-previous-run", "this-run"]
            }
        }
    }

    private static func keys(ofBody body: Data?) -> [String] {
        guard let body, case .array(let events)? = try? JSONDecoder().decode(LDValue.self, from: body)
        else { return [] }
        return events.compactMap {
            guard case .object(let fields) = $0, case .string(let key) = fields["key"]
            else { return nil }
            return key
        }
    }

    private func corruptionSpec() {
        describe("a damaged log") {
            var store: EventStore!
            afterEach {
                store.deleteEverything()
            }

            it("keeps every event before a frame the writer did not finish") {
                store = EventStore.temporary()
                for index in 0..<3 {
                    _ = store.stage(EventStoreSpec.payload("event-\(index)"))
                }
                store.commit()

                // A process killed partway through a write leaves the last frame short of its declared length.
                let log = store.openLogUrl!
                let whole = try Data(contentsOf: log)
                try whole.dropLast(8).write(to: log)

                expect(EventStoreSpec.keys(in: store.payloadsOnDisk)) == ["event-0", "event-1"]
            }

            context("where the storage changed a frame after it was written") {
                var log: URL!
                var second: Int!
                beforeEach {
                    store = EventStore.temporary()
                    for index in 0..<3 {
                        _ = store.stage(EventStoreSpec.payload("event-\(index)"))
                    }
                    store.commit()
                    log = store.openLogUrl!
                    second = EventStoreSpec.frameOffsets(in: try! Data(contentsOf: log))[1]
                }

                it("keeps every event before a payload with a flipped bit") {
                    var damaged = try Data(contentsOf: log)
                    damaged[second + EventLogFormat.frameHeaderSize + 3] ^= 0x04
                    try damaged.write(to: log)

                    expect(EventStoreSpec.keys(in: store.payloadsOnDisk)) == ["event-0"]
                }

                it("keeps every event before a zero-filled payload") {
                    var damaged = try Data(contentsOf: log)
                    let start = second + EventLogFormat.frameHeaderSize
                    let size = Int(EventLogFormat.readUInt32(damaged, at: second + 2))
                    damaged.replaceSubrange(start..<(start + size), with: Data(count: size))
                    try damaged.write(to: log)

                    expect(EventStoreSpec.keys(in: store.payloadsOnDisk)) == ["event-0"]
                }

                it("keeps every event before a damaged checksum") {
                    var damaged = try Data(contentsOf: log)
                    let size = Int(EventLogFormat.readUInt32(damaged, at: second + 2))
                    damaged[second + EventLogFormat.frameHeaderSize + size + 1] ^= 0x10
                    try damaged.write(to: log)

                    expect(EventStoreSpec.keys(in: store.payloadsOnDisk)) == ["event-0"]
                }

                it("keeps every event before a size that still fits in the file") {
                    // A size that is merely wrong rather than impossible passes every bound a torn tail is caught by,
                    // and would have the reader start the next frame partway through this one's payload.
                    var damaged = try Data(contentsOf: log)
                    damaged[second + 5] -= 1
                    try damaged.write(to: log)

                    expect(EventStoreSpec.keys(in: store.payloadsOnDisk)) == ["event-0"]
                }

                it("keeps every event before a size with its top bit set") {
                    // Past Int32.max, so where Int is 32 bits it has to be rejected before it is converted.
                    var damaged = try Data(contentsOf: log)
                    damaged[second + 2] |= 0x80
                    try damaged.write(to: log)

                    expect(EventStoreSpec.keys(in: store.payloadsOnDisk)) == ["event-0"]
                }
            }

            it("loses a batch whose first frame is damaged, rather than taking it for one with nothing to send") {
                store = EventStore.temporary()
                _ = store.stage(EventStoreSpec.payload("damaged"))
                let batch = store.closeBatch()!
                let file = try EventStoreSpec.onlyBatchFile(in: store)
                var damaged = try Data(contentsOf: file)
                damaged[EventLogFormat.fileHeaderSize + EventLogFormat.frameHeaderSize] ^= 0x01
                try damaged.write(to: file)

                expect { try store.body(of: batch) }.to(throwError(errorType: UnreadableBatch.self))
            }

            it("lists a batch named without a count whose first frame is damaged as one event, and loses it") {
                store = EventStore.temporary()
                _ = store.stage(EventStoreSpec.payload("damaged"))
                _ = store.closeBatch()
                let file = try EventStoreSpec.asUncountedName(EventStoreSpec.onlyBatchFile(in: store))
                var damaged = try Data(contentsOf: file)
                damaged[EventLogFormat.fileHeaderSize + EventLogFormat.frameHeaderSize] ^= 0x01
                try damaged.write(to: file)

                // Counted as no events, it would be dropped as a loss of none, which no flush hears about.
                let next = EventStoreSpec.reader(sharing: store)
                let batches = next.pendingBatches()
                expect(batches.map { $0.eventCount }) == [1]
                guard let batch = batches.first
                else { return }
                expect { try next.body(of: batch) }.to(throwError(errorType: UnreadableBatch.self))
            }

            it("says how many events made it into the body of a batch damaged after its first frame") {
                store = EventStore.temporary()
                ["first", "second", "third"].forEach { _ = store.stage(EventStoreSpec.payload($0)) }
                let batch = store.closeBatch()!
                let file = try EventStoreSpec.onlyBatchFile(in: store)
                var damaged = try Data(contentsOf: file)
                damaged[damaged.count - 1] ^= 0x01
                try damaged.write(to: file)

                let payload = try store.payload(of: batch)
                expect(batch.eventCount) == 3
                expect(payload?.eventCount) == 2
                expect(EventStoreSpec.keys(ofBody: payload?.body)) == ["first", "second"]
            }

            it("sends no frames a failed write left behind where it could not be cut back") {
                store = EventStore.temporary()
                _ = store.stage(EventStoreSpec.payload("written"))
                let batch = store.closeBatch()!
                let file = try EventStoreSpec.onlyBatchFile(in: store)
                // Whole frames past the one the batch was closed holding, which memory delivers instead.
                var leftBehind = try Data(contentsOf: file)
                leftBehind.append(EventLogFormat.frame(for: EventStoreSpec.payload("from-memory")))
                try leftBehind.write(to: file)

                expect(EventStoreSpec.keys(ofBody: try? store.body(of: batch))) == ["written"]
                let next = store.nextRun()
                let listed = next.pendingBatches()
                expect(listed.map { $0.eventCount }) == [1]
                expect(EventStoreSpec.keys(ofBody: listed.first.flatMap { try? next.body(of: $0) })) == ["written"]
            }

            it("is kept for a later listing when a batch named without a count cannot be read") {
                store = EventStore.temporary()
                _ = store.stage(EventStoreSpec.payload("kept"))
                store.commit()
                _ = store.closeBatch()
                try EventStoreSpec.asUncountedName(EventStoreSpec.onlyBatchFile(in: store))

                var failing = true
                let next = EventStoreSpec.reader(sharing: store,
                                                 readFile: EventStoreSpec.readFailing(while: { failing }))
                expect(next.pendingBatches()).to(beEmpty())

                // A read can fail on an intact file, as it does in a process out of file descriptors, so the batch has
                // to still be there once reads work again.
                failing = false
                let batches = next.pendingBatches()
                expect(batches.count) == 1
                expect(EventStoreSpec.keys(ofBody: try next.body(of: batches[0]))) == ["kept"]
            }

            it("is listed even while reads are failing when its name counts it") {
                store = EventStore.temporary()
                _ = store.stage(EventStoreSpec.payload("kept"))
                _ = store.closeBatch()

                // The read a listing used to need is the one a process out of file descriptors cannot make. With the
                // count in the name there is nothing to read until the batch is sent, and a body that cannot be read
                // is a delivery to retry rather than a batch that is invisible until it can be.
                let next = EventStoreSpec.reader(sharing: store,
                                                 readFile: EventStoreSpec.readFailing(while: { true }))
                let batches = next.pendingBatches()
                expect(batches.count) == 1
                expect(batches[0].eventCount) == 1
                expect { try next.body(of: batches[0]) }.to(throwError())
            }

            it("is a failure to retry, not nothing to send, when a body cannot be read") {
                var failing = false
                store = EventStore.temporary(readFile: EventStoreSpec.readFailing(while: { failing }))
                _ = store.stage(EventStoreSpec.payload("kept"))
                let batch = store.closeBatch()!

                failing = true
                expect { try store.body(of: batch) }.to(throwError())
                // Still the store's to deliver: reporting nothing to send would have it dropped.
                expect(store.pendingBatches()) == [batch]

                failing = false
                expect(EventStoreSpec.keys(ofBody: try store.body(of: batch))) == ["kept"]
            }

            it("is closed off uncounted when a log a previous run left open cannot be read") {
                store = EventStore.temporary()
                _ = store.stage(EventStoreSpec.payload("from-the-previous-run"))
                store.commit()

                var failing = true
                let next = store.nextRun(readFile: EventStoreSpec.readFailing(while: { failing }))
                let leftOpen = next.directory!.appendingPathComponent(store.openLogUrl!.lastPathComponent)
                next.preparePayloadsFromInterruptedLogs()
                // Moved out from under the name recovery looks for, and not deleted.
                expect(FileManager.default.fileExists(atPath: leftOpen.path)) == false

                // The events that are intact are only waiting for a read that works to be counted and delivered.
                _ = next.stage(EventStoreSpec.payload("this-run"))
                next.commit()
                failing = false
                let batches = next.pendingBatches()
                expect(batches.count) == 1
                expect(EventStoreSpec.keys(ofBody: try next.body(of: batches[0]))) == ["from-the-previous-run"]
                expect(EventStoreSpec.keys(in: next.payloadsOnDisk)) == ["from-the-previous-run", "this-run"]
            }

            it("is listed as one event and unreadable when a batch named without a count is in a format this version does not read") {
                store = EventStore.temporary()
                _ = store.stage(EventStoreSpec.payload("unreadable"))
                store.commit()
                _ = store.closeBatch()

                let batchUrl = try EventStoreSpec.asUncountedName(EventStoreSpec.onlyBatchFile(in: store))
                var corrupted = try Data(contentsOf: batchUrl)
                corrupted[4] = 0xFF
                corrupted[5] = 0xFF
                try corrupted.write(to: batchUrl)

                // Left for the delivery that reaches it, which removes it and counts the loss, rather than deleted
                // here uncounted.
                let next = EventStoreSpec.reader(sharing: store)
                let batches = next.pendingBatches()
                expect(batches.map { $0.eventCount }) == [1]
                guard let batch = batches.first
                else { return }
                expect { try next.body(of: batch) }.to(throwError(errorType: UnreadableBatch.self))
                next.remove(batch)
                expect(FileManager.default.fileExists(atPath: batchUrl.path)) == false
            }
        }

        describe("a file larger than this version reads") {
            var store: EventStore!
            beforeEach {
                store = EventStore.temporary()
            }
            afterEach {
                store.deleteEverything()
            }

            it("is closed off as one event where a previous run left it as a log, and unreadable") {
                let log = try EventStoreSpec.tooLargeFile(EventDirectory.logPrefix + UUID().uuidString, in: store)

                store.preparePayloadsFromInterruptedLogs()

                expect(FileManager.default.fileExists(atPath: log.path)) == false
                let batches = store.pendingBatches()
                expect(batches.map { $0.eventCount }) == [1]
                expect { try store.body(of: batches[0]) }.to(throwError(errorType: UnreadableBatch.self))
            }

            it("is listed by the count in its name, and unreadable") {
                try EventStoreSpec.tooLargeFile("ready-v1-\(UUID().uuidString).3", in: store)

                let batches = store.pendingBatches()
                expect(batches.map { $0.eventCount }) == [3]
                expect { try store.body(of: batches[0]) }.to(throwError(errorType: UnreadableBatch.self))
            }

            it("is listed as one event, the fewest it can hold, where its name has no count, and unreadable") {
                try EventStoreSpec.tooLargeFile("ready-v1-\(UUID().uuidString)", in: store)

                let batches = store.pendingBatches()
                expect(batches.map { $0.eventCount }) == [1]
                expect { try store.body(of: batches[0]) }.to(throwError(errorType: UnreadableBatch.self))
            }

            it("is discarded as one event once it expires, where nothing counts it") {
                let uncounted = try EventStoreSpec.tooLargeFile("ready-v1-\(UUID().uuidString)", in: store)
                let log = try EventStoreSpec.tooLargeFile(EventDirectory.logPrefix + UUID().uuidString, in: store)
                try EventStoreSpec.age(uncounted, byDays: 8)
                try EventStoreSpec.age(log, byDays: 8)

                expect(store.discardExpired()) == 2
                expect(FileManager.default.fileExists(atPath: uncounted.path)) == false
                expect(FileManager.default.fileExists(atPath: log.path)) == false
            }
        }
    }

    /// A file in the store's directory one byte past the largest this version reads, starting as a log does.
    @discardableResult
    private static func tooLargeFile(_ name: String, in store: EventStore) throws -> URL {
        try FileManager.default.createDirectory(at: store.directory!, withIntermediateDirectories: true)
        let file = store.directory!.appendingPathComponent(name)
        var contents = EventLogFormat.fileHeader
        contents.append(Data(count: EventDirectory.maxReadSize + 1 - contents.count))
        try contents.write(to: file)
        return file
    }

    private func batchSpec() {
        describe("batches") {
            var store: EventStore!
            beforeEach {
                store = EventStore.temporary()
            }
            afterEach {
                store.deleteEverything()
            }

            it("assembles the events into one request body") {
                _ = store.stage(EventStoreSpec.payload("first"))
                _ = store.stage(EventStoreSpec.payload("second"))

                let batch = store.closeBatch()
                expect(batch?.eventCount) == 2

                let body = try store.body(of: batch!)
                expect(body) == Data("[{\"kind\":\"custom\",\"key\":\"first\"},{\"kind\":\"custom\",\"key\":\"second\"}]".utf8)
            }

            it("assembles one event, and events held in memory, into the same body") {
                _ = store.stage(EventStoreSpec.payload("only"))
                expect(try store.body(of: store.closeBatch()!)) == Data("[{\"kind\":\"custom\",\"key\":\"only\"}]".utf8)

                let inMemory = EventStore.temporary(persistEvents: false)
                defer { inMemory.deleteEverything() }
                _ = inMemory.stage(EventStoreSpec.payload("first"))
                _ = inMemory.stage(EventStoreSpec.payload("second"))
                expect(try inMemory.body(of: inMemory.closeBatch()!))
                    == Data("[{\"kind\":\"custom\",\"key\":\"first\"},{\"kind\":\"custom\",\"key\":\"second\"}]".utf8)
            }

            it("frames an event as the Android SDK does") {
                // The checksum is zlib's CRC-32, so these bytes are what the Android SDK writes for the same event too.
                let event = Data("{\"kind\":\"custom\",\"key\":\"k\"}".utf8)
                let frame = EventLogFormat.frame(for: event)
                expect(frame) == Data([0x00, 0x01, 0x00, 0x00, 0x00, 0x1B]) + event + Data([0xCB, 0x2B, 0x5E, 0x6F])
            }

            it("writes the worked example's log, byte for byte") {
                expect(EventLogFormat.fileHeader) == EventStoreSpec.workedExample.prefix(EventLogFormat.fileHeaderSize)
                for event in EventStoreSpec.workedExampleEvents {
                    _ = store.stage(event)
                }
                store.commit()

                expect(try Data(contentsOf: store.openLogUrl!)) == EventStoreSpec.workedExample
            }

            it("reads the worked example's log") {
                let log = EventStoreSpec.workedExample
                expect(EventLogFormat.eventCount(in: log)) == 2
                expect(EventLogFormat.isDamaged(log)) == false
                expect(EventLogFormat.assembleBody(from: log)) == EventStoreSpec.workedExampleBody
            }

            it("has nothing to close when nothing was recorded") {
                expect(store.closeBatch()).to(beNil())
            }

            it("holds a batch until it is removed, so a failed delivery can be retried") {
                _ = store.stage(EventStoreSpec.payload("retry-me"))
                let batch = store.closeBatch()!

                expect(store.pendingBatches()) == [batch]
                expect(store.pendingEventCount) == 1
                expect(try store.body(of: batch)).toNot(beNil())

                store.remove(batch)

                expect(store.pendingBatches()).to(beEmpty())
                expect(store.pendingEventCount) == 0
            }

            it("counts a closed batch from its name without reading the file back") {
                _ = store.stage(EventStoreSpec.payload("first"))
                _ = store.stage(EventStoreSpec.payload("second"))
                let batch = store.closeBatch()!

                // Nothing appends to a batch once it is closed, so the count its name carries still holds and
                // listing it has no reason to go to the disk. Damaging the file is how the test tells the two apart:
                // a listing that read would refuse this batch.
                let batchUrl = store.directory!.appendingPathComponent("ready-v1-\(batch.payloadId).2")
                try Data("not an event log".utf8).write(to: batchUrl)

                // The store that closed it and one that did not both count it from the name alone.
                expect(store.pendingBatches()) == [batch]
                expect(EventStoreSpec.reader(sharing: store).pendingBatches()) == [batch]

                // The damage is found where the batch is read to be sent, and reads as a loss rather than as a failure
                // to retry, so the delivery removes it instead of trying it forever, and says it lost events.
                expect { try store.body(of: batch) }.to(throwError(errorType: UnreadableBatch.self))
            }

            it("reads a batch named without a count once and then remembers it") {
                _ = store.stage(EventStoreSpec.payload("left-by-a-previous-version"))
                let batch = store.closeBatch()!

                // A name without a count, which is what a recovery that could not read a log leaves behind for a
                // listing to count.
                let counted = store.directory!.appendingPathComponent("ready-v1-\(batch.payloadId).1")
                let uncounted = store.directory!.appendingPathComponent("ready-v1-\(batch.payloadId)")
                try FileManager.default.moveItem(at: counted, to: uncounted)

                let reader = EventStoreSpec.reader(sharing: store)
                expect(reader.pendingBatches()) == [batch]
                // Still deliverable under the name it has, which is not the one its count would give it.
                expect(try reader.body(of: batch)).toNot(beNil())
                reader.remove(batch)
                expect(FileManager.default.fileExists(atPath: uncounted.path)) == false
            }

            it("does not take a payload id ending in zero-led digits for a count") {
                _ = store.stage(EventStoreSpec.payload("left-by-a-previous-version"))
                let batch = store.closeBatch()!

                // Its last group fits an Int32 once the leading zeros are dropped.
                let payloadId = "6F9619FF-8B86-D011-B42D-000012345678"
                let counted = store.directory!.appendingPathComponent("ready-v1-\(batch.payloadId).1")
                let uncounted = store.directory!.appendingPathComponent("ready-v1-\(payloadId)")
                try FileManager.default.moveItem(at: counted, to: uncounted)

                expect(EventStoreSpec.reader(sharing: store).pendingBatches()) == [EventBatch(payloadId: payloadId, eventCount: 1)]
            }

            it("reads a name with a field after the count by position") {
                _ = store.stage(EventStoreSpec.payload("first"))
                _ = store.stage(EventStoreSpec.payload("second"))
                let batch = store.closeBatch()!

                // What a later version might add, which this one has no use for.
                let counted = store.directory!.appendingPathComponent("ready-v1-\(batch.payloadId).2")
                let extended = store.directory!.appendingPathComponent("ready-v1-\(batch.payloadId).2.v2-something")
                try FileManager.default.moveItem(at: counted, to: extended)

                expect(EventStoreSpec.reader(sharing: store).pendingBatches()) == [batch]
            }

            it("counts a batch whose count does not parse by reading it") {
                _ = store.stage(EventStoreSpec.payload("only"))
                let batch = store.closeBatch()!

                let counted = store.directory!.appendingPathComponent("ready-v1-\(batch.payloadId).1")
                let unparseable = store.directory!.appendingPathComponent("ready-v1-\(batch.payloadId).not-a-count")
                try FileManager.default.moveItem(at: counted, to: unparseable)

                expect(EventStoreSpec.reader(sharing: store).pendingBatches()) == [batch]
            }

            it("counts batches whose names claim more than a batch can hold by reading them") {
                // Two such counts would overflow a 32-bit Int added together.
                var batches: [EventBatch] = []
                for key in ["first", "second"] {
                    _ = store.stage(EventStoreSpec.payload(key))
                    let batch = store.closeBatch()!
                    let counted = store.directory!.appendingPathComponent("ready-v1-\(batch.payloadId).1")
                    let claimed = store.directory!.appendingPathComponent("ready-v1-\(batch.payloadId).\(Int32.max)")
                    try FileManager.default.moveItem(at: counted, to: claimed)
                    batches.append(batch)
                }

                let reader = EventStoreSpec.reader(sharing: store)
                let byPayloadId = { (lhs: EventBatch, rhs: EventBatch) in lhs.payloadId < rhs.payloadId }
                expect(reader.pendingBatches().sorted(by: byPayloadId)) == batches.sorted(by: byPayloadId)
                expect(reader.pendingEventCount) == 2
            }

            it("keeps an environment's events in a directory named as it is told, without hashing it again") {
                let url = EventDirectory.defaultUrl(environmentName: "an-environment")
                expect(url.lastPathComponent) == "an-environment"
                expect(url.deletingLastPathComponent().lastPathComponent) == "com.launchdarkly.events"
            }

            it("names a batch with the version of how its name reads") {
                _ = store.stage(EventStoreSpec.payload("only"))
                let batch = store.closeBatch()!

                let named = store.directory!.appendingPathComponent("ready-v1-\(batch.payloadId).1")
                expect(FileManager.default.fileExists(atPath: named.path)) == true
            }

            it("neither counts nor sends a batch another version named") {
                _ = store.stage(EventStoreSpec.payload("first"))
                _ = store.stage(EventStoreSpec.payload("second"))
                _ = store.closeBatch()
                let batch = try EventStoreSpec.asAnotherVersionsBatch(try EventStoreSpec.onlyBatchFile(in: store))

                let reader = EventStoreSpec.reader(sharing: store)
                expect(reader.pendingBatches()).to(beEmpty())
                expect(reader.pendingEventCount) == 0
                expect(reader.pendingEventPayloads()).to(beEmpty())
                expect(FileManager.default.fileExists(atPath: batch.path)) == true
            }

            it("gives a batch its own payload id, so a retry is not read as a new delivery") {
                _ = store.stage(EventStoreSpec.payload("first"))
                let first = store.closeBatch()!
                _ = store.stage(EventStoreSpec.payload("second"))
                let second = store.closeBatch()!

                expect(first.payloadId).toNot(equal(second.payloadId))
            }

            it("keeps recording into a fresh log after one is closed") {
                _ = store.stage(EventStoreSpec.payload("before"))
                _ = store.closeBatch()
                _ = store.stage(EventStoreSpec.payload("after"))
                store.commit()

                expect(EventStoreSpec.keys(of: store)) == ["before", "after"]
                expect(store.pendingEventCount) == 2
            }

            it("treats a batch something else already removed as nothing to send, and removing it again as harmless") {
                _ = store.stage(EventStoreSpec.payload("delivered"))
                let batch = store.closeBatch()!
                _ = store.stage(EventStoreSpec.payload("still-pending"))
                let other = store.closeBatch()!

                // Delivered through a store reading the same directory, as the next run would.
                EventStoreSpec.reader(sharing: store).remove(batch)

                // Nothing, which a delivery takes as already delivered rather than as a failure to retry.
                expect(try store.body(of: batch)).to(beNil())
                store.remove(batch)

                expect(store.pendingBatches()) == [other]
                expect(store.pendingEventCount) == 1
            }

            it("keeps every batch it counted when the directory cannot be listed, and says the listing is incomplete") {
                _ = store.stage(EventStoreSpec.payload("first"))
                let first = store.closeBatch()!
                _ = store.stage(EventStoreSpec.payload("second"))
                let second = store.closeBatch()!
                _ = store.pendingBatches()

                let directory = store.directory!
                // Writable and searchable but not readable: its files can be created, renamed and read by name, and
                // the directory cannot be listed.
                let unlistable: [FileAttributeKey: Any] = [.posixPermissions: 0o300]
                let listable: [FileAttributeKey: Any] = [.posixPermissions: 0o755]
                try FileManager.default.setAttributes(unlistable, ofItemAtPath: directory.path)
                defer { try? FileManager.default.setAttributes(listable, ofItemAtPath: directory.path) }

                _ = store.stage(EventStoreSpec.payload("third"))
                let third = store.closeBatch()!

                // Not empty: the batch just closed is still there to send, and nothing stops counting.
                let listing = store.listPendingBatches()
                expect(listing.isComplete) == false
                expect(listing.batches) == [first, second, third]
                expect(store.pendingEventCount) == 3
                expect(EventStoreSpec.keys(ofBody: try? store.body(of: third))) == ["third"]

                try FileManager.default.setAttributes(listable, ofItemAtPath: directory.path)
                expect(store.listPendingBatches()) == BatchListing(batches: [first, second, third], isComplete: true)
            }

            it("keeps a log it could not close open, and closes all of it the next time") {
                _ = store.stage(EventStoreSpec.payload("first"))
                store.commit()

                let directory = store.directory!
                // A directory with no write permission is one nothing in it can be renamed in.
                let readOnly: [FileAttributeKey: Any] = [.posixPermissions: 0o555]
                let writable: [FileAttributeKey: Any] = [.posixPermissions: 0o755]
                try FileManager.default.setAttributes(readOnly, ofItemAtPath: directory.path)
                defer { try? FileManager.default.setAttributes(writable, ofItemAtPath: directory.path) }

                expect(store.closeBatch()).to(beNil())
                expect(store.holdsUnclosedEvents) == true
                expect(store.pendingEventCount) == 1

                try FileManager.default.setAttributes(writable, ofItemAtPath: directory.path)
                _ = store.stage(EventStoreSpec.payload("second"))
                store.commit()

                // One batch holding both, named for what it holds, and no log left behind for a later launch.
                let batch = store.closeBatch()!
                expect(batch.eventCount) == 2
                expect(EventStoreSpec.keys(ofBody: try? store.body(of: batch))) == ["first", "second"]
                expect(store.holdsUnclosedEvents) == false
                expect(store.pendingBatches()) == [batch]
                let logs = try FileManager.default.contentsOfDirectory(atPath: directory.path)
                    .filter { $0.hasPrefix(EventDirectory.logPrefix) }
                expect(logs).to(beEmpty())
            }

            it("lists what it held while a full log would not close after that log and before the logs after it") {
                let largest = EventLogFormat.maxFrameSize + EventLogFormat.frameOverhead
                _ = store.stage(EventStoreSpec.payload(framedIn: largest, key: "fills-the-log"))
                store.commit()
                let directory = store.directory!
                let readOnly: [FileAttributeKey: Any] = [.posixPermissions: 0o555]
                let writable: [FileAttributeKey: Any] = [.posixPermissions: 0o755]
                try FileManager.default.setAttributes(readOnly, ofItemAtPath: directory.path)
                defer { try? FileManager.default.setAttributes(writable, ofItemAtPath: directory.path) }

                // No room for it in the log, which will not close, so it is held.
                _ = store.stage(EventStoreSpec.payload("held"))
                let held = store.closeBatch()!
                expect(EventStoreSpec.keys(ofBody: try? store.body(of: held))) == ["held"]
                expect(store.isPersisting) == true

                try FileManager.default.setAttributes(writable, ofItemAtPath: directory.path)
                _ = store.stage(EventStoreSpec.payload("after"))
                _ = store.closeBatch()

                let keys = try store.pendingBatches().map { EventStoreSpec.keys(ofBody: try store.body(of: $0)) }
                expect(keys) == [["fills-the-log"], ["held"], ["after"]]
            }

            it("gives up on the disk once the log will not close three times in a row, and delivers what it held from memory") {
                _ = store.stage(EventStoreSpec.payload("first"))
                store.commit()
                let directory = store.directory!
                let log = store.openLogUrl!
                let readOnly: [FileAttributeKey: Any] = [.posixPermissions: 0o555]
                let writable: [FileAttributeKey: Any] = [.posixPermissions: 0o755]
                try FileManager.default.setAttributes(readOnly, ofItemAtPath: directory.path)
                defer { try? FileManager.default.setAttributes(writable, ofItemAtPath: directory.path) }

                for _ in 1..<EventStore.closeFailuresBeforeGivingUp {
                    expect(store.closeBatch()).to(beNil())
                    expect(store.isPersisting) == true
                }
                // Appends still land, as they take no permission on the directory.
                _ = store.stage(EventStoreSpec.payload("second"))

                let batch = store.closeBatch()!
                expect(batch.eventCount) == 2
                expect(EventStoreSpec.keys(ofBody: try? store.body(of: batch))) == ["first", "second"]
                expect(store.isPersisting) == false
                expect(store.holdsUnclosedEvents) == false
                expect(store.pendingEventCount) == 2
                // Cut back to its header, so a later run recovering it finds nothing to send again.
                expect(try Data(contentsOf: log)) == EventLogFormat.fileHeader

                // What comes after is held in memory, behind the log's events.
                _ = store.stage(EventStoreSpec.payload("third"))
                let next = store.closeBatch()!
                expect(EventStoreSpec.keys(ofBody: try? store.body(of: next))) == ["third"]
                expect(store.pendingBatches().map(\.payloadId)) == [batch.payloadId, next.payloadId]
            }

            it("leaves the events of a log it gives up on for the next launch where it cannot read them back") {
                store = EventStore.temporary(readFile: { url in
                    if url.lastPathComponent.hasPrefix(EventDirectory.logPrefix) {
                        throw CocoaError(.fileReadNoPermission)
                    }
                    return try Data(contentsOf: url)
                })
                _ = store.stage(EventStoreSpec.payload("left"))
                store.commit()
                let directory = store.directory!
                let readOnly: [FileAttributeKey: Any] = [.posixPermissions: 0o555]
                let writable: [FileAttributeKey: Any] = [.posixPermissions: 0o755]
                try FileManager.default.setAttributes(readOnly, ofItemAtPath: directory.path)
                defer { try? FileManager.default.setAttributes(writable, ofItemAtPath: directory.path) }

                for _ in 0..<EventStore.closeFailuresBeforeGivingUp {
                    expect(store.closeBatch()).to(beNil())
                }

                // Nothing this run could deliver them, so they no longer count, nor hold up a flush.
                expect(store.isPersisting) == false
                expect(store.holdsUnclosedEvents) == false
                expect(store.pendingEventCount) == 0

                try FileManager.default.setAttributes(writable, ofItemAtPath: directory.path)
                let next = store.nextRun()
                next.preparePayloadsFromInterruptedLogs()
                let recovered = next.pendingBatches()
                expect(recovered.count) == 1
                expect(EventStoreSpec.keys(ofBody: try? next.body(of: recovered[0]))) == ["left"]
            }

            it("leaves a log that will not close for the next launch where the last failure is the store closing") {
                _ = store.stage(EventStoreSpec.payload("first"))
                store.commit()
                let directory = store.directory!
                let log = store.openLogUrl!
                let readOnly: [FileAttributeKey: Any] = [.posixPermissions: 0o555]
                let writable: [FileAttributeKey: Any] = [.posixPermissions: 0o755]
                try FileManager.default.setAttributes(readOnly, ofItemAtPath: directory.path)
                defer { try? FileManager.default.setAttributes(writable, ofItemAtPath: directory.path) }

                for _ in 1..<EventStore.closeFailuresBeforeGivingUp {
                    expect(store.closeBatch()).to(beNil())
                }
                _ = store.stage(EventStoreSpec.payload("second"))
                store.close()

                expect(try Data(contentsOf: log)) != EventLogFormat.fileHeader
                try FileManager.default.setAttributes(writable, ofItemAtPath: directory.path)
                let next = store.nextRun()
                next.preparePayloadsFromInterruptedLogs()
                let recovered = next.pendingBatches()
                expect(recovered.count) == 1
                expect(EventStoreSpec.keys(ofBody: try? next.body(of: recovered[0]))) == ["first", "second"]
            }
        }
    }

    private func withoutPersistenceSpec() {
        describe("finding its directory") {
            for persistEvents in [false, true] {
                it(persistEvents ? "works out where its directory is once, when it first reaches for the disk"
                                 : "never works out where its directory is") {
                    let lock = UnfairLock()
                    var located = 0
                    let directory = FileManager.default.temporaryDirectory
                        .appendingPathComponent("com.launchdarkly.tests.events", isDirectory: true)
                        .appendingPathComponent(UUID().uuidString, isDirectory: true)
                    let store = EventStore(locatingDirectory: { lock.withLock { located += 1 }; return directory },
                                           capacity: 100,
                                           persistEvents: persistEvents,
                                           logger: .disabled)
                    defer { try? FileManager.default.removeItem(at: directory) }
                    expect(lock.withLock { located }) == 0
                    if persistEvents {
                        store.locksOpenLog = false
                    }

                    store.preparePayloadsFromInterruptedLogs()
                    _ = store.stage(EventStoreSpec.payload("first"))
                    store.commit()
                    let batch = store.closeBatch()!
                    _ = store.stage(EventStoreSpec.payload("second"))
                    expect(store.pendingBatches().map(\.payloadId)) == [batch.payloadId]
                    expect(EventStoreSpec.keys(ofBody: try store.body(of: batch))) == ["first"]
                    store.startedSending(batch)
                    store.stoppedSending(batch)
                    store.remove(batch)
                    expect(store.pendingEventPayloads().count) == 1
                    expect(store.pendingEventCount) == 1

                    expect(lock.withLock { located }) == (persistEvents ? 1 : 0)
                }
            }
        }

        describe("the store without persistence") {
            it("lists its batches oldest first, as the store with a disk does") {
                let store = EventStore.temporary(persistEvents: false)
                var closed: [String] = []
                // Enough that hash order coming out right by chance is not a worry.
                for index in 0..<20 {
                    _ = store.stage(EventStoreSpec.payload("event-\(index)"), bypassingCapacity: false)
                    if let batch = store.closeBatch() {
                        closed.append(batch.payloadId)
                    }
                }

                expect(store.pendingBatches().map(\.payloadId)) == closed

                store.remove(EventBatch(payloadId: closed[3], eventCount: 1))
                closed.remove(at: 3)
                expect(store.pendingBatches().map(\.payloadId)) == closed
                expect(EventStoreSpec.keys(ofBody: try store.body(of: EventBatch(payloadId: closed[3], eventCount: 1)))) == ["event-4"]
            }
        }
    }

    private func capacitySpec() {
        describe("capacity") {
            var store: EventStore!
            afterEach {
                store.deleteEverything()
            }

            it("refuses events once it is reached") {
                store = EventStore.temporary(capacity: 2)

                expect(store.stage(EventStoreSpec.payload("first"))) == true
                expect(store.stage(EventStoreSpec.payload("second"))) == true
                expect(store.stage(EventStoreSpec.payload("third"))) == false
                expect(store.pendingEventCount) == 2
            }

            it("counts the events in a batch that has not been delivered yet") {
                store = EventStore.temporary(capacity: 1)

                expect(store.stage(EventStoreSpec.payload("first"))) == true
                _ = store.closeBatch()

                expect(store.stage(EventStoreSpec.payload("second"))) == false
            }

            it("does not count a batch while its request is out, and counts it again if the send is to be retried") {
                store = EventStore.temporary(capacity: 1)
                expect(store.stage(EventStoreSpec.payload("first"))) == true
                let batch = store.closeBatch()!

                store.startedSending(batch)
                expect(store.pendingEventCount) == 0
                expect(store.stage(EventStoreSpec.payload("while-sending"))) == true

                store.stoppedSending(batch)
                expect(store.pendingEventCount) == 2
                expect(store.stage(EventStoreSpec.payload("after-retryable"))) == false
            }

            it("takes a sent batch out of the count only once when it is delivered") {
                store = EventStore.temporary(capacity: 2)
                expect(store.stage(EventStoreSpec.payload("first"))) == true
                let batch = store.closeBatch()!
                expect(store.stage(EventStoreSpec.payload("second"))) == true

                store.startedSending(batch)
                store.remove(batch)
                expect(store.pendingEventCount) == 1
                store.stoppedSending(batch)
                expect(store.pendingEventCount) == 1
                _ = store.pendingBatches()
                expect(store.pendingEventCount) == 1
            }

            it("does the same without persistence") {
                store = EventStore.temporary(capacity: 1, persistEvents: false)
                expect(store.stage(EventStoreSpec.payload("first"))) == true
                let batch = store.closeBatch()!

                store.startedSending(batch)
                expect(store.pendingEventCount) == 0
                expect(store.stage(EventStoreSpec.payload("while-sending"))) == true
                store.stoppedSending(batch)
                expect(store.pendingEventCount) == 2
                expect(store.stage(EventStoreSpec.payload("after-retryable"))) == false
                store.startedSending(batch)
                store.remove(batch)
                expect(store.pendingEventCount) == 1
                store.stoppedSending(batch)
                expect(store.pendingEventCount) == 1
            }

            // As when another process delivered it and a listing dropped it before this one got to it: leaving it out
            // would take its events from the batches still counted, and admit that many more.
            for persistEvents in [true, false] {
                it("does not leave a batch already removed out of the count when its send starts, persisting: \(persistEvents)") {
                    store = EventStore.temporary(capacity: 2, persistEvents: persistEvents)
                    expect(store.stage(EventStoreSpec.payload("first"))) == true
                    let removed = store.closeBatch()!
                    expect(store.stage(EventStoreSpec.payload("second"))) == true
                    _ = store.closeBatch()
                    store.remove(removed)

                    store.startedSending(removed)
                    expect(store.pendingEventCount) == 1
                    expect(store.stage(EventStoreSpec.payload("third"))) == true
                    expect(store.stage(EventStoreSpec.payload("fourth"))) == false

                    store.stoppedSending(removed)
                    expect(store.pendingEventCount) == 2
                }
            }

            it("does not leave a batch another process delivered out of the count when its send starts") {
                store = EventStore.temporary(capacity: 2)
                expect(store.stage(EventStoreSpec.payload("first"))) == true
                let delivered = store.closeBatch()!
                expect(store.stage(EventStoreSpec.payload("second"))) == true
                _ = store.closeBatch()
                let other = EventStore.sharing(store.directory!)
                _ = other.pendingBatches()
                other.remove(delivered)
                _ = store.pendingBatches()

                store.startedSending(delivered)
                expect(store.pendingEventCount) == 1
                expect(store.stage(EventStoreSpec.payload("third"))) == true
                expect(store.stage(EventStoreSpec.payload("fourth"))) == false
            }

            // The bound `LDConfig.eventCapacity` documents: the reporter reads the disk in the background after starting,
            // so what an earlier run left only counts from that listing on.
            it("counts what an earlier run left undelivered from the first listing on") {
                let earlier = EventStore.temporary(capacity: 2)
                defer { earlier.deleteEverything() }
                _ = earlier.stage(EventStoreSpec.payload("earlier-1"))
                _ = earlier.stage(EventStoreSpec.payload("earlier-2"))
                expect(earlier.closeBatch()).toNot(beNil())
                store = EventStore(directory: earlier.directory!, capacity: 2, logger: .disabled)

                expect(store.stage(EventStoreSpec.payload("before-listing"))) == true

                store.preparePayloadsFromInterruptedLogs()
                expect(store.pendingBatches().count) == 1
                expect(store.pendingEventCount) == 3
                expect(store.stage(EventStoreSpec.payload("after-listing"))) == false
            }

            it("counts the events a commit is still writing, so a slow write does not make room") {
                let writing = DispatchSemaphore(value: 0)
                let resume = DispatchSemaphore(value: 0)
                var blocked = false
                store = EventStore.temporary(capacity: 2, writeLog: { file, bytes in
                    if !blocked {
                        blocked = true
                        writing.signal()
                        resume.wait()
                    }
                    return file.writeAll(bytes)
                })
                expect(store.stage(EventStoreSpec.payload("first"))) == true
                expect(store.stage(EventStoreSpec.payload("second"))) == true

                let committed = DispatchSemaphore(value: 0)
                DispatchQueue.global().async {
                    store.commit()
                    committed.signal()
                }
                writing.wait()

                expect(store.pendingEventCount) == 2
                expect(store.stage(EventStoreSpec.payload("third"))) == false

                resume.signal()
                committed.wait()

                expect(store.pendingEventCount) == 2
                expect(store.stage(EventStoreSpec.payload("fourth"))) == false
            }

            it("takes a summary even when it is full, since those evaluations were already counted") {
                store = EventStore.temporary(capacity: 1)

                expect(store.stage(EventStoreSpec.payload("first"))) == true
                expect(store.stage(EventStoreSpec.payload("summary"), bypassingCapacity: true)) == true
                // Kept, but not counted as an event.
                expect(store.pendingEventCount) == 1
            }

            // Written at every commit point, summaries would otherwise fill capacity during an outage, and full events
            // would be refused for the summaries of evaluations already counted.
            for persistEvents in [true, false] {
                it("leaves summaries out of the event count in every state, persisting: \(persistEvents)") {
                    store = EventStore.temporary(capacity: 2, persistEvents: persistEvents)
                    expect(store.stage(EventStoreSpec.payload("summary-1"), bypassingCapacity: true)) == true
                    expect(store.stage(EventStoreSpec.payload("event-1"))) == true
                    expect(store.pendingEventCount).to(equal(1), description: "staged")
                    store.commit()
                    expect(store.pendingEventCount).to(equal(1), description: "committed")

                    let batch = store.closeBatch()!
                    expect(batch.eventCount).to(equal(2), description: "the batch holds both frames")
                    expect(store.pendingEventCount).to(equal(1), description: "closed")
                    expect(store.pendingBatches()) == [batch]
                    expect(store.pendingEventCount).to(equal(1), description: "listed")

                    expect(store.stage(EventStoreSpec.payload("summary-2"), bypassingCapacity: true)) == true
                    expect(store.stage(EventStoreSpec.payload("event-2"))) == true
                    expect(store.stage(EventStoreSpec.payload("event-3"))).to(equal(false), description: "capacity still counts the events")

                    store.startedSending(batch)
                    expect(store.pendingEventCount).to(equal(1), description: "sending")
                    store.stoppedSending(batch)
                    expect(store.pendingEventCount).to(equal(2), description: "sent and failed")
                    store.remove(batch)
                    expect(store.pendingEventCount).to(equal(1), description: "delivered")
                }
            }

            it("does not count as events the summaries a failed write left in memory") {
                let lock = UnfairLock()
                var failing = false
                store = EventStore.temporary(writeLog: { file, bytes in
                    lock.withLock { failing } ? ENOSPC : file.writeAll(bytes)
                })
                _ = store.stage(EventStoreSpec.payload("written"))
                _ = store.stage(EventStoreSpec.payload("summary-written"), bypassingCapacity: true)
                store.commit()
                lock.withLock { failing = true }
                _ = store.stage(EventStoreSpec.payload("put-back"))
                _ = store.stage(EventStoreSpec.payload("summary-put-back"), bypassingCapacity: true)
                store.commit()
                expect(store.isPersisting) == false
                expect(store.pendingEventCount) == 2

                let fromLog = store.closeBatch()!
                let fromMemory = store.pendingBatches().last!
                expect(EventStoreSpec.keys(ofBody: try store.body(of: fromLog))) == ["written", "summary-written"]
                expect(EventStoreSpec.keys(ofBody: try store.body(of: fromMemory))) == ["put-back", "summary-put-back"]
                expect(store.pendingEventCount) == 2
                _ = store.pendingBatches()
                expect(store.pendingEventCount) == 2
            }

            it("commits without waiting on a batch read once it has given up on the disk, as there is nothing to write") {
                let lock = UnfairLock()
                var failing = false
                var holdsReads = false
                let reading = DispatchSemaphore(value: 0)
                let release = DispatchSemaphore(value: 0)
                store = EventStore.temporary(readFile: { url in
                    if lock.withLock({ holdsReads }) {
                        reading.signal()
                        _ = release.wait(timeout: .now() + 5)
                    }
                    return try Data(contentsOf: url)
                }, writeLog: { file, bytes in
                    lock.withLock { failing } ? ENOSPC : file.writeAll(bytes)
                })
                _ = store.stage(EventStoreSpec.payload("on-disk"))
                let onDisk = store.closeBatch()!
                lock.withLock { failing = true }
                _ = store.stage(EventStoreSpec.payload("held"))
                store.commit()
                expect(store.isPersisting) == false

                // A delivery's read, holding the store's I/O lock for as long as the disk takes.
                lock.withLock { holdsReads = true }
                let reader = store!
                DispatchQueue.global().async { _ = try? reader.payload(of: onDisk) }
                expect(reading.wait(timeout: .now() + 5)) == .success

                _ = store.stage(EventStoreSpec.payload("recorded-meanwhile"))
                let started = Date()
                store.commit()
                let took = Date().timeIntervalSince(started)
                release.signal()
                expect(took) < 0.5
            }

            for persistEvents in [true, false] {
                it("stops counting a batch once when two deliveries both remove it (persisting: \(persistEvents))") {
                    store = EventStore.temporary(persistEvents: persistEvents)
                    _ = store.stage(EventStoreSpec.payload("first"))
                    let first = store.closeBatch()!
                    _ = store.stage(EventStoreSpec.payload("second"))
                    _ = store.closeBatch()
                    _ = store.pendingBatches()

                    store.remove(first)
                    store.remove(first)

                    expect(store.pendingEventCount) == 1
                }
            }

            it("does not list a delivered batch again when its file will not delete, and deletes it when it can") {
                store = EventStore.temporary()
                _ = store.stage(EventStoreSpec.payload("first"))
                let first = store.closeBatch()!
                _ = store.stage(EventStoreSpec.payload("second"))
                let second = store.closeBatch()!

                let directory = store.directory!
                // A directory with no write permission is one its entries cannot be unlinked from, which is what the
                // filesystem refusing a delete looks like from here.
                let readOnly: [FileAttributeKey: Any] = [.posixPermissions: 0o555]
                let writable: [FileAttributeKey: Any] = [.posixPermissions: 0o755]
                try? FileManager.default.setAttributes(readOnly, ofItemAtPath: directory.path)
                defer { try? FileManager.default.setAttributes(writable, ofItemAtPath: directory.path) }

                store.remove(first)

                // Delivered, so it neither counts against capacity nor comes back for another delivery, even though
                // its file is still sitting there.
                expect(store.pendingBatches().map(\.payloadId)) == [second.payloadId]
                expect(store.pendingEventCount) == 1

                try? FileManager.default.setAttributes(writable, ofItemAtPath: directory.path)

                // The listing that can delete it does, rather than leaving it for a run that would send it again.
                _ = store.pendingBatches()
                let left = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
                expect(left.filter { $0.lastPathComponent.hasPrefix("ready-v1-\(first.payloadId)") }).to(beEmpty())
            }

            it("stops counting a batch once when another process delivered it and a listing came between") {
                store = EventStore.temporary()
                _ = store.stage(EventStoreSpec.payload("first"))
                let first = store.closeBatch()!
                _ = store.stage(EventStoreSpec.payload("second"))
                _ = store.closeBatch()

                EventStoreSpec.reader(sharing: store).remove(first)
                _ = store.pendingBatches()
                store.remove(first)

                expect(store.pendingEventCount) == 1
            }

            it("finds a batch deleted unsent lost where no other process shares the directory") {
                store = EventStore.temporary()
                store.sharesDirectoryWithOtherProcesses = false
                _ = store.stage(EventStoreSpec.payload("deleted"))
                let batch = store.closeBatch()!

                try FileManager.default.removeItem(at: EventStoreSpec.onlyBatchFile(in: store))

                expect { try store.body(of: batch) }.to(throwError(errorType: VanishedBatch.self))
            }

            it("finds a batch another store in this process removed delivered, where no other process shares the directory") {
                store = EventStore.temporary()
                store.sharesDirectoryWithOtherProcesses = false
                _ = store.stage(EventStoreSpec.payload("delivered"))
                let batch = store.closeBatch()!

                EventStoreSpec.reader(sharing: store).remove(batch)

                expect(try store.body(of: batch)).to(beNil())
            }

            it("lists the events of a batch deleted unsent as vanished, once, where no other process shares the directory") {
                store = EventStore.temporary()
                store.sharesDirectoryWithOtherProcesses = false
                _ = store.stage(EventStoreSpec.payload("deleted"))
                _ = store.stage(EventStoreSpec.payload("with it"))
                let deleted = store.closeBatch()!
                _ = store.stage(EventStoreSpec.payload("delivered"))
                let delivered = store.closeBatch()!

                try FileManager.default.removeItem(
                    at: store.directory!.appendingPathComponent("ready-v1-\(deleted.payloadId).\(deleted.eventCount)"))
                EventStoreSpec.reader(sharing: store).remove(delivered)

                expect(store.listPendingBatches().vanishedEvents) == 2
                expect(store.listPendingBatches().vanishedEvents) == 0
                expect(store.pendingEventCount) == 0
            }

            it("lists the events of a directory deleted whole as vanished, where no other process shares it") {
                store = EventStore.temporary()
                store.sharesDirectoryWithOtherProcesses = false
                _ = store.stage(EventStoreSpec.payload("deleted"))
                _ = store.closeBatch()

                try FileManager.default.removeItem(at: store.directory!)

                expect(store.listPendingBatches().vanishedEvents) == 1
                expect(store.pendingEventCount) == 0
            }

            it("lists nothing as vanished from a directory another process shares") {
                store = EventStore.temporary()
                store.sharesDirectoryWithOtherProcesses = true
                _ = store.stage(EventStoreSpec.payload("delivered"))
                _ = store.closeBatch()

                try FileManager.default.removeItem(at: EventStoreSpec.onlyBatchFile(in: store))

                expect(store.listPendingBatches().vanishedEvents) == 0
                expect(store.pendingEventCount) == 0
            }

            it("finds a batch gone from a directory another process shares delivered") {
                store = EventStore.temporary()
                store.sharesDirectoryWithOtherProcesses = true
                _ = store.stage(EventStoreSpec.payload("delivered"))
                let batch = store.closeBatch()!

                try FileManager.default.removeItem(at: EventStoreSpec.onlyBatchFile(in: store))

                expect(try store.body(of: batch)).to(beNil())
            }

            it("hands over the events of an open log deleted unsent as vanished, once, where no other process shares the directory") {
                store = EventStore.temporary()
                store.sharesDirectoryWithOtherProcesses = false
                _ = store.stage(EventStoreSpec.payload("deleted"))
                _ = store.stage(EventStoreSpec.payload("with it"))
                store.commit()

                try FileManager.default.removeItem(at: store.openLogUrl!)

                expect(store.closeBatch()).to(beNil())
                expect(store.holdsUnclosedEvents) == false
                expect(store.pendingEventCount) == 0
                expect(store.takeVanishedLogEvents()) == 2
                expect(store.takeVanishedLogEvents()) == 0
            }

            it("hands over the events of a locked open log deleted unsent as vanished, though another process shares the directory") {
                store = EventStore.temporary()
                store.sharesDirectoryWithOtherProcesses = true
                store.locksOpenLog = true
                _ = store.stage(EventStoreSpec.payload("deleted"))
                store.commit()

                try FileManager.default.removeItem(at: store.openLogUrl!)

                expect(store.closeBatch()).to(beNil())
                expect(store.takeVanishedLogEvents()) == 1
            }

            it("hands over nothing as vanished from an unlocked open log gone from a directory another process shares") {
                store = EventStore.temporary()
                store.sharesDirectoryWithOtherProcesses = true
                _ = store.stage(EventStoreSpec.payload("recovered elsewhere"))
                store.commit()

                try FileManager.default.removeItem(at: store.openLogUrl!)

                expect(store.closeBatch()).to(beNil())
                expect(store.pendingEventCount) == 0
                expect(store.takeVanishedLogEvents()) == 0
            }

            it("keeps holding a log persistence gave up on after a failed write, so recovery leaves it to the next close") {
                var writes = 0
                store = EventStore.temporary(writeLog: { file, bytes in
                    writes += 1
                    // The file header and the first event land; the device is full from then on.
                    return writes > 2 ? ENOSPC : file.writeAll(bytes)
                })
                store.sharesDirectoryWithOtherProcesses = false
                _ = store.stage(EventStoreSpec.payload("written"))
                store.commit()
                _ = store.stage(EventStoreSpec.payload("held"))
                store.commit()
                expect(store.isPersisting) == false

                let reader = EventStoreSpec.reader(sharing: store)
                reader.preparePayloadsFromInterruptedLogs()
                expect(reader.pendingBatches()).to(beEmpty())

                _ = store.closeBatch()
                expect(store.takeVanishedLogEvents()) == 0
                expect(store.pendingBatches().map { EventStoreSpec.keys(ofBody: try? store.body(of: $0)) }) == [["written"], ["held"]]
            }

            it("hands over the events of a log persistence gave up on after a failed write as vanished where it is gone by the next close") {
                var writes = 0
                store = EventStore.temporary(writeLog: { file, bytes in
                    writes += 1
                    return writes > 2 ? ENOSPC : file.writeAll(bytes)
                })
                store.sharesDirectoryWithOtherProcesses = false
                _ = store.stage(EventStoreSpec.payload("written"))
                store.commit()
                let log = store.openLogUrl!
                _ = store.stage(EventStoreSpec.payload("held"))
                store.commit()
                expect(store.isPersisting) == false

                // Deleted unsent, as tvOS purging the cache would.
                try FileManager.default.removeItem(at: log)
                let batch = store.closeBatch()

                expect(store.takeVanishedLogEvents()) == 1
                expect(EventStoreSpec.keys(ofBody: batch.flatMap { try? store.body(of: $0) })) == ["held"]
                expect(store.pendingEventCount) == 1
            }

            for persistEvents in [true, false] {
                it("neither loses nor doubles a batch closed while a listing runs (persisting: \(persistEvents))") {
                    store = EventStore.temporary(capacity: 100_000, persistEvents: persistEvents)
                    let listing = store!
                    let doneLock = UnfairLock()
                    var done = false
                    let listerFinished = DispatchSemaphore(value: 0)
                    DispatchQueue.global().async {
                        while !doneLock.withLock({ done }) {
                            _ = listing.pendingBatches()
                            // The locks are not fair, and without a pause the listings can hold them so continuously
                            // that the closes starve. A yield is not enough: it returns at once while the closing thread
                            // is blocked on a lock rather than runnable.
                            usleep(200)
                        }
                        listerFinished.signal()
                    }

                    // Checked after every close, because the next listing would correct a miscount before the end of
                    // the loop could see it.
                    var miscounts: [String] = []
                    for closed in 1...150 {
                        _ = store.stage(EventStoreSpec.payload("event-\(closed)"))
                        _ = store.closeBatch()
                        let counted = store.pendingEventCount
                        if counted != closed {
                            miscounts.append("\(counted) after \(closed) closes")
                        }
                    }
                    doneLock.withLock { done = true }
                    listerFinished.wait()

                    expect(miscounts).to(beEmpty())
                }
            }
        }
    }

    /// Events framed in a quarter of a batch each: four of them and the file header are just past the batch size, so
    /// three fit in each batch.
    private func batchSizeSpec() {
        describe("batch size") {
            let quarter = EventLogFormat.maxBatchSize / 4
            var store: EventStore!
            afterEach {
                store.deleteEverything()
            }

            func stage(_ indices: ClosedRange<Int>) {
                for index in indices {
                    expect(store.stage(EventStoreSpec.payload(framedIn: quarter, key: "event-\(index)"))) == true
                }
            }

            func keysByBatch() -> [[String]] {
                store.pendingBatches().map { batch -> [String] in
                    let body = try? store.body(of: batch)
                    expect(body?.count ?? 0) <= EventLogFormat.maxBatchSize
                    let keys = EventStoreSpec.keys(ofBody: body)
                    expect(keys.count) == batch.eventCount
                    return keys
                }
                // Batches closed within the same instant list in either order.
                .sorted { $0.first ?? "" < $1.first ?? "" }
            }

            func batchFileSizes() throws -> [Int] {
                try FileManager.default
                    .contentsOfDirectory(at: store.directory!, includingPropertiesForKeys: [.fileSizeKey])
                    .filter { $0.lastPathComponent.hasPrefix("ready-") }
                    .map { try $0.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0 }
            }

            it("closes a log a commit would take past the batch size, and carries on in a new one") {
                store = EventStore.temporary()
                stage(1...5)
                store.commit()
                _ = store.closeBatch()

                expect(keysByBatch()) == [["event-1", "event-2", "event-3"], ["event-4", "event-5"]]
                expect(try batchFileSizes().allSatisfy { $0 <= EventLogFormat.maxBatchSize }) == true
                expect(store.pendingEventCount) == 5
            }

            it("closes a log a later commit would take past the batch size") {
                store = EventStore.temporary()
                stage(1...2)
                store.commit()
                stage(3...5)
                store.commit()
                _ = store.closeBatch()

                expect(keysByBatch()) == [["event-1", "event-2", "event-3"], ["event-4", "event-5"]]
                expect(try batchFileSizes().allSatisfy { $0 <= EventLogFormat.maxBatchSize }) == true
            }

            it("splits what it holds in memory at the batch size too") {
                store = EventStore.temporary(persistEvents: false)
                stage(1...5)
                _ = store.closeBatch()

                expect(keysByBatch()) == [["event-1", "event-2", "event-3"], ["event-4", "event-5"]]
                expect(store.pendingEventCount) == 5
            }

            it("assembles a stored batch in the bytes it was read into, rather than in a copy") {
                var readInto: UnsafeRawPointer?
                store = EventStore.temporary(readFile: { url in
                    let file = try Data(contentsOf: url)
                    readInto = file.withUnsafeBytes { $0.baseAddress }
                    return file
                })
                stage(1...3)
                let batch = store.closeBatch()!

                let body = try? store.body(of: batch)
                expect(body?.withUnsafeBytes { $0.baseAddress }) == readInto
                expect(EventStoreSpec.keys(ofBody: body)) == ["event-1", "event-2", "event-3"]
            }

            it("takes an event that fills a batch on its own, and refuses any larger") {
                store = EventStore.temporary()
                let largest = EventLogFormat.maxFrameSize + EventLogFormat.frameOverhead
                expect(store.stage(EventStoreSpec.payload(framedIn: largest + 1, key: "too-large"))) == false
                expect(store.stage(EventStoreSpec.payload(framedIn: 100, key: "event-1"))) == true
                expect(store.stage(EventStoreSpec.payload(framedIn: largest, key: "largest"))) == true
                _ = store.closeBatch()

                expect(keysByBatch()) == [["event-1"], ["largest"]]
                expect(try batchFileSizes().allSatisfy { $0 <= EventLogFormat.maxBatchSize }) == true
            }

            it("refuses an empty event, which its reader would stop at, and keeps the events on either side of it") {
                for persistEvents in [true, false] {
                    store?.deleteEverything()
                    store = EventStore.temporary(persistEvents: persistEvents)
                    expect(store.stage(EventStoreSpec.payload("event-1"))) == true
                    expect(store.stage(Data())) == false
                    store.reserve(1)
                    expect(store.stageReserved(Data())) == false
                    store.releaseReservations()
                    expect(store.stage(EventStoreSpec.payload("event-2"))) == true
                    store.commit()
                    let batch = store.closeBatch()

                    expect(batch?.eventCount) == 2
                    expect(keysByBatch()) == [["event-1", "event-2"]]
                    expect(store.pendingEventCount) == 2
                }
            }
        }
    }

    /// A byte capacity of 1000 lets full events take the store to 800 bytes and summaries to 1000. Every event here is
    /// framed in exactly 100 bytes, so eight full events fill it and two summaries fill the rest.
    private func byteCapacitySpec() {
        describe("byte capacity") {
            var store: EventStore!
            afterEach {
                store.deleteEverything()
            }

            it("refuses full events past what it holds back for summaries") {
                store = EventStore.temporary(capacity: 100, byteCapacity: 1000)

                for index in 1...8 {
                    expect(store.stage(EventStoreSpec.payload(framedIn: 100, key: "event-\(index)"))) == true
                }
                expect(store.hasRoomForEventBytes) == false
                expect(store.stage(EventStoreSpec.payload(framedIn: 100, key: "event-9"))) == false
                expect(store.pendingEventCount) == 8
            }

            it("takes summaries into what it holds back, and refuses them past the byte capacity") {
                store = EventStore.temporary(capacity: 100, byteCapacity: 1000)
                for index in 1...8 {
                    _ = store.stage(EventStoreSpec.payload(framedIn: 100, key: "event-\(index)"))
                }

                expect(store.stage(EventStoreSpec.payload(framedIn: 100, key: "summary-1"), bypassingCapacity: true)) == true
                expect(store.stage(EventStoreSpec.payload(framedIn: 100, key: "summary-2"), bypassingCapacity: true)) == true
                expect(store.stage(EventStoreSpec.payload(framedIn: 100, key: "summary-3"), bypassingCapacity: true)) == false
                // Their bytes count, but they are not events.
                expect(store.pendingEventCount) == 8
            }

            it("refuses a reserved event that turns out not to fit, and gives up its reservation") {
                store = EventStore.temporary(capacity: 100, byteCapacity: 1000)
                for index in 1...7 {
                    _ = store.stage(EventStoreSpec.payload(framedIn: 100, key: "event-\(index)"))
                }
                store.reserve(1)

                expect(store.stageReserved(EventStoreSpec.payload(framedIn: 200, key: "too-big"))) == false
                expect(store.pendingEventCount) == 7
                expect(store.stage(EventStoreSpec.payload(framedIn: 100, key: "fits"))) == true
            }

            it("makes room again once a batch is delivered") {
                store = EventStore.temporary(capacity: 100, byteCapacity: 1000)
                for index in 1...8 {
                    _ = store.stage(EventStoreSpec.payload(framedIn: 100, key: "event-\(index)"))
                }
                let batch = store.closeBatch()!
                expect(store.stage(EventStoreSpec.payload(framedIn: 100, key: "while-held"))) == false

                store.startedSending(batch)
                expect(store.stage(EventStoreSpec.payload(framedIn: 100, key: "while-sending"))) == true
                store.remove(batch)
                expect(store.hasRoomForEventBytes) == true
            }

            it("counts the bytes of a batch it read to count from what it read") {
                store = EventStore.temporary(capacity: 100, byteCapacity: 1000)
                for index in 1...8 {
                    _ = store.stage(EventStoreSpec.payload(framedIn: 100, key: "event-\(index)"))
                }
                _ = store.closeBatch()
                try EventStoreSpec.asUncountedName(EventStoreSpec.onlyBatchFile(in: store))

                // Gone once it has been read, so that only what was read, or what the listing saw, can size it.
                let reader = EventStore.sharing(store.directory!, byteCapacity: 1000, readFile: { url in
                    let read = try Data(contentsOf: url)
                    try? FileManager.default.removeItem(at: url)
                    return read
                })
                expect(reader.pendingBatches().map { $0.eventCount }) == [8]
                expect(reader.hasRoomForEventBytes) == false
            }

            it("bounds the batches it holds in memory once it has given up on the disk") {
                store = EventStore.temporary(capacity: 100, byteCapacity: 1000, writeLog: { _, _ in ENOSPC })
                for index in 1...8 {
                    _ = store.stage(EventStoreSpec.payload(framedIn: 100, key: "event-\(index)"))
                }
                store.commit()
                expect(store.isPersisting) == false
                expect(store.closeBatch()).toNot(beNil())

                expect(store.stage(EventStoreSpec.payload(framedIn: 100, key: "past-capacity"))) == false
            }

            it("discards a batch it holds in memory once it has given up on the disk and the batch is past the maximum age, unless it is being sent") {
                store = EventStore.temporary(maxAge: 0.5, writeLog: { _, _ in ENOSPC })
                // Where no other process could have delivered a missing batch, so one not known to be removed vanished.
                store.sharesDirectoryWithOtherProcesses = false
                _ = store.stage(EventStoreSpec.payload("held"))
                store.commit()
                expect(store.isPersisting) == false
                let batch = store.closeBatch()!
                expect(store.discardExpired()) == 0
                expect(store.pendingEventCount) == 1

                Thread.sleep(forTimeInterval: 0.6)
                store.startedSending(batch)
                expect(store.discardExpired()) == 0
                store.stoppedSending(batch)
                expect(store.discardExpired()) == 1

                expect(store.pendingEventCount) == 0
                expect(store.pendingBatches()).to(beEmpty())
                expect(try store.payload(of: batch)).to(beNil())
            }

            it("keeps what it holds in memory however old where it keeps events off the disk, as the SDK always did") {
                store = EventStore.temporary(maxAge: 0.5, persistEvents: false)
                _ = store.stage(EventStoreSpec.payload("held"))
                expect(store.closeBatch()).toNot(beNil())

                Thread.sleep(forTimeInterval: 0.6)
                expect(store.discardExpired()) == 0
                expect(store.pendingEventCount) == 1
            }

            it("bounds summaries by bytes even where it keeps events off the disk") {
                // Nothing else bounds them: capacity never refuses a summary, and a delivery that keeps failing keeps
                // every one it was given.
                store = EventStore.temporary(capacity: 100, byteCapacity: 1000, persistEvents: false)
                for index in 1...8 {
                    _ = store.stage(EventStoreSpec.payload(framedIn: 100, key: "event-\(index)"))
                }
                expect(store.stage(EventStoreSpec.payload(framedIn: 100, key: "summary-1"), bypassingCapacity: true)) == true
                expect(store.closeBatch()?.eventCount) == 9
                expect(store.stage(EventStoreSpec.payload(framedIn: 100, key: "summary-2"), bypassingCapacity: true)) == true

                expect(store.stage(EventStoreSpec.payload(framedIn: 100, key: "summary-3"), bypassingCapacity: true)) == false
                expect(store.stage(EventStoreSpec.payload(framedIn: 100, key: "event-9"))) == false
            }

            it("bounds full events by bytes where it keeps events off the disk, leaving the summaries' fifth") {
                // Capacity counts events, so in memory through an outage it would otherwise hold that many of any size.
                store = EventStore.temporary(capacity: 100, byteCapacity: 1000, persistEvents: false)
                for index in 1...8 {
                    expect(store.stage(EventStoreSpec.payload(framedIn: 100, key: "event-\(index)"))) == true
                }
                expect(store.hasRoomForEventBytes) == false
                expect(store.admitsEvent(heldElsewhere: 0, capacity: 100)) == false
                expect(store.stage(EventStoreSpec.payload(framedIn: 100, key: "event-9"))) == false
                expect(store.pendingEventCount) == 8
                expect(store.stage(EventStoreSpec.payload(framedIn: 100, key: "summary"), bypassingCapacity: true)) == true
            }

            it("admits an event by count and by bytes in one check") {
                store = EventStore.temporary(capacity: 100, byteCapacity: 1000, persistEvents: false)
                _ = store.stage(EventStoreSpec.payload(framedIn: 100, key: "event"))
                expect(store.admitsEvent(heldElsewhere: 98, capacity: 100)) == true
                expect(store.admitsEvent(heldElsewhere: 99, capacity: 100)) == false
            }

            it("counts committed bytes as well as staged ones") {
                store = EventStore.temporary(capacity: 100, byteCapacity: 1000)
                for index in 1...8 {
                    _ = store.stage(EventStoreSpec.payload(framedIn: 100, key: "event-\(index)"))
                }
                store.commit()

                expect(store.stage(EventStoreSpec.payload(framedIn: 100, key: "after-commit"))) == false
            }

            it("counts the bytes of a batch another process closed from the listing, without reading it") {
                store = EventStore.temporary()
                for index in 1...8 {
                    _ = store.stage(EventStoreSpec.payload(framedIn: 100, key: "event-\(index)"))
                }
                expect(store.closeBatch()).toNot(beNil())

                var reads = 0
                let other = EventStore.sharing(store.directory!, byteCapacity: 1000) { url in
                    reads += 1
                    return try Data(contentsOf: url)
                }
                expect(other.pendingBatches().count) == 1

                expect(reads) == 0
                expect(other.hasRoomForEventBytes) == false
                expect(other.stage(EventStoreSpec.payload(framedIn: 100, key: "other"))) == false
            }
        }
    }

    /// Each store here is the current environment of an application `app` under a root of the test's own, since the
    /// first expiry also looks at every other environment beside it.
    private func expirySpec() {
        describe("expiry") {
            var root: URL!
            var store: EventStore!
            beforeEach {
                root = EventStore.temporaryDirectory()
                store = EventStore.sharing(root.appendingPathComponent("app.current", isDirectory: true))
            }
            afterEach {
                try? FileManager.default.removeItem(at: root)
            }

            it("discards a batch last written longer ago than the maximum age, and stops counting it") {
                _ = store.stage(EventStoreSpec.payload("old-1"))
                _ = store.stage(EventStoreSpec.payload("old-2"))
                _ = store.closeBatch()
                try EventStoreSpec.age(try EventStoreSpec.onlyBatchFile(in: store), byDays: 8)

                expect(store.discardExpired()) == 2

                expect(store.pendingBatches()).to(beEmpty())
                expect(store.pendingEventCount) == 0
                expect(store.stage(EventStoreSpec.payload("new"))) == true
            }

            it("stops counting at its own expiry an expired batch another store here discarded after it was counted") {
                _ = store.stage(EventStoreSpec.payload("old-1"))
                _ = store.stage(EventStoreSpec.payload("old-2"))
                _ = store.closeBatch()
                try EventStoreSpec.age(try EventStoreSpec.onlyBatchFile(in: store), byDays: 8)
                let reader = EventStoreSpec.reader(sharing: store)
                reader.sharesDirectoryWithOtherProcesses = false
                _ = reader.listPendingBatches()
                expect(reader.pendingEventCount) == 2

                expect(store.discardExpired()) == 2

                expect(reader.discardExpired()) == 0
                expect(reader.pendingEventCount) == 0
            }

            it("discards an expired batch another version named without counting it") {
                _ = store.stage(EventStoreSpec.payload("first"))
                _ = store.stage(EventStoreSpec.payload("second"))
                _ = store.closeBatch()
                let batch = try EventStoreSpec.asAnotherVersionsBatch(try EventStoreSpec.onlyBatchFile(in: store))
                let reader = EventStoreSpec.reader(sharing: store)

                expect(reader.discardExpired()) == 0
                expect(FileManager.default.fileExists(atPath: batch.path)) == true

                try EventStoreSpec.age(batch, byDays: 8)
                expect(reader.discardExpired()) == 0
                expect(FileManager.default.fileExists(atPath: batch.path)) == false
            }

            it("keeps a batch younger than the maximum age") {
                _ = store.stage(EventStoreSpec.payload("recent"))
                _ = store.closeBatch()
                try EventStoreSpec.age(try EventStoreSpec.onlyBatchFile(in: store), byDays: 0.5)

                expect(store.discardExpired()) == 0
                expect(store.pendingBatches().count) == 1
            }

            it("keeps a batch whose request is out, however old") {
                _ = store.stage(EventStoreSpec.payload("sending"))
                let batch = store.closeBatch()!
                try EventStoreSpec.age(try EventStoreSpec.onlyBatchFile(in: store), byDays: 30)
                store.startedSending(batch)

                expect(store.discardExpired()) == 0
                expect(try store.body(of: batch)).toNot(beNil())
            }

            it("leaves a batch another store in this process is sending until it stops") {
                let sender = EventStore.sharing(store.directory!)
                _ = sender.stage(EventStoreSpec.payload("sending"))
                let batch = sender.closeBatch()!
                let file = try EventStoreSpec.onlyBatchFile(in: sender)
                try EventStoreSpec.age(file, byDays: 30)
                sender.startedSending(batch)

                expect(store.discardExpired()) == 0
                expect(FileManager.default.fileExists(atPath: file.path)) == true

                sender.stoppedSending(batch)
                expect(store.discardExpired()) == 1
                expect(FileManager.default.fileExists(atPath: file.path)) == false
            }

            it("takes a batch another store in this process was sending once that store has gone") {
                var sender: EventStore? = EventStore.sharing(store.directory!)
                _ = sender?.stage(EventStoreSpec.payload("sending"))
                let batch = sender!.closeBatch()!
                let file = try EventStoreSpec.onlyBatchFile(in: sender!)
                try EventStoreSpec.age(file, byDays: 30)
                sender?.startedSending(batch)
                sender = nil

                expect(store.discardExpired()) == 1
                expect(FileManager.default.fileExists(atPath: file.path)) == false
            }

            if SystemCapabilities.sharesContainerWithOtherInstances {
                it("leaves a batch another process is sending until it stops") {
                    _ = store.stage(EventStoreSpec.payload("sending"))
                    _ = store.closeBatch()
                    let file = try EventStoreSpec.onlyBatchFile(in: store)
                    try EventStoreSpec.age(file, byDays: 30)
                    // A lock taken through a descriptor of its own contends as another process's would.
                    let otherProcess = EventLogFile.open(at: file, flags: O_RDONLY)!
                    expect(otherProcess.tryLock(shared: true)) == true

                    expect(store.discardExpired()) == 0
                    expect(FileManager.default.fileExists(atPath: file.path)) == true

                    otherProcess.close()
                    expect(store.discardExpired()) == 1
                    expect(FileManager.default.fileExists(atPath: file.path)) == false
                }
            }

            it("leaves the directory of another environment open in this process") {
                let open = EventStore.sharing(root.appendingPathComponent("app.open", isDirectory: true))
                _ = open.stage(EventStoreSpec.payload("open"))
                _ = open.closeBatch()
                try EventStoreSpec.age(contentsOf: open.directory!, byDays: 30)

                expect(store.discardExpired()) == 0
                expect(open.pendingBatches().count) == 1
            }

            it("discards a log nobody holds once nothing has written to it for the maximum age, and leaves a younger one") {
                func logLeftBy(_ key: String) -> URL {
                    // Going away closes its log, as its process ending would.
                    let ended = EventStore.sharing(store.directory!)
                    _ = ended.stage(EventStoreSpec.payload(key))
                    ended.commit()
                    return ended.openLogUrl!
                }
                let old = logLeftBy("gone")
                let young = logLeftBy("recent")
                try EventStoreSpec.age(old, byDays: 8)
                try EventStoreSpec.age(young, byDays: 0.5)

                expect(store.discardExpired()) == 1

                expect(FileManager.default.fileExists(atPath: old.path)) == false
                expect(FileManager.default.fileExists(atPath: young.path)) == true
            }

            it("leaves the log of another live store alone, however long since it was written") {
                // A live process may go longer than the maximum age without an event.
                let alive = EventStore.sharing(store.directory!)
                _ = alive.stage(EventStoreSpec.payload("alive"))
                alive.commit()
                try EventStoreSpec.age(alive.openLogUrl!, byDays: 8)

                expect(store.discardExpired()) == 0
                expect(FileManager.default.fileExists(atPath: alive.openLogUrl!.path)) == true
            }

            it("discards a log a process died while opening, which holds no events") {
                try FileManager.default.createDirectory(at: store.directory!, withIntermediateDirectories: true)
                let opening = store.directory!.appendingPathComponent(EventDirectory.openingLogPrefix + UUID().uuidString)
                try EventLogFormat.fileHeader.write(to: opening)
                try EventStoreSpec.age(opening, byDays: 8)

                expect(store.discardExpired()) == 0
                expect(FileManager.default.fileExists(atPath: opening.path)) == false
            }

            it("leaves its own open log alone, however long since it was written") {
                _ = store.stage(EventStoreSpec.payload("own"))
                store.commit()
                try EventStoreSpec.age(store.openLogUrl!, byDays: 8)

                expect(store.discardExpired()) == 0
                expect(EventStoreSpec.keys(of: store)) == ["own"]
            }

            it("removes the directories of this application's other environments once nothing has written to them for the maximum age") {
                let abandoned = try EventStoreSpec.environment("app.abandoned", in: root, events: 2)
                let inUse = try EventStoreSpec.environment("app.in-use", in: root, events: 1)
                let otherApplication = try EventStoreSpec.environment("other.abandoned", in: root, events: 1)
                try EventStoreSpec.age(contentsOf: abandoned, byDays: 8)
                try EventStoreSpec.age(contentsOf: inUse, byDays: 0.5)
                try EventStoreSpec.age(contentsOf: otherApplication, byDays: 30)

                expect(store.discardExpired()) == 2
                // Once per process: the next call has nothing else to look at.
                expect(store.discardExpired()) == 0

                expect(FileManager.default.fileExists(atPath: abandoned.path)) == false
                expect(try FileManager.default.contentsOfDirectory(atPath: inUse.path)).toNot(beEmpty())
                expect(try FileManager.default.contentsOfDirectory(atPath: otherApplication.path)).toNot(beEmpty())
            }

            it("empties an abandoned environment of batches another version named, without counting them") {
                let abandoned = try EventStoreSpec.environment("app.abandoned", in: root, events: 2)
                let batch = try FileManager.default.contentsOfDirectory(at: abandoned, includingPropertiesForKeys: nil)
                    .first { $0.lastPathComponent.hasPrefix("ready-") }!
                try EventStoreSpec.asAnotherVersionsBatch(batch)
                try EventStoreSpec.age(contentsOf: abandoned, byDays: 8)

                expect(store.discardExpired()) == 0
                expect(FileManager.default.fileExists(atPath: abandoned.path)) == false
            }

            it("does nothing where the application did not ask for persistence") {
                let abandoned = try EventStoreSpec.environment("app.abandoned", in: root, events: 1)
                try EventStoreSpec.age(contentsOf: abandoned, byDays: 8)
                store = EventStore.sharing(root.appendingPathComponent("app.current", isDirectory: true), persistEvents: false)

                expect(store.discardExpired()) == 0
                expect(try FileManager.default.contentsOfDirectory(atPath: abandoned.path)).toNot(beEmpty())
            }
        }
    }

    /// An environment directory under `root` holding one closed batch of `events` events.
    private static func environment(_ name: String, in root: URL, events: Int) throws -> URL {
        let directory = root.appendingPathComponent(name, isDirectory: true)
        let writer = EventStore.sharing(directory)
        for index in 0..<events {
            _ = writer.stage(payload("\(name)-\(index)"))
        }
        expect(writer.closeBatch()).toNot(beNil())
        return directory
    }

    private static func age(_ file: URL, byDays days: Double) throws {
        let modified = Date().addingTimeInterval(-days * 24 * 60 * 60)
        try FileManager.default.setAttributes([.modificationDate: modified], ofItemAtPath: file.path)
    }

    private static func age(contentsOf directory: URL, byDays days: Double) throws {
        for file in try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) {
            try age(file, byDays: days)
        }
    }

    /// Losing the disk should cost durability and nothing else. These are the events an application would otherwise
    /// have reported before any of this existed, so the store keeps delivering them from memory.
    private func fallbackSpec() {
        describe("batch locks") {
            var root: URL!
            beforeEach {
                root = EventStore.temporaryDirectory()
            }
            afterEach {
                try? FileManager.default.removeItem(at: root)
            }
            func batch(in directory: String, named name: String) throws -> URL {
                let directory = root.appendingPathComponent(directory, isDirectory: true)
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                let batch = directory.appendingPathComponent(name)
                try Data([1, 2, 3]).write(to: batch)
                return batch
            }

            it("gives the batches of one directory one lock, however their URLs were come by, and another directory its own") {
                let first = try batch(in: "one", named: "ready-a-1")
                let second = URL(fileURLWithPath: first.deletingLastPathComponent().path + "/ready-b-1")
                let elsewhere = try batch(in: "other", named: "ready-a-1")

                expect(BatchLocks.lockForTesting(first) === BatchLocks.lockForTesting(second)) == true
                expect(BatchLocks.lockForTesting(first) === BatchLocks.lockForTesting(elsewhere)) == false
            }

            it("expires in one directory while another directory's lock is held, and waits on its own") {
                let held = try batch(in: "held", named: "ready-held-1")
                let besideIt = try batch(in: "held", named: "ready-beside-1")
                let elsewhere = try batch(in: "elsewhere", named: "ready-elsewhere-1")
                let elsewhereDone = DispatchSemaphore(value: 0)
                let besideItDone = DispatchSemaphore(value: 0)

                let lock = BatchLocks.lockForTesting(held)
                lock.lock()
                DispatchQueue.global().async {
                    _ = BatchLocks.deleteUnlessBeingSent(elsewhere)
                    elsewhereDone.signal()
                }
                let elsewhereWaited = elsewhereDone.wait(timeout: .now() + 5) == .timedOut
                DispatchQueue.global().async {
                    _ = BatchLocks.deleteUnlessBeingSent(besideIt)
                    besideItDone.signal()
                }
                let besideItWaited = besideItDone.wait(timeout: .now() + 0.2) == .timedOut
                lock.unlock()

                expect(elsewhereWaited) == false
                expect(besideItWaited) == true
                expect(besideItDone.wait(timeout: .now() + 5)) == .success
                expect(FileManager.default.fileExists(atPath: elsewhere.path)) == false
                expect(FileManager.default.fileExists(atPath: besideIt.path)) == false
            }

            it("leaves a batch of the same name in another directory to expiry while one is sent") {
                let sent = try batch(in: "sending", named: "ready-same-1")
                let namesake = try batch(in: "expiring", named: "ready-same-1")

                BatchLocks.startedSending(sent)
                expect(BatchLocks.isSentInThisProcess(sent)) == true
                expect(BatchLocks.isSentInThisProcess(namesake)) == false
                expect(BatchLocks.deleteUnlessBeingSent(sent)) == false
                expect(BatchLocks.deleteUnlessBeingSent(namesake)) == true
                BatchLocks.stoppedSending(sent)

                expect(BatchLocks.isSentInThisProcess(sent)) == false
                expect(BatchLocks.deleteUnlessBeingSent(sent)) == true
            }
        }

        describe("a store the filesystem will not take") {
            var store: EventStore!
            beforeEach {
                store = EventStoreSpec.unwritableStore()
            }
            afterEach {
                // The blocking file, which is the parent of the directory the store never got to create.
                try? FileManager.default.removeItem(at: store.directory!.deletingLastPathComponent())
            }

            it("delivers the events from memory rather than dropping them") {
                _ = store.stage(EventStoreSpec.payload("first"))
                _ = store.stage(EventStoreSpec.payload("second"))
                store.commit()

                // The commit had nowhere to go, so the events are still the store's to deliver.
                expect(store.pendingEventCount) == 2

                let batch = store.closeBatch()
                expect(batch?.eventCount) == 2
                expect(try store.body(of: batch!))
                    == Data("[{\"kind\":\"custom\",\"key\":\"first\"},{\"kind\":\"custom\",\"key\":\"second\"}]".utf8)
            }

            it("produces the same body a batch on disk would have") {
                let written = EventStore.temporary()
                defer { written.deleteEverything() }
                _ = written.stage(EventStoreSpec.payload("same"))
                let onDisk = written.closeBatch()!

                _ = store.stage(EventStoreSpec.payload("same"))
                let held = store.closeBatch()!

                expect(try store.body(of: held)) == (try written.body(of: onDisk))
            }

            it("keeps accepting events after persistence has been given up on") {
                _ = store.stage(EventStoreSpec.payload("before"))
                store.commit()

                expect(store.stage(EventStoreSpec.payload("after"))) == true
            }

            it("keeps the events in the order they were recorded across a failed commit") {
                _ = store.stage(EventStoreSpec.payload("first"))
                store.commit()
                _ = store.stage(EventStoreSpec.payload("second"))

                let batch = store.closeBatch()!
                expect(try store.body(of: batch))
                    == Data("[{\"kind\":\"custom\",\"key\":\"first\"},{\"kind\":\"custom\",\"key\":\"second\"}]".utf8)
            }

            it("delivers what memory was left holding beside what the disk already took") {
                var writes = 0
                let interrupted = EventStore.temporary(writeLog: { file, bytes in
                    writes += 1
                    // The file header and the first event land; the device is full from then on.
                    return writes > 2 ? ENOSPC : file.writeAll(bytes)
                })
                defer { interrupted.deleteEverything() }

                _ = interrupted.stage(EventStoreSpec.payload("written"))
                interrupted.commit()
                _ = interrupted.stage(EventStoreSpec.payload("held"))
                interrupted.commit()
                expect(interrupted.isPersisting) == false

                _ = interrupted.closeBatch()

                // A failed write leaves events on both sides, and closing only the log would leave the rest to a
                // delivery that reported success without them.
                let bodies = interrupted.pendingBatches().map { EventStoreSpec.keys(ofBody: try? interrupted.body(of: $0)) }
                expect(bodies) == [["written"], ["held"]]
                expect(interrupted.pendingEventCount) == 2
            }

            it("sends the frames a write landed before it failed once, not from the log and memory both") {
                var writes = 0
                let interrupted = EventStore.temporary(writeLog: { file, bytes in
                    writes += 1
                    // The file header and the first event land. The next write gets a whole frame and part of another
                    // onto the disk before the device is full.
                    guard writes > 2
                    else { return file.writeAll(bytes) }
                    _ = file.writeAll(bytes.dropLast(3))
                    return ENOSPC
                })
                defer { interrupted.deleteEverything() }

                _ = interrupted.stage(EventStoreSpec.payload("written"))
                interrupted.commit()
                _ = interrupted.stage(EventStoreSpec.payload("landed"))
                _ = interrupted.stage(EventStoreSpec.payload("torn"))
                interrupted.commit()
                expect(interrupted.isPersisting) == false

                _ = interrupted.closeBatch()

                let bodies = interrupted.pendingBatches().map { EventStoreSpec.keys(ofBody: try? interrupted.body(of: $0)) }
                expect(bodies) == [["written"], ["landed", "torn"]]
                expect(interrupted.pendingEventCount) == 3
            }

            it("leaves the next run nothing to recover from a first write that failed partway") {
                var writes = 0
                let interrupted = EventStore.temporary(writeLog: { file, bytes in
                    writes += 1
                    // The file header lands, and then a whole frame and part of another before the device is full.
                    guard writes > 1
                    else { return file.writeAll(bytes) }
                    _ = file.writeAll(bytes.dropLast(3))
                    return ENOSPC
                })
                defer { interrupted.deleteEverything() }

                _ = interrupted.stage(EventStoreSpec.payload("landed"))
                _ = interrupted.stage(EventStoreSpec.payload("torn"))
                interrupted.commit()
                let fromMemory = interrupted.closeBatch()
                expect(EventStoreSpec.keys(ofBody: fromMemory.flatMap { try? interrupted.body(of: $0) })) == ["landed", "torn"]

                // Delivered from memory this run, so the next must not find any of it again in the log.
                let next = interrupted.nextRun()
                next.preparePayloadsFromInterruptedLogs()
                expect(next.pendingBatches()).to(beEmpty())
            }

            it("leaves the next run nothing to recover from a first write that failed partway and could not be cut back") {
                var writes = 0
                let interrupted = EventStore.temporary(writeLog: { file, bytes in
                    writes += 1
                    guard writes > 1
                    else { return file.writeAll(bytes) }
                    _ = file.writeAll(bytes.dropLast(3))
                    EventStoreSpec.refuseTruncating(file)
                    return ENOSPC
                })
                defer { interrupted.deleteEverything() }

                _ = interrupted.stage(EventStoreSpec.payload("landed"))
                _ = interrupted.stage(EventStoreSpec.payload("torn"))
                interrupted.commit()
                let fromMemory = interrupted.closeBatch()
                expect(EventStoreSpec.keys(ofBody: fromMemory.flatMap { try? interrupted.body(of: $0) })) == ["landed", "torn"]

                // The whole frame that landed is in the log as well as in memory, under no count that would leave it
                // out, so a later run recovering the log would send it a second time under another payload ID.
                let next = interrupted.nextRun()
                next.preparePayloadsFromInterruptedLogs()
                expect(next.pendingBatches()).to(beEmpty())
            }

            it("holds a batch until it is removed, so a failed delivery can be retried") {
                _ = store.stage(EventStoreSpec.payload("retry-me"))
                let batch = store.closeBatch()!

                expect(store.pendingBatches()) == [batch]
                expect(store.pendingEventCount) == 1

                store.remove(batch)

                expect(store.pendingBatches()).to(beEmpty())
                expect(store.pendingEventCount) == 0
            }

            it("still refuses events once capacity is reached, so memory stays bounded") {
                let bounded = EventStoreSpec.unwritableStore(capacity: 2)
                defer { try? FileManager.default.removeItem(at: bounded.directory!.deletingLastPathComponent()) }

                expect(bounded.stage(EventStoreSpec.payload("first"))) == true
                bounded.commit()
                expect(bounded.stage(EventStoreSpec.payload("second"))) == true
                expect(bounded.stage(EventStoreSpec.payload("third"))) == false
                expect(bounded.pendingEventCount) == 2
            }

            it("has nothing to close when nothing was recorded") {
                expect(store.closeBatch()).to(beNil())
            }
        }
    }
}
