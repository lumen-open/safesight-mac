// SPDX-License-Identifier: Apache-2.0
// A call told to judge only the entries over some rectangles (`JudgeContext.onlyOver`, used by step 3b's group calls):
// it reports the same entries, with the same outcomes, as the call without it, less those over none of the rectangles,
// and its whole pass in any case. Synthetic patches only.
import Foundation
import XCTest
@testable import DetectorCore
@testable import Preprocess
@testable import RegionFinder

final class OnlyOverTests: XCTestCase {
    /// Three textured pictures side by side on a plain page.
    func page() -> RGBAImage {
        var img = canvas(900, 300)
        paint(&img, PixelRect(x: 40, y: 60, w: 160, h: 140), channel: nil, seed: 3)
        paint(&img, PixelRect(x: 340, y: 60, w: 160, h: 140), channel: nil, seed: 4)
        paint(&img, PixelRect(x: 640, y: 60, w: 160, h: 140), channel: nil, seed: 5)
        return img
    }

    func testOnlyTheEntriesOverTheRectanglesAndTheWholePass() {
        let img = page(), area = PixelRect(x: 0, y: 0, w: 900, h: 300)
        let over = [PixelRect(x: 330, y: 50, w: 180, h: 160)]
        let (all, a1, _) = detector()
        let full = all.judge(img, context: JudgeContext(windowID: 7, startsCovered: false), within: area)
        let (some, a2, _) = detector()
        let only = some.judge(img, context: JudgeContext(windowID: 7, startsCovered: false, onlyOver: over), within: area)
        let kept = full.regions.filter { e in e.pass == .whole || over.contains { $0.intersects(e.rect) } }
        XCTAssertLessThan(kept.count, full.regions.count, "the page has entries over none of the rectangles")
        XCTAssertEqual(Set(only.regions.map { "\($0.pass) \($0.rect) \($0.display) \($0.reason)" }),
                       Set(kept.map { "\($0.pass) \($0.rect) \($0.display) \($0.reason)" }), "the same entries over them, with the same outcomes")
        XCTAssertNotNil(only.regions.first { $0.pass == .whole && $0.rect == area }, "the whole pass over the call's area")
        XCTAssertLessThan(only.judgements, full.judgements)
        XCTAssertLessThan(a2.calls, a1.calls)
    }

    /// Over nothing of the call's area, the call still judges its whole pass, and only that.
    func testTheWholePassIsJudgedEvenOverNoRectangle() {
        let img = page(), area = PixelRect(x: 0, y: 0, w: 900, h: 300)
        let (d, _, _) = detector()
        let v = d.judge(img, context: JudgeContext(windowID: 7, startsCovered: false, onlyOver: []), within: area)
        XCTAssertNotNil(v.regions.first { $0.pass == .whole && $0.rect == area }, "the whole pass over the call's area")
        XCTAssertTrue(v.regions.allSatisfy { $0.pass == .whole }, "and nothing else")
    }

    /// Without it, every entry, as before.
    func testNilMeansEveryEntry() {
        let img = page(), area = PixelRect(x: 0, y: 0, w: 900, h: 300)
        let (d1, _, _) = detector(), (d2, _, _) = detector()
        let a = d1.judge(img, context: JudgeContext(windowID: 7, startsCovered: false), within: area)
        let b = d2.judge(img, context: JudgeContext(windowID: 7, startsCovered: false, onlyOver: nil), within: area)
        XCTAssertEqual(a.regions.count, b.regions.count)
        XCTAssertEqual(a.judgements, b.judgements)
    }
}
