// SPDX-License-Identifier: Apache-2.0
// The content of the "Acknowledgements" window: a line about the licence, then every licence notice the app holds
// (Notices), each under its file's name and in full, as the repository has it. Built from views alone, in the same
// style as "How it works" (HowItWorksView): the theme's ground and words, the system serif for headings. The notices
// are set in the system's monospaced face, so their own line breaks and indents read as written.
import AppKit
import SafeSightMacCore

@MainActor
public enum AcknowledgementsView {
    public static let width: CGFloat = 620
    static let pad: CGFloat = 32

    /// One label per notice, tagged so tests can find them: the heading names the file, the body holds its text.
    public static let headingTag = 1, bodyTag = 2

    /// A top-down view, sized to its content. With no notices, it says where they are instead.
    public static func make(notices: [Notice]) -> NSView {
        let inner = width - 2 * pad
        let page = HowItWorksView.Page(frame: CGRect(x: 0, y: 0, width: width, height: 100))
        var y: CGFloat = 16
        func add(_ l: NSTextField, after gap: CGFloat) {
            l.frame.origin = CGPoint(x: pad - 2, y: y)   // a label draws its text 2 points in
            page.addSubview(l)
            y += l.frame.height + gap
        }
        add(HowItWorksView.text(notices.isEmpty ? AppText.acknowledgementsMissing : AppText.acknowledgementsIntro,
                                font: CoverTheme.body(13), color: \.text, width: inner), after: 18)
        let mono = NSFont.monospacedSystemFont(ofSize: 11, weight: .regular)
        for n in notices {
            let h = HowItWorksView.text(n.path, font: CoverTheme.heading(15), color: \.text, width: inner,
                                        lineHeight: 1.1, kern: CoverTheme.headingKern(15))
            h.tag = headingTag
            add(h, after: 8)
            let b = n.text.map {
                HowItWorksView.text($0.trimmingCharacters(in: .whitespacesAndNewlines), font: mono, color: \.muted,
                                    width: inner, lineHeight: 1.1)
            } ?? HowItWorksView.text(AppText.noticeUnreadable, font: CoverTheme.body(13), color: \.muted, width: inner)
            b.tag = bodyTag
            add(b, after: 24)
        }
        page.frame.size.height = ceil(y + pad - 24)
        return page
    }
}
