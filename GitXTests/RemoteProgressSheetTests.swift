import AppKit
@testable import GitX
import XCTest

@MainActor
private final class SheetCompletion {
    var called = false
    var error: Error?
}

/// The progress window that clones and remote operations show while they run.
@MainActor
final class RemoteProgressSheetTests: XCTestCase {
    /// Without a repository window the progress window runs app-modal, and
    /// its work ends the session from a dispatch to main. AppKit acts on that
    /// only when the modal loop handles another event, so work that outlasts
    /// the window's appearance must still close it as soon as it finishes.
    func testAnAppModalProgressWindowClosesAsSoonAsItsWorkFinishes() async throws {
        let sheet = PBRemoteProgressSheet(title: "Working", description: "Working on it")
        let completion = SheetCompletion()

        try await runAppModal("the progress window's work finishes") {
            sheet.begin(execution: { @Sendable () -> Error? in
                Thread.sleep(forTimeInterval: 1.5)
                return nil
            }, completion: { error in
                completion.called = true
                completion.error = error
            })
        }

        XCTAssertTrue(completion.called, "The completion runs once the window closes")
        XCTAssertNil(completion.error)
        XCTAssertFalse(sheet.window?.isVisible ?? false, "The progress window is hidden")
    }

    func testAnAppModalProgressWindowPassesOnItsWorksError() async throws {
        let sheet = PBRemoteProgressSheet(title: "Working", description: "Working on it")
        let completion = SheetCompletion()

        try await runAppModal("the progress window's work fails") {
            sheet.begin(execution: { @Sendable () -> Error? in
                Thread.sleep(forTimeInterval: 1.5)
                return NSError(domain: "RemoteProgressSheetTests", code: 7)
            }, completion: { error in
                completion.called = true
                completion.error = error
            })
        }

        XCTAssertTrue(completion.called)
        XCTAssertEqual((completion.error as NSError?)?.code, 7)
        XCTAssertFalse(sheet.window?.isVisible ?? false, "The progress window is hidden")
    }

    func testTheWindowIsTitledWithItsOperation() {
        let sheet = PBRemoteProgressSheet(title: "Cloning Repository", description: "Cloning repository at: x")

        XCTAssertEqual(sheet.window?.title, "Cloning Repository")
    }

    func testTheBarShowsAPercentageOnlyWhenOneIsReported() throws {
        let sheet = PBRemoteProgressSheet(title: "Cloning Repository", description: "Cloning repository at: x")
        let contentView = try XCTUnwrap(sheet.window?.contentView)
        let bar = try XCTUnwrap(Self.views(of: NSProgressIndicator.self, in: contentView).first)
        XCTAssertTrue(bar.isIndeterminate)
        XCTAssertTrue(texts(in: contentView).contains("Cloning repository at: x"))

        sheet.updateProgress(fraction: 0.42, text: "Receiving objects:  42% (42/100)")
        XCTAssertTrue(texts(in: contentView).contains("Receiving objects:  42% (42/100)"))
        XCTAssertFalse(bar.isIndeterminate)
        XCTAssertEqual(bar.doubleValue, 42, accuracy: 0.001)

        sheet.updateProgress(fraction: 1.5, text: "Receiving objects: 100% (100/100), done.")
        XCTAssertEqual(bar.doubleValue, bar.maxValue, accuracy: 0.001, "The bar never overfills")

        sheet.updateProgress(fraction: -1, text: "Cloning into 'x'...")
        XCTAssertTrue(texts(in: contentView).contains("Cloning into 'x'..."))
        XCTAssertTrue(bar.isIndeterminate)
        XCTAssertTrue(texts(in: contentView).contains("Cloning repository at: x"), "The description stays")
    }

    private func texts(in view: NSView) -> [String] {
        Self.views(of: NSTextField.self, in: view).map(\.stringValue)
    }

    private static func views<View: NSView>(of type: View.Type, in view: NSView) -> [View] {
        [view].compactMap { $0 as? View } + view.subviews.flatMap { views(of: type, in: $0) }
    }
}
