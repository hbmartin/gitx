import Darwin
import XCTest

final class PBTaskLifecycleTests: XCTestCase {
    func testConcurrentCommandsKeepEveryOutputAndDeliverEachCompletionOnce() {
        let completed = expectation(description: "All 400 command outputs")
        completed.expectedFulfillmentCount = 400
        completed.assertForOverFulfill = true
        let queue = DispatchQueue(label: "org.gitx.tests.concurrent-command-results")
        let tasks = (0 ..< 400).map { index in
            let text = "command-\(index)"
            let task = PBTask(launchPath: "/usr/bin/printf", arguments: [text], inDirectory: nil)
            task.perform(on: queue) { data, error in
                XCTAssertNil(error)
                XCTAssertEqual(data, Data(text.utf8))
                completed.fulfill()
            }
            return task
        }
        wait(for: [completed], timeout: 60)
        withExtendedLifetime(tasks) {}
    }

    func testOrdinaryDeadlineDrainPreservesBufferedBytesBeforeTheFirstReaderCallback() throws {
        let task = PBTask(launchPath: "/usr/bin/true", arguments: [], inDirectory: nil)
        let output = Pipe()
        let error = Pipe()
        task.setValue(output, forKey: "outputPipe")
        task.setValue(error, forKey: "errorPipe")
        task.setValue(false, forKey: "errorFinished")
        try output.fileHandleForWriting.write(contentsOf: Data("buffered output".utf8))
        try error.fileHandleForWriting.write(contentsOf: Data("buffered error".utf8))
        try output.fileHandleForWriting.close()
        try error.fileHandleForWriting.close()
        task.perform(NSSelectorFromString("scheduleOutputDrainAfterTaskExit"))
        let drained = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            (task.value(forKey: "outputFinished") as? Bool) == true && (task.value(forKey: "errorFinished") as? Bool) == true
        }, object: nil)
        wait(for: [drained], timeout: 2)
        XCTAssertEqual(task.value(forKey: "standardOutputBuffer") as? Data, Data("buffered output".utf8))
        XCTAssertEqual(task.value(forKey: "standardErrorBuffer") as? Data, Data("buffered error".utf8))
    }

    func testAddingForceKillToAGracefulRequestKeepsItsEarlierTerminationDeadline() {
        var schedule = PBChildProcessTerminationSchedule()
        schedule.mergeRequest(
            now: 100,
            gracePeriod: 10,
            forceKillDelay: nil,
            terminationWasSent: false
        )
        XCTAssertEqual(schedule.terminationDeadline, 10_000_000_100)
        XCTAssertNil(schedule.forceKillDeadline)

        // A later caller enables escalation without extending the original grace period.
        schedule.mergeRequest(
            now: 200,
            gracePeriod: 40,
            forceKillDelay: 20,
            terminationWasSent: false
        )
        XCTAssertEqual(schedule.terminationDeadline, 10_000_000_100)
        XCTAssertEqual(schedule.forceKillDeadline, 30_000_000_100)
    }

    func testDiagnosticRedactionPreservesURLPrefixesAndBoundaries() {
        let cases = [
            ("123+.-abc://dummy:password@example.invalid/repo", "123+.-abc://[redacted]@example.invalid/repo"),
            ("prefixhttps://dummy:password@example.invalid/repo", "prefixhttps://[redacted]@example.invalid/repo"),
            ("https://first@second@example.invalid/repo", "https://[redacted]@example.invalid/repo"),
            ("See https://δοκιμή:密碼@example.invalid/repo?query=a@b", "See https://[redacted]@b"),
            ("mail@example.invalid; -1://entry@example.invalid", "mail@example.invalid; -1://entry@example.invalid"),
            ("https://example.invalid/help\nmail@example.invalid", "https://example.invalid/help\nmail@example.invalid"),
        ]
        for (input, expected) in cases {
            XCTAssertEqual(PBTaskDiagnostics.redacted(input), expected)
        }
    }

    func testDiagnosticExtractionHandlesDynamicInputsAndPreservesExecutionData() throws {
        XCTAssertEqual(PBTaskDiagnostics.redacted(nil), "(null)")
        XCTAssertEqual(PBTaskDiagnostics.redacted(NSNumber(value: 42)), "42")
        XCTAssertEqual(PBTaskDiagnostics.displayArguments(["push", "HTTPS://dummy:password@example.invalid/repo", 7]), "push HTTPS://[redacted]@example.invalid/repo 7")
        let credential = "https://dummy:password@example.invalid/repo"
        let task = PBTask(launchPath: "/bin/sh", arguments: ["-c", "printf '%s' \"$1\"; printf '%s' \"$1\" >&2; exit 1", "fixture", credential], inDirectory: nil)
        task.separatesStandardError = true
        XCTAssertThrowsError(try task.launch()) { error in
            XCTAssertFalse(String(describing: error).contains("dummy:password"))
            XCTAssertFalse((error as NSError).localizedFailureReason?.contains("dummy:password") == true)
        }
        XCTAssertEqual((task.value(forKey: "arguments") as? [String])?.last, credential)
        XCTAssertEqual(task.standardOutputString(), credential)
        XCTAssertEqual(String(decoding: task.standardErrorData, as: UTF8.self), credential)
    }

    private final class MissingPipeTask: PBTask {
        private var pipeCount = 0
        var failedPipeNumber = 0

        @objc(makePipe)
        func makePipe() -> Pipe? { // swiftlint:disable:this unused_declaration
            // PBTask invokes this hook through Objective-C dispatch.
            pipeCount += 1
            return pipeCount == failedPipeNumber ? nil : Pipe()
        }
    }

    // swift6-safety-justification: `lock` protects every access to recorded events and output data.
    private final class EventRecorder: @unchecked Sendable {
        private let lock = NSLock()
        private var storedEvents: [String] = []
        private var storedData = Data()

        var events: [String] {
            lock.lock()
            defer { lock.unlock() }
            return storedEvents
        }

        var data: Data {
            lock.lock()
            defer { lock.unlock() }
            return storedData
        }

        func recordChunk(_ data: Data) {
            lock.lock()
            storedEvents.append("chunk")
            storedData.append(data)
            lock.unlock()
        }

        func recordCompletion() {
            lock.lock()
            storedEvents.append("completion")
            lock.unlock()
        }
    }

    private func temporaryFileURL(named name: String) -> URL {
        GitXTestGitEnvironment.temporaryDirectory
            .appendingPathComponent("gitx-pbtask-\(UUID().uuidString)-\(name)")
    }

    private func waitForProcessesToExit(_ processIdentifiers: [pid_t], timeout: TimeInterval = 2) {
        let exited = XCTNSPredicateExpectation(
            predicate: NSPredicate { _, _ in
                processIdentifiers.allSatisfy(self.processHasTerminated)
            },
            object: nil
        )
        wait(for: [exited], timeout: timeout)
    }

    private func processHasTerminated(_ processIdentifier: pid_t) -> Bool {
        var information = proc_bsdinfo()
        let informationSize = MemoryLayout<proc_bsdinfo>.size
        let returnedSize = withUnsafeMutablePointer(to: &information) { pointer in
            proc_pidinfo(
                processIdentifier,
                PROC_PIDTBSDINFO,
                0,
                pointer,
                Int32(informationSize)
            )
        }
        return returnedSize <= 0 || information.pbi_status == SZOMB
    }

    /// A caller can keep a variable the app inherited away from the child,
    /// while one it sets itself still arrives.
    func testRemovedEnvironmentKeysNeverReachTheChild() throws {
        let names = ["GITX_PBTASK_REMOVED_PROBE", "GITX_PBTASK_KEPT_PROBE", "GITX_PBTASK_READDED_PROBE"]
        let saved = names.map { getenv($0).map { String(cString: $0) } }
        defer {
            for (name, value) in zip(names, saved) {
                if let value {
                    setenv(name, value, 1)
                } else {
                    unsetenv(name)
                }
            }
        }
        for name in names {
            setenv(name, "inherited", 1)
        }
        let task = PBTask(
            launchPath: "/bin/sh",
            arguments: [
                "-c",
                "printf '%s|%s|%s' \"${GITX_PBTASK_REMOVED_PROBE-unset}\" \"${GITX_PBTASK_KEPT_PROBE-unset}\" \"${GITX_PBTASK_READDED_PROBE-unset}\"",
            ],
            inDirectory: nil
        )
        task.removedEnvironmentKeys = ["GITX_PBTASK_REMOVED_PROBE", "GITX_PBTASK_READDED_PROBE"]
        task.additionalEnvironment = ["GITX_PBTASK_READDED_PROBE": "added"]

        try task.launch()

        XCTAssertEqual(String(decoding: task.standardOutputData, as: UTF8.self), "unset|inherited|added")
    }

    func testSeparateStreamsAndCurrentTaskDiagnostics() throws {
        let credential = "dummy-user:dummy-password"
        let task = PBTask(launchPath: "/bin/sh", arguments: ["-c", "printf status; printf diagnostic >&2; exit 1", "https://\(credential)@example.invalid/repo"], inDirectory: nil)
        task.separatesStandardError = true
        XCTAssertThrowsError(try task.launch()) { error in
            XCTAssertEqual((error as NSError).userInfo[PBTaskTerminationOutputKey] as? String, "diagnostic")
            XCTAssertFalse((error as NSError).localizedFailureReason?.contains(credential) == true)
        }
        XCTAssertEqual(String(decoding: task.standardOutputData, as: UTF8.self), "status")
        XCTAssertEqual(String(decoding: task.standardErrorData, as: UTF8.self), "diagnostic")
        XCTAssertFalse(task.description.contains(credential))
    }

    func testDebugLoggingPreferenceStillRunsTask() throws {
        let defaults = UserDefaults.standard
        let key = "Show Debug Messages"
        let previousValue = defaults.object(forKey: key)
        defer {
            if let previousValue {
                defaults.set(previousValue, forKey: key)
            } else {
                defaults.removeObject(forKey: key)
            }
        }
        defaults.set(true, forKey: key)
        let task = PBTask(
            launchPath: "/usr/bin/printf",
            arguments: ["debug-enabled"],
            inDirectory: nil
        )

        try task.launch()

        XCTAssertEqual(task.standardOutputString(), "debug-enabled")
    }

    func testParentExitSucceedsWhenDescendantKeepsOutputPipeOpen() {
        let task = PBTask(
            launchPath: "/bin/sh",
            arguments: ["-c", "printf parent-complete; (/bin/sleep 1) &"],
            inDirectory: nil
        )
        task.timeout = 0.35

        XCTAssertNoThrow(try task.launch())
        XCTAssertEqual(task.standardOutputString(), "parent-complete")
    }

    func testExpiredOutputDrainFinishesAfterInFlightReadCompletes() throws {
        let task = PBTask(
            launchPath: "/usr/bin/true",
            arguments: [],
            inDirectory: nil
        )
        task.setValue(true, forKey: "outputDrainExpired")
        task.setValue(Pipe(), forKey: "outputPipe")
        task.perform(NSSelectorFromString("configureOutputReader"))
        let outputPipe = try XCTUnwrap(task.value(forKey: "outputPipe") as? Pipe)

        try outputPipe.fileHandleForWriting.write(contentsOf: Data("drained".utf8))
        let drainFinished = XCTNSPredicateExpectation(
            predicate: NSPredicate { _, _ in
                (task.value(forKey: "outputFinished") as? Bool) == true
            },
            object: nil
        )
        wait(for: [drainFinished], timeout: 2)

        outputPipe.fileHandleForReading.readabilityHandler = nil
        try outputPipe.fileHandleForWriting.close()
        try outputPipe.fileHandleForReading.close()
    }

    func testExpiredErrorEOFDrainsOutputThatNeverReceivedAReadCallback() throws {
        let task = PBTask(launchPath: "/usr/bin/true", arguments: [], inDirectory: nil)
        let output = Pipe()
        let error = Pipe()
        task.setValue(output, forKey: "outputPipe")
        task.setValue(error, forKey: "errorPipe")
        task.setValue(false, forKey: "errorFinished")
        task.setValue(true, forKey: "outputDrainExpired")
        try output.fileHandleForWriting.write(contentsOf: Data("buffered before error EOF".utf8))
        try output.fileHandleForWriting.close()
        task.perform(NSSelectorFromString("configureErrorReader"))
        try error.fileHandleForWriting.close()
        let drained = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            (task.value(forKey: "outputFinished") as? Bool) == true
                && (task.value(forKey: "errorFinished") as? Bool) == true
        }, object: nil)
        wait(for: [drained], timeout: 2)
        XCTAssertEqual(task.value(forKey: "standardOutputBuffer") as? Data, Data("buffered before error EOF".utf8))
    }

    func testExpiredErrorDrainFinishesAfterInFlightReadCompletes() throws {
        let task = PBTask(
            launchPath: "/usr/bin/true",
            arguments: [],
            inDirectory: nil
        )
        task.separatesStandardError = true
        task.setValue(false, forKey: "errorFinished")
        task.setValue(true, forKey: "outputDrainExpired")
        task.setValue(Pipe(), forKey: "errorPipe")
        task.perform(NSSelectorFromString("configureErrorReader"))
        let errorPipe = try XCTUnwrap(task.value(forKey: "errorPipe") as? Pipe)

        try errorPipe.fileHandleForWriting.write(contentsOf: Data("drained diagnostic".utf8))
        let drainFinished = XCTNSPredicateExpectation(
            predicate: NSPredicate { _, _ in
                (task.value(forKey: "errorFinished") as? Bool) == true
            },
            object: nil
        )
        wait(for: [drainFinished], timeout: 2)
        XCTAssertEqual(task.value(forKey: "standardErrorBuffer") as? Data, Data("drained diagnostic".utf8))

        errorPipe.fileHandleForReading.readabilityHandler = nil
        try errorPipe.fileHandleForWriting.close()
        try errorPipe.fileHandleForReading.close()
    }

    func testTerminationHandlerUsesRequestedQueue() {
        let completion = expectation(description: "termination callback")
        let queue = DispatchQueue(label: "org.gitx.tests.pbtask-termination")
        let queueKey = DispatchSpecificKey<Bool>()
        queue.setSpecific(key: queueKey, value: true)
        let task = PBTask(
            launchPath: "/usr/bin/true",
            arguments: [],
            inDirectory: nil
        )

        task.perform(on: queue) { error in
            XCTAssertNil(error)
            XCTAssertEqual(DispatchQueue.getSpecific(key: queueKey), true)
            completion.fulfill()
        }

        wait(for: [completion], timeout: 5)
    }

    func testTaskRetainsProcessOwnershipUntilCompletionAfterCallerReleasesIt() {
        let completion = expectation(description: "retained task completion")
        weak var releasedTask: PBTask?

        autoreleasepool {
            var task: PBTask? = PBTask(
                launchPath: "/bin/sh",
                arguments: ["-c", "sleep 0.05; printf retained"],
                inDirectory: nil
            )
            releasedTask = task
            task?.perform(on: DispatchQueue.global(qos: .userInitiated)) { data, error in
                XCTAssertNil(error)
                XCTAssertEqual(data, Data("retained".utf8))
                completion.fulfill()
            }
            task = nil
            XCTAssertNotNil(releasedTask)
        }

        wait(for: [completion], timeout: 5)
        let released = XCTNSPredicateExpectation(
            predicate: NSPredicate { _, _ in releasedTask == nil },
            object: nil
        )
        wait(for: [released], timeout: 2)
    }

    func testCompletionObservesMergedOutputInWriteOrderIncludingFinalByte() {
        let completion = expectation(description: "output callback")
        let queue = DispatchQueue(label: "org.gitx.tests.pbtask-output")
        let task = PBTask(
            launchPath: "/bin/sh",
            arguments: [
                "-c",
                "printf 'stdout-one'; printf 'stderr-two' >&2; printf 'terminal-byte'",
            ],
            inDirectory: nil
        )

        task.perform(on: queue) { data, error in
            XCTAssertNil(error)
            XCTAssertEqual(data, Data("stdout-onestderr-twoterminal-byte".utf8))
            completion.fulfill()
        }

        wait(for: [completion], timeout: 5)
        XCTAssertEqual(task.standardOutputData, Data("stdout-onestderr-twoterminal-byte".utf8))
    }

    func testRawStandardOutputDataPreservesInvalidUTF8() {
        let task = PBTask(
            launchPath: "/bin/sh",
            arguments: ["-c", "printf '\\377'"],
            inDirectory: nil
        )

        XCTAssertNoThrow(try task.launch())
        XCTAssertEqual(task.standardOutputData, Data([0xFF]))
        XCTAssertNil(task.standardOutputString())
    }

    func testFailureCompletionFollowsCompleteMergedOutput() {
        let completion = expectation(description: "failure callback")
        let queue = DispatchQueue(label: "org.gitx.tests.pbtask-failure-output")
        let queueKey = DispatchSpecificKey<Bool>()
        queue.setSpecific(key: queueKey, value: true)
        let task = PBTask(
            launchPath: "/bin/sh",
            arguments: [
                "-c",
                "printf 'stdout-one'; printf 'stderr-two' >&2; printf 'terminal-byte'; exit 17",
            ],
            inDirectory: nil
        )

        task.perform(on: queue) { data, error in
            XCTAssertNil(data)
            XCTAssertEqual(DispatchQueue.getSpecific(key: queueKey), true)
            let taskError = error as NSError?
            XCTAssertEqual(taskError?.domain, PBTaskErrorDomain)
            XCTAssertEqual(taskError?.code, Int(PBTaskErrorCode.nonZeroExitCodeError.rawValue))
            XCTAssertEqual(taskError?.userInfo[PBTaskTerminationStatusKey] as? NSNumber, 17)
            XCTAssertEqual(
                taskError?.userInfo[PBTaskTerminationOutputKey] as? String,
                "stdout-onestderr-twoterminal-byte"
            )
            completion.fulfill()
        }

        wait(for: [completion], timeout: 5)
    }

    func testRawOutputChunksAreOrderedBeforeCompletion() {
        let completion = expectation(description: "streaming completion")
        let queue = DispatchQueue(label: "org.gitx.tests.pbtask-streaming")
        let recorder = EventRecorder()
        let task = PBTask(
            launchPath: "/bin/sh",
            arguments: [
                "-c",
                "printf 'stdout-one'; printf 'stderr-two' >&2; printf 'terminal-byte'",
            ],
            inDirectory: nil
        )

        task.perform(
            on: queue,
            outputChunkHandler: { recorder.recordChunk($0) },
            completionHandler: { data, error in
                XCTAssertNil(error)
                XCTAssertEqual(data, recorder.data)
                recorder.recordCompletion()
                completion.fulfill()
            }
        )

        wait(for: [completion], timeout: 5)
        XCTAssertEqual(recorder.data, Data("stdout-onestderr-twoterminal-byte".utf8))
        XCTAssertEqual(recorder.events.last, "completion")
        XCTAssertTrue(recorder.events.dropLast().allSatisfy { $0 == "chunk" })
    }

    func testSeparateStandardErrorNeverEntersOutputChunks() throws {
        let recorder = EventRecorder()
        let task = PBTask(
            launchPath: "/bin/sh",
            arguments: ["-c", "printf '\\000\\377'; printf 'diagnostic' >&2"],
            inDirectory: nil
        )
        task.separatesStandardError = true

        try task.launch(outputChunkHandler: recorder.recordChunk)

        XCTAssertEqual(recorder.data, Data([0x00, 0xFF]))
        XCTAssertEqual(task.standardOutputData, Data([0x00, 0xFF]))
        XCTAssertEqual(task.standardErrorData, Data("diagnostic".utf8))
    }

    func testSeparateStandardErrorIsBoundedAndUsedForFailureDiagnostics() {
        let task = PBTask(
            launchPath: "/bin/sh",
            arguments: ["-c", "head -c 70000 /dev/zero >&2; printf 'output'; exit 7"],
            inDirectory: nil
        )
        task.separatesStandardError = true

        XCTAssertThrowsError(try task.launch()) { error in
            let taskError = error as NSError
            XCTAssertEqual(taskError.userInfo[PBTaskTerminationStatusKey] as? NSNumber, 7)
            XCTAssertEqual((taskError.userInfo[PBTaskTerminationOutputKey] as? String)?.utf8.count, 65536)
        }
        XCTAssertEqual(task.standardOutputData, Data("output".utf8))
        XCTAssertEqual(task.standardErrorData.count, 65536)
    }

    func testSeparateStandardErrorAtExactLimitIsNotTrimmed() throws {
        let task = PBTask(
            launchPath: "/bin/sh",
            arguments: ["-c", "head -c 65536 /dev/zero >&2"],
            inDirectory: nil
        )
        task.separatesStandardError = true

        try task.launch()

        XCTAssertEqual(task.standardErrorData, Data(repeating: 0, count: 65536))
    }

    func testSeparateStandardErrorRetainsSuffixAfterRepeatedTrimming() throws {
        let stderrFile = temporaryFileURL(named: "repeated-stderr")
        defer { try? FileManager.default.removeItem(at: stderrFile) }
        let output = String(repeating: "A", count: 70000)
            + String(repeating: "B", count: 70000)
            + String(repeating: "C", count: 70000)
        try Data(output.utf8).write(to: stderrFile)
        let task = PBTask(
            launchPath: "/bin/sh",
            arguments: ["-c", "cat \"$1\" >&2; exit 7", "sh", stderrFile.path],
            inDirectory: nil
        )
        task.separatesStandardError = true

        XCTAssertThrowsError(try task.launch()) { error in
            let taskError = error as NSError
            XCTAssertEqual(
                taskError.userInfo[PBTaskTerminationOutputKey] as? String,
                String(repeating: "C", count: 65536)
            )
        }
        XCTAssertEqual(task.standardErrorData, Data(repeating: 0x43, count: 65536))
    }

    func testSeparateStandardErrorRetainsDecodableMultibyteFailureDiagnostics() throws {
        let stderrFile = temporaryFileURL(named: "multibyte-stderr")
        defer { try? FileManager.default.removeItem(at: stderrFile) }
        let character = "€"
        let output = String(repeating: character, count: 23334)
        try Data(output.utf8).write(to: stderrFile)
        let task = PBTask(
            launchPath: "/bin/sh",
            arguments: ["-c", "cat \"$1\" >&2; exit 7", "sh", stderrFile.path],
            inDirectory: nil
        )
        task.separatesStandardError = true

        XCTAssertThrowsError(try task.launch()) { error in
            let taskError = error as NSError
            XCTAssertEqual(taskError.userInfo[PBTaskTerminationStatusKey] as? NSNumber, 7)
            let diagnostic = taskError.userInfo[PBTaskTerminationOutputKey] as? String
            let expectedSuffix = String(repeating: character, count: 21845)
            XCTAssertTrue(diagnostic == expectedSuffix, "Retained stderr should be an exact, decodable suffix")
        }
        XCTAssertLessThanOrEqual(task.standardErrorData.count, 65536)
        XCTAssertEqual(String(data: task.standardErrorData, encoding: .utf8)?.count, 21845)
    }

    func testStreamingCanAvoidAccumulatingStandardOutput() throws {
        let recorder = EventRecorder()
        let task = PBTask(
            launchPath: "/usr/bin/printf",
            arguments: ["streamed-data"],
            inDirectory: nil
        )
        task.capturesStandardOutput = false

        try task.launch(outputChunkHandler: recorder.recordChunk)

        XCTAssertEqual(recorder.data, Data("streamed-data".utf8))
        XCTAssertEqual(task.standardOutputData, Data())
    }

    func testMissingInputPipeFailsBeforeLaunchingChild() {
        let task = MissingPipeTask(
            launchPath: "/usr/bin/cat",
            arguments: [],
            inDirectory: nil
        )
        task.failedPipeNumber = 2
        task.standardInputData = Data("payload".utf8)

        XCTAssertThrowsError(try task.launch()) { error in
            let taskError = error as NSError
            XCTAssertEqual(taskError.domain, PBTaskErrorDomain)
            XCTAssertEqual(taskError.code, Int(PBTaskErrorCode.launchError.rawValue))
            let exception = taskError.userInfo[PBTaskUnderlyingExceptionKey] as? NSException
            XCTAssertTrue(exception?.reason?.contains("standard input pipe") == true)
        }
    }

    func testMissingOutputAndErrorPipesFailClearly() {
        for (number, expected) in [(1, "standard output pipe"), (2, "standard error pipe")] {
            let task = MissingPipeTask(launchPath: "/usr/bin/true", arguments: [], inDirectory: nil)
            task.failedPipeNumber = number
            task.separatesStandardError = true

            XCTAssertThrowsError(try task.launch()) { error in
                let taskError = error as NSError
                XCTAssertEqual(taskError.code, Int(PBTaskErrorCode.launchError.rawValue))
                let exception = taskError.userInfo[PBTaskUnderlyingExceptionKey] as? NSException
                XCTAssertTrue(exception?.reason?.contains(expected) == true)
            }
        }
    }

    func testSynchronousStreamingPreservesNonZeroExitErrorAndOutput() {
        let recorder = EventRecorder()
        let task = PBTask(
            launchPath: "/bin/sh",
            arguments: ["-c", "printf 'streamed failure'; exit 23"],
            inDirectory: nil
        )

        XCTAssertThrowsError(
            try task.launch(outputChunkHandler: recorder.recordChunk)
        ) { error in
            let taskError = error as NSError
            XCTAssertEqual(taskError.domain, PBTaskErrorDomain)
            XCTAssertEqual(taskError.code, Int(PBTaskErrorCode.nonZeroExitCodeError.rawValue))
            XCTAssertEqual(taskError.userInfo[PBTaskTerminationStatusKey] as? NSNumber, 23)
            XCTAssertEqual(
                taskError.userInfo[PBTaskTerminationOutputKey] as? String,
                "streamed failure"
            )
        }
        XCTAssertEqual(recorder.data, Data("streamed failure".utf8))
    }

    func testSynchronousStreamingExecutableScriptPreservesFailure() throws {
        let scriptURL = temporaryFileURL(named: "streaming-failure-hook")
        defer { try? FileManager.default.removeItem(at: scriptURL) }
        try "#!/bin/sh\nprintf 'script failure'\nexit 23\n".write(
            to: scriptURL,
            atomically: true,
            encoding: .utf8
        )
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o755],
            ofItemAtPath: scriptURL.path
        )
        let recorder = EventRecorder()
        let task = PBTask(
            launchPath: scriptURL.path,
            arguments: [],
            inDirectory: nil
        )

        XCTAssertThrowsError(
            try task.launch(outputChunkHandler: recorder.recordChunk)
        ) { error in
            let taskError = error as NSError
            XCTAssertEqual(taskError.userInfo[PBTaskTerminationStatusKey] as? NSNumber, 23)
            XCTAssertEqual(
                taskError.userInfo[PBTaskTerminationOutputKey] as? String,
                "script failure"
            )
        }
        XCTAssertEqual(recorder.data, Data("script failure".utf8))
    }

    func testIncrementalUTF8DecoderBuffersSplitScalarsAndFlushesFinalBytes() {
        let decoder = PBIncrementalUTF8Decoder()

        XCTAssertEqual(decoder.append(Data([0x41, 0xE2])), "A")
        XCTAssertEqual(decoder.append(Data([0x82])), "")
        XCTAssertEqual(decoder.append(Data([0xAC, 0x20, 0xF0, 0x9F])), "€ ")
        XCTAssertEqual(decoder.append(Data([0x98, 0x80])), "😀")
        XCTAssertEqual(decoder.finish(), "")

        XCTAssertEqual(decoder.append(Data([0xE2, 0x82])), "")
        XCTAssertEqual(decoder.finish(), "�")
        XCTAssertEqual(decoder.finish(), "")

        XCTAssertEqual(decoder.append(Data([0xC2, 0xA2])), "¢")
        XCTAssertEqual(decoder.append(Data([0xE2, 0x41])), "�A")
        XCTAssertEqual(decoder.append(Data([0xFF])), "�")
    }

    func testTerminationBeforeLaunchReturnsCancellationError() {
        let task = PBTask(
            launchPath: "/usr/bin/true",
            arguments: [],
            inDirectory: nil
        )
        task.terminate()

        XCTAssertThrowsError(try task.launch()) { error in
            let cancellationError = error as NSError
            XCTAssertEqual(cancellationError.domain, NSCocoaErrorDomain)
            XCTAssertEqual(cancellationError.code, NSUserCancelledError)
        }
    }

    func testTerminationAfterObservableLaunchReportsCaughtSignalError() {
        let markerURL = temporaryFileURL(named: "launched")
        defer { try? FileManager.default.removeItem(at: markerURL) }
        let task = PBTask(
            launchPath: "/bin/sh",
            arguments: [
                "-c",
                "printf launched > \"$PB_TASK_MARKER\"; exec /bin/sleep 30",
            ],
            inDirectory: nil
        )
        task.additionalEnvironment = ["PB_TASK_MARKER": markerURL.path]
        let terminated = expectation(description: "terminated task reports an error")

        task.perform(on: DispatchQueue.global(qos: .userInitiated)) { _, error in
            // Unlike pre-launch cancellation, terminating a running task surfaces the
            // child's death from SIGTERM, not a Cocoa user-cancelled error.
            let terminationError = error as NSError?
            XCTAssertEqual(terminationError?.domain, PBTaskErrorDomain)
            XCTAssertEqual(terminationError?.code, Int(PBTaskErrorCode.caughtSignalError.rawValue))
            terminated.fulfill()
        }
        let launched = XCTNSPredicateExpectation(
            predicate: NSPredicate { _, _ in
                FileManager.default.fileExists(atPath: markerURL.path)
            },
            object: markerURL as NSURL
        )
        wait(for: [launched], timeout: 5)
        task.terminate()
        wait(for: [terminated], timeout: 10)
    }

    func testGracefulTerminationAllowsTaskToFinishDuringGracePeriod() {
        let task = PBTask(launchPath: "/bin/sleep", arguments: ["0.05"], inDirectory: nil)
        let completed = expectation(description: "task completed normally")

        task.perform(on: DispatchQueue.global(qos: .userInitiated)) { _, error in
            XCTAssertNil(error)
            completed.fulfill()
        }
        task.terminate(afterGracePeriod: 0.2, forceKillAfter: 0.1)

        wait(for: [completed], timeout: 2)
    }

    func testGracefulTerminationCompletesAfterTaskHandlesSIGTERM() throws {
        let pidURL = temporaryFileURL(named: "graceful-finished-pid")
        defer { try? FileManager.default.removeItem(at: pidURL) }
        let task = PBTask(
            launchPath: "/bin/sh",
            arguments: [
                "-c",
                "trap 'exit 0' TERM; printf '%d' $$ > \"$PB_TASK_PID_FILE\"; while :; do :; done",
            ],
            inDirectory: nil
        )
        task.additionalEnvironment = ["PB_TASK_PID_FILE": pidURL.path]
        task.timeout = 0
        let completed = expectation(description: "task exits during graceful termination")

        task.perform(on: DispatchQueue.global(qos: .userInitiated)) { _, error in
            XCTAssertNil(error)
            completed.fulfill()
        }
        let launched = XCTNSPredicateExpectation(
            predicate: NSPredicate { _, _ in FileManager.default.fileExists(atPath: pidURL.path) },
            object: pidURL as NSURL
        )
        wait(for: [launched], timeout: 2)
        task.terminate(afterGracePeriod: 0, forceKillAfter: 0.2)
        wait(for: [completed], timeout: 2)

        let processID = try XCTUnwrap(pid_t(String(contentsOf: pidURL, encoding: .utf8)))
        XCTAssertEqual(Darwin.kill(processID, 0), -1)
    }

    func testGracefulTerminationEscalatesForSameProcessIgnoringSIGTERM() throws {
        let pidURL = temporaryFileURL(named: "graceful-termination-pid")
        defer {
            if let contents = try? String(contentsOf: pidURL, encoding: .utf8),
               let processID = pid_t(contents)
            {
                _ = Darwin.kill(processID, SIGKILL)
            }
            try? FileManager.default.removeItem(at: pidURL)
        }
        let task = PBTask(
            launchPath: "/bin/sh",
            arguments: [
                "-c",
                "trap '' TERM; printf '%d' $$ > \"$PB_TASK_PID_FILE\"; while :; do :; done",
            ],
            inDirectory: nil
        )
        task.additionalEnvironment = ["PB_TASK_PID_FILE": pidURL.path]
        task.timeout = 0
        let completed = expectation(description: "force-killed task completed")

        task.perform(on: DispatchQueue.global(qos: .userInitiated)) { _, error in
            let taskError = error as NSError?
            XCTAssertEqual(taskError?.domain, PBTaskErrorDomain)
            XCTAssertEqual(taskError?.code, Int(PBTaskErrorCode.caughtSignalError.rawValue))
            completed.fulfill()
        }
        let launched = XCTNSPredicateExpectation(
            predicate: NSPredicate { _, _ in FileManager.default.fileExists(atPath: pidURL.path) },
            object: pidURL as NSURL
        )
        wait(for: [launched], timeout: 2)
        task.terminate(afterGracePeriod: 0.05, forceKillAfter: 0.1)
        wait(for: [completed], timeout: 2)

        let processID = try XCTUnwrap(pid_t(String(contentsOf: pidURL, encoding: .utf8)))
        XCTAssertEqual(Darwin.kill(processID, 0), -1)
    }

    func testTerminateSignalsTheEntireCooperativeProcessGroup() throws {
        let leaderPIDURL = temporaryFileURL(named: "cooperative-group-leader")
        let descendantPIDURL = temporaryFileURL(named: "cooperative-group-descendant")
        defer {
            for url in [leaderPIDURL, descendantPIDURL] {
                if let contents = try? String(contentsOf: url, encoding: .utf8),
                   let processID = pid_t(contents)
                {
                    _ = Darwin.kill(processID, SIGKILL)
                }
                try? FileManager.default.removeItem(at: url)
            }
        }
        let task = PBTask(
            launchPath: "/bin/sh",
            arguments: [
                "-c",
                "/bin/sleep 30 & child=$!; " +
                    "trap 'wait \"$child\"; exit 0' TERM; " +
                    "printf '%d' $$ > \"$PB_TASK_LEADER_PID_FILE\"; " +
                    "printf '%d' \"$child\" > \"$PB_TASK_DESCENDANT_PID_FILE\"; " +
                    "while :; do wait \"$child\"; done",
            ],
            inDirectory: nil
        )
        task.additionalEnvironment = [
            "PB_TASK_LEADER_PID_FILE": leaderPIDURL.path,
            "PB_TASK_DESCENDANT_PID_FILE": descendantPIDURL.path,
        ]
        task.timeout = 0
        let completed = expectation(description: "cooperative process group terminated")

        task.perform(on: DispatchQueue.global(qos: .userInitiated)) { _, error in
            XCTAssertNil(error)
            completed.fulfill()
        }
        let launched = XCTNSPredicateExpectation(
            predicate: NSPredicate { _, _ in
                FileManager.default.fileExists(atPath: leaderPIDURL.path) &&
                    FileManager.default.fileExists(atPath: descendantPIDURL.path)
            },
            object: nil
        )
        wait(for: [launched], timeout: 2)
        task.terminate()
        wait(for: [completed], timeout: 2)

        let leaderPID = try XCTUnwrap(pid_t(String(contentsOf: leaderPIDURL, encoding: .utf8)))
        let descendantPID = try XCTUnwrap(pid_t(String(contentsOf: descendantPIDURL, encoding: .utf8)))
        waitForProcessesToExit([leaderPID, descendantPID])
    }

    func testGracefulTerminationRetainsLeaderUntilIgnoringDescendantIsForceKilled() throws {
        let leaderPIDURL = temporaryFileURL(named: "escalating-group-leader")
        let descendantPIDURL = temporaryFileURL(named: "escalating-group-descendant")
        defer {
            for url in [leaderPIDURL, descendantPIDURL] {
                if let contents = try? String(contentsOf: url, encoding: .utf8),
                   let processID = pid_t(contents)
                {
                    _ = Darwin.kill(processID, SIGKILL)
                }
                try? FileManager.default.removeItem(at: url)
            }
        }
        let task = PBTask(
            launchPath: "/bin/sh",
            arguments: [
                "-c",
                "/bin/sh -c 'trap \"\" TERM; printf \"%d\" $$ > \"$PB_TASK_DESCENDANT_PID_FILE\"; " +
                    "while :; do /bin/sleep 1; done' & child=$!; " +
                    "trap 'exit 0' TERM; " +
                    "printf '%d' $$ > \"$PB_TASK_LEADER_PID_FILE\"; " +
                    "while :; do wait \"$child\"; done",
            ],
            inDirectory: nil
        )
        task.additionalEnvironment = [
            "PB_TASK_LEADER_PID_FILE": leaderPIDURL.path,
            "PB_TASK_DESCENDANT_PID_FILE": descendantPIDURL.path,
        ]
        task.timeout = 0
        let completed = expectation(description: "process group force-killed")

        task.perform(on: DispatchQueue.global(qos: .userInitiated)) { _, error in
            XCTAssertNil(error)
            completed.fulfill()
        }
        let launched = XCTNSPredicateExpectation(
            predicate: NSPredicate { _, _ in
                FileManager.default.fileExists(atPath: leaderPIDURL.path) &&
                    FileManager.default.fileExists(atPath: descendantPIDURL.path)
            },
            object: nil
        )
        wait(for: [launched], timeout: 2)
        task.terminate(afterGracePeriod: 0, forceKillAfter: 0.2)
        wait(for: [completed], timeout: 2)

        let leaderPID = try XCTUnwrap(pid_t(String(contentsOf: leaderPIDURL, encoding: .utf8)))
        let descendantPID = try XCTUnwrap(pid_t(String(contentsOf: descendantPIDURL, encoding: .utf8)))
        waitForProcessesToExit([leaderPID, descendantPID])
    }

    func testLaunchUsesRequestedWorkingDirectory() throws {
        let directoryURL = GitXTestGitEnvironment.temporaryDirectory
            .appendingPathComponent("gitx-pbtask-directory-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directoryURL, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directoryURL) }
        let task = PBTask(launchPath: "/bin/pwd", arguments: [], inDirectory: directoryURL.path)

        try task.launch()

        let outputPath = try XCTUnwrap(
            task.standardOutputString()?.trimmingCharacters(in: .whitespacesAndNewlines)
        )
        XCTAssertEqual(
            URL(fileURLWithPath: outputPath).resolvingSymlinksInPath(),
            directoryURL.resolvingSymlinksInPath()
        )
    }

    func testChildClosingStandardInputDuringLargeWriteDoesNotRaise() {
        // `head` exits after one byte, forcing the oversized write through PBTask's EPIPE cleanup path.
        let task = PBTask(
            launchPath: "/usr/bin/head",
            arguments: ["-c", "1"],
            inDirectory: nil
        )
        task.standardInputData = Data(repeating: 0x61, count: 1_000_000)

        XCTAssertNoThrow(try task.launch())
        XCTAssertEqual(task.standardOutputData, Data([0x61]))
    }

    func testParentFailureWinsWhenDescendantKeepsOutputPipeOpen() {
        let task = PBTask(
            launchPath: "/bin/sh",
            arguments: ["-c", "printf parent-failure >&2; (/bin/sleep 1) & exit 23"],
            inDirectory: nil
        )
        task.timeout = 0.35

        XCTAssertThrowsError(try task.launch()) { error in
            let taskError = error as NSError
            XCTAssertEqual(taskError.domain, PBTaskErrorDomain)
            XCTAssertEqual(taskError.code, Int(PBTaskErrorCode.nonZeroExitCodeError.rawValue))
            XCTAssertEqual(taskError.userInfo[PBTaskTerminationStatusKey] as? NSNumber, 23)
            XCTAssertEqual(taskError.userInfo[PBTaskTerminationOutputKey] as? String, "parent-failure")
        }
    }

    func testTimeoutCompletionWaitsForChildTermination() throws {
        let markerURL = temporaryFileURL(named: "terminated")
        defer { try? FileManager.default.removeItem(at: markerURL) }
        let task = PBTask(
            launchPath: "/bin/sh",
            arguments: [
                "-c",
                "trap 'sleep 0.12; printf terminated > \"$PB_TASK_MARKER\"; exit 0' TERM; while :; do :; done",
            ],
            inDirectory: nil
        )
        task.additionalEnvironment = ["PB_TASK_MARKER": markerURL.path]
        task.timeout = 0.05

        XCTAssertThrowsError(try task.launch()) { error in
            let taskError = error as NSError
            XCTAssertEqual(taskError.domain, PBTaskErrorDomain)
            XCTAssertEqual(taskError.code, Int(PBTaskErrorCode.timeoutError.rawValue))
        }
        XCTAssertEqual(try String(contentsOf: markerURL, encoding: .utf8), "terminated")
    }

    func testTimeoutEscalatesWhenChildIgnoresTermination() throws {
        let pidURL = temporaryFileURL(named: "pid")
        defer {
            if let contents = try? String(contentsOf: pidURL, encoding: .utf8),
               let processID = pid_t(contents)
            {
                _ = Darwin.kill(processID, SIGKILL)
            }
            try? FileManager.default.removeItem(at: pidURL)
        }
        let task = PBTask(
            launchPath: "/bin/sh",
            arguments: [
                "-c",
                "trap '' TERM; printf '%d' $$ > \"$PB_TASK_PID_FILE\"; while :; do :; done",
            ],
            inDirectory: nil
        )
        task.additionalEnvironment = ["PB_TASK_PID_FILE": pidURL.path]
        task.timeout = 0.5
        let startedAt = Date()

        XCTAssertThrowsError(try task.launch()) { error in
            let taskError = error as NSError
            XCTAssertEqual(taskError.domain, PBTaskErrorDomain)
            XCTAssertEqual(taskError.code, Int(PBTaskErrorCode.timeoutError.rawValue))
        }

        let elapsed = Date().timeIntervalSince(startedAt)
        XCTAssertGreaterThan(elapsed, task.timeout + 0.15)
        XCTAssertLessThan(elapsed, task.timeout + 2.0)
        let processID = try XCTUnwrap(pid_t(String(contentsOf: pidURL, encoding: .utf8)))
        XCTAssertEqual(Darwin.kill(processID, 0), -1, "PBTask must reap the timed-out child before completion")
    }

    func testStoppedChildStillTimesOutAndIsForceKilled() throws {
        let pidURL = temporaryFileURL(named: "stopped-pid")
        let readyURL = temporaryFileURL(named: "stopped-ready")
        defer {
            if let contents = try? String(contentsOf: pidURL, encoding: .utf8),
               let processID = pid_t(contents)
            {
                _ = Darwin.kill(processID, SIGKILL)
            }
            try? FileManager.default.removeItem(at: pidURL)
            try? FileManager.default.removeItem(at: readyURL)
        }
        let task = PBTask(
            launchPath: "/bin/sh",
            arguments: [
                "-c",
                "trap '' TERM; " +
                    "printf '%d' $$ > \"$PB_TASK_PID_FILE\"; " +
                    "printf ready > \"$PB_TASK_READY_FILE\"; " +
                    "while :; do /bin/sleep 1; done",
            ],
            inDirectory: nil
        )
        task.additionalEnvironment = [
            "PB_TASK_PID_FILE": pidURL.path,
            "PB_TASK_READY_FILE": readyURL.path,
        ]
        task.timeout = 2
        let completed = expectation(description: "stopped process timed out")

        task.perform(on: DispatchQueue.global(qos: .userInitiated)) { _, error in
            let taskError = error as NSError?
            XCTAssertEqual(taskError?.domain, PBTaskErrorDomain)
            XCTAssertEqual(taskError?.code, Int(PBTaskErrorCode.timeoutError.rawValue))
            completed.fulfill()
        }
        let ready = XCTNSPredicateExpectation(
            predicate: NSPredicate { _, _ in FileManager.default.fileExists(atPath: readyURL.path) },
            object: nil
        )
        wait(for: [ready], timeout: 2)
        let processID = try XCTUnwrap(pid_t(String(contentsOf: pidURL, encoding: .utf8)))
        XCTAssertEqual(Darwin.kill(processID, SIGSTOP), 0)

        wait(for: [completed], timeout: 5)
        waitForProcessesToExit([processID])
    }
}
