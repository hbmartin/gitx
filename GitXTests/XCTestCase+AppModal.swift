import AppKit
import XCTest

@MainActor
private final class AppModalRun {
    var finished = false
    var neededAnEvent = false
}

extension XCTestCase {
    /// Runs `body`, which may enter an app-modal session, from a run-loop
    /// timer, as a click would, and waits until it returns. A modal loop
    /// entered from inside an async test's main-queue job cannot run the main
    /// queue, so work that ends the session from a dispatch to main would
    /// never finish there.
    ///
    /// If `body` has not returned 10 s later, one application-defined event
    /// is posted so the test can finish, and the test fails: an app-modal
    /// window must end without waiting for the user to move the mouse.
    @MainActor
    func runAppModal(
        _ description: String,
        timeout: TimeInterval = 60,
        file: StaticString = #filePath,
        line: UInt = #line,
        _ body: @escaping @MainActor () -> Void
    ) async throws {
        let run = AppModalRun()
        let start = Timer(timeInterval: 0, repeats: false) { _ in
            // swift6-safety-justification: timers on the main run loop fire on the main thread.
            MainActor.assumeIsolated {
                body()
                run.finished = true
            }
        }
        let watchdog = Timer(timeInterval: 10, repeats: false) { _ in
            // swift6-safety-justification: timers on the main run loop fire on the main thread.
            MainActor.assumeIsolated {
                guard !run.finished else { return }
                run.neededAnEvent = true
                postApplicationDefinedEvent()
            }
        }
        RunLoop.main.add(start, forMode: .common)
        RunLoop.main.add(watchdog, forMode: .common)
        defer { watchdog.invalidate() }

        let deadline = Date().addingTimeInterval(timeout)
        while !run.finished {
            guard Date() < deadline else {
                XCTFail("Timed out waiting until \(description)", file: file, line: line)
                throw CancellationError()
            }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTAssertFalse(run.neededAnEvent, "The modal window stayed up until another event arrived", file: file, line: line)
        XCTAssertNil(NSApp.modalWindow, "The modal session ended", file: file, line: line)
    }
}

@MainActor
private func postApplicationDefinedEvent() {
    guard let event = NSEvent.otherEvent(
        with: .applicationDefined, location: .zero, modifierFlags: [],
        timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: 0, context: nil,
        subtype: 0, data1: 0, data2: 0
    ) else { return }
    NSApp.postEvent(event, atStart: false)
}
