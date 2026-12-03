// SPDX-License-Identifier: Apache-2.0
// The Acknowledgements page, built offscreen from the repository's own notice files. No window is shown.
import AppKit
import Foundation
import Testing
@testable import SafeSightMacCore
@testable import SafeSightMacCover

@MainActor @Suite struct AcknowledgementsTests {
    let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("../..").standardized

    func labels(_ v: NSView) -> [NSTextField] { v.subviews.compactMap { $0 as? NSTextField } + v.subviews.flatMap(labels) }

    /// The page names every notice file and shows each one's text in full, in order, after the line about the licence.
    @Test func thePageShowsEveryNoticeInFull() {
        let notices = Notices.read(from: root)
        #expect(notices.count == Notices.paths(in: root).count && notices.count >= 3)
        let all = labels(AcknowledgementsView.make(notices: notices))
        #expect(all.first?.stringValue == AppText.acknowledgementsIntro)
        #expect(all.filter { $0.tag == AcknowledgementsView.headingTag }.map(\.stringValue) == notices.map(\.path))
        #expect(all.filter { $0.tag == AcknowledgementsView.bodyTag }.map(\.stringValue)
                == notices.map { $0.text?.trimmingCharacters(in: .whitespacesAndNewlines) ?? AppText.noticeUnreadable })
    }

    /// A notice that could not be read keeps its heading, with a plain line saying so.
    @Test func anUnreadableNoticeIsNamedAndSaysSo() {
        let all = labels(AcknowledgementsView.make(notices: [Notice(path: "LICENSES/x.txt", text: nil)]))
        #expect(all.filter { $0.tag == AcknowledgementsView.headingTag }.map(\.stringValue) == ["LICENSES/x.txt"])
        #expect(all.filter { $0.tag == AcknowledgementsView.bodyTag }.map(\.stringValue) == [AppText.noticeUnreadable])
    }

    /// With no notices, the page says where they are and shows nothing else.
    @Test func withoutNoticesThePageSaysWhereTheyAre() {
        #expect(labels(AcknowledgementsView.make(notices: [])).map(\.stringValue) == [AppText.acknowledgementsMissing])
    }

    /// Every label has room for its whole text, and the page holds them all.
    @Test func everyLabelFitsOnThePage() {
        let page = AcknowledgementsView.make(notices: Notices.read(from: root))
        for l in labels(page) {
            #expect(l.frame.maxY <= page.frame.height)
            #expect(l.frame.height >= l.fittingSize.height - 1, "\(l.stringValue.prefix(40))")
        }
    }
}
