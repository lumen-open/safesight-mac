// SPDX-License-Identifier: Apache-2.0
// The repair card leaves the drawn way out to the cover below it (so it shows once), still gives it to assistive
// tools in plain words, and offers Pause only in the practice state.
// Its views are built offscreen; no window is shown.
import AppKit
import Testing
@testable import SafeSightMacCore
@testable import SafeSightMacCover
@testable import SafeSightMacWatcher

@MainActor @Suite struct RepairCardTests {
    func views(_ v: NSView) -> [NSView] { v.subviews + v.subviews.flatMap(views) }

    @Test(arguments: [CoverTheme.light, .dark])
    func theCardLeavesTheWayOutToTheCoverButStillSaysIt(_ t: CoverTheme) throws {
        let v = RepairCardView.make(cause: .displayChanging, pause: true, theme: t, target: nil, tryAgain: nil, pause: nil, quit: nil)
        #expect(!views(v).contains { $0.accessibilityLabel() == AppText.wayOutLine }, "drawn once, on the cover below the card")
        #expect(v.accessibilityHelp() == AppText.wayOutLine, "covers are hidden from assistive tools; the card reads it aloud")
        let texts = views(v).compactMap { ($0 as? NSTextField)?.stringValue }
        #expect(texts.contains(AppText.repairHeading))
        #expect(texts.contains(FaultCause.displayChanging.plainWords))
        let buttons = views(v).compactMap { ($0 as? NSButton)?.title }
        #expect(buttons == [AppText.repairTryAgain, AppText.repairPause, AppText.repairQuit])
        #expect(views(v).allSatisfy { v.bounds.contains($0.frame) || $0.superview !== v }, "everything fits on the card")
    }

    @Test func pauseIsOfferedOnlyInThePracticeState() {
        let v = RepairCardView.make(cause: .notYetJudged, pause: false, theme: .light, target: nil, tryAgain: nil, pause: nil, quit: nil)
        #expect(views(v).compactMap { ($0 as? NSButton)?.title } == [AppText.repairTryAgain, AppText.repairQuit])
    }
}
