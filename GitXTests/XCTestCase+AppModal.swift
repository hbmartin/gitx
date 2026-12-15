import AppKit
import XCTest

@MainActor
private final class AppModalRun {
    var finished = false
    var neededAnEvent = false
    var timedOut = false
    /// The app-modal window `body` entered, kept until the helper returns so
    /// that its visibility can still be read once the session hides it.
    var modalWindow: NSWindow?
    /// When the modal window was first seen hidden while `body` ran on.
    var hiddenSince: Date?
}

extension XCTestCase {
    /// Runs `body`, which may enter an app-modal session, from a run-loop
    /// timer, as a click would, and waits until it returns. A modal loop
    /// entered from inside an async test's main-queue job cannot run the main
    /// queue, so work that ends the session from a dispatch to main would
    /// never finish there.
    ///
    /// An app-modal window must end its session without waiting for the user
    /// to move the mouse. Once the window that `body` entered a session for
    /// has been hidden for a second and `body` still has not returned, one
    /// application-defined event is posted so the test can finish, and the
    /// test fails. Work that keeps the window up, however long, is not
    /// mistaken for that. Past `timeout`, the session is aborted and the
    /// test fails.
    @MainActor
    func runAppModal(
        _ description: String,
        timeout: TimeInterval = 60,
        file: StaticString = #filePath,
        line: UInt = #line,
        _ body: @escaping @MainActor () -> Void
    ) async throws {
        let run = AppModalRun()
        let deadline = Date().addingTimeInterval(timeout)
        let start = Timer(timeInterval: 0, repeats: false) { _ in
            // swift6-safety-justification: timers on the main run loop fire on the main thread.
            MainActor.assumeIsolated {
                body()
                run.finished = true
            }
        }
        // A modal session runs the main run loop in a mode that .common
        // includes, but not the main queue, so this watches from a timer.
        let watcher = Timer(timeInterval: 0.1, repeats: true) { _ in
            // swift6-safety-justification: timers on the main run loop fire on the main thread.
            MainActor.assumeIsolated {
                watch(run, description: description, deadline: deadline)
            }
        }
        RunLoop.main.add(start, forMode: .common)
        RunLoop.main.add(watcher, forMode: .common)
        defer { watcher.invalidate() }

        while !run.finished, !run.timedOut {
            // The watcher cannot time out a run loop that never runs.
            guard Date() < deadline.addingTimeInterval(5) else { break }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        guard run.finished, !run.timedOut else {
            XCTFail("Timed out waiting until \(description)", file: file, line: line)
            throw CancellationError()
        }
        XCTAssertFalse(run.neededAnEvent, "The modal window stayed up until another event arrived", file: file, line: line)
        XCTAssertNil(NSApp.modalWindow, "The modal session ended", file: file, line: line)
    }
}

@MainActor
private func watch(_ run: AppModalRun, description: String, deadline: Date) {
    guard !run.finished else { return }
    if let window = NSApp.modalWindow, window !== run.modalWindow {
        run.modalWindow = window
        run.hiddenSince = nil
        NSLog("[AppModal] %@: entered a modal session for %@", description, window.title)
    }
    let now = Date()
    guard now < deadline else {
        guard !run.timedOut else { return }
        run.timedOut = true
        NSLog("[AppModal] %@: timed out; aborting the modal session", description)
        if NSApp.modalWindow != nil {
            NSApp.abortModal()
        }
        postApplicationDefinedEvent()
        return
    }
    guard let window = run.modalWindow, !window.isVisible, NSApp.modalWindow == nil else {
        run.hiddenSince = nil
        return
    }
    guard let hiddenSince = run.hiddenSince else {
        run.hiddenSince = now
        return
    }
    guard !run.neededAnEvent, now.timeIntervalSince(hiddenSince) >= 1 else { return }
    run.neededAnEvent = true
    NSLog("[AppModal] %@: the modal window is hidden but its session has not ended; posting an event", description)
    postApplicationDefinedEvent()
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
