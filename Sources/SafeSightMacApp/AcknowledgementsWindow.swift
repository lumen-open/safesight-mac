// SPDX-License-Identifier: Apache-2.0
// The "Acknowledgements" window: the licence notices the app carries (AcknowledgementsView), read from its own
// Resources/notices folder. Like "How it works", it sits above the covers (SD-229), with the system's title bar and
// scroller and the theme's ground and words.
import AppKit
import SafeSightMacCore
import SafeSightMacCover

@MainActor
final class AcknowledgementsWindow {
    private let window: NSWindow

    init(notices: [Notice] = Notices.read(from: Notices.bundled)) {
        let page = AcknowledgementsView.make(notices: notices)
        // As tall as the page, or as the screen allows; the rest scrolls.
        let room = (NSScreen.main?.visibleFrame.height ?? 800) - 80
        let size = CGSize(width: page.frame.width, height: min(page.frame.height, max(room, 480)))
        window = NSWindow(contentRect: CGRect(origin: .zero, size: size), styleMask: [.titled, .closable],
                          backing: .buffered, defer: false)
        window.title = AppText.acknowledgementsTitle
        window.isReleasedWhenClosed = false
        window.isRestorable = false
        window.level = CoverLevels.appAbove
        window.titlebarAppearsTransparent = true
        window.backgroundColor = CoverTheme.dynamic(\.background)
        let scroll = NSScrollView(frame: CGRect(origin: .zero, size: size))
        scroll.autoresizingMask = [.width, .height]
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.drawsBackground = false
        scroll.documentView = page
        window.contentView = scroll
    }

    func show() {
        window.center()
        window.orderFrontRegardless()
    }
}
