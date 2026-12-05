// SPDX-License-Identifier: Apache-2.0
// One judgement for one rectangle at one scale (`Detector.sharesIdenticalEntries`, off unless the founder decides):
// entries of a call over exactly the same rectangle, cut into the same pieces, are one model input and are judged once.
// Off, each keeps its own key and needs its own judgements. Synthetic patches only.
import Foundation
import XCTest
@testable import DetectorCore
@testable import Preprocess
@testable import RegionFinder

final class JudgeOnceTests: XCTestCase {
    let ctx = JudgeContext(windowID: 7, startsCovered: false)

    /// A neutral textured picture and the rectangle the finder proposes for it.
    func picture() -> (RGBAImage, PixelRect) {
        var img = canvas(480, 360)
        paint(&img, PixelRect(x: 100, y: 80, w: 140, h: 120), channel: nil, seed: 5)
        let (d, _, _) = detector()
        let r = d.find(img, within: PixelRect(x: 0, y: 0, w: 480, h: 360)).regions.map(\.rect).max { $0.area < $1.area }!
        return (img, r)
    }

    /// A call over exactly a picture's rectangle: its whole pass is that picture, at the same scale. It is judged once (one
    /// piece per model), not once as the picture and again as the whole pass; both entries are reported, with one outcome.
    func testACallOverExactlyAPictureJudgesItOnce() {
        let (img, r) = picture()
        let (d, a, b) = detector()
        d.sharesIdenticalEntries = true
        let v = d.judge(img, context: ctx, within: r)
        let pieces = Detector.pieces(r).count
        XCTAssertEqual(v.judgements, pieces * 2, "one judgement of each piece by each model")
        XCTAssertEqual(a.calls, pieces); XCTAssertEqual(b.calls, pieces)
        let region = v.regions.first { $0.pass == .region && $0.rect == r }, whole = v.regions.first { $0.pass == .whole && $0.rect == r }
        XCTAssertNotNil(region); XCTAssertNotNil(whole)
        XCTAssertEqual(region?.display, whole?.display)
        XCTAssertEqual(v.overloaded, 0)
    }

    /// Shared, the entry still counts as one judgement per call for the clean checks: three calls make it reusable, as for
    /// any picture (`CLEAN_CHECKS`), and every call before that judges it afresh, with new jitter.
    func testASharedEntryStillNeedsItsCleanChecksCallByCall() {
        let (img, r) = picture()
        let (d, a, _) = detector()
        d.sharesIdenticalEntries = true
        var perCall: [Int] = []
        for _ in 0..<(VerdictCache.CLEAN_CHECKS + 1) {
            let before = a.calls
            _ = d.judge(img, context: ctx, within: r)
            perCall.append(a.calls - before)
        }
        let pieces = Detector.pieces(r).count
        XCTAssertEqual(Array(perCall.prefix(VerdictCache.CLEAN_CHECKS)), Array(repeating: pieces, count: VerdictCache.CLEAN_CHECKS),
                       "judged afresh at each of the first \(VerdictCache.CLEAN_CHECKS) calls")
        XCTAssertEqual(perCall.last, 0, "then reused from the cache, as one entry")
    }

    /// Off (the default): the picture and the whole pass over exactly it keep their own keys. Each is judged at every call
    /// until it has its own clean checks, so each of the first `CLEAN_CHECKS` calls judges both, with its own jitter.
    func testWithSharingOffThePictureAndTheWholePassEachNeedTheirOwnJudgements() {
        let (img, r) = picture()
        let (d, a, _) = detector()
        XCTAssertFalse(d.sharesIdenticalEntries, "off unless the founder decides")
        let pieces = Detector.pieces(r).count
        var perCall: [Int] = []
        for _ in 0..<(VerdictCache.CLEAN_CHECKS + 1) {
            let before = a.calls
            let v = d.judge(img, context: ctx, within: r)
            perCall.append(a.calls - before)
            XCTAssertNotNil(v.regions.first { $0.pass == .region && $0.rect == r }); XCTAssertNotNil(v.regions.first { $0.pass == .whole && $0.rect == r })
        }
        XCTAssertEqual(Array(perCall.prefix(VerdictCache.CLEAN_CHECKS)), Array(repeating: 2 * pieces, count: VerdictCache.CLEAN_CHECKS),
                       "the picture and the whole pass judged apart at each of the first \(VerdictCache.CLEAN_CHECKS) calls")
        XCTAssertEqual(perCall.last, 0, "then each reused from the cache under its own key")
    }

    /// Only the same rectangle cut into the same pieces is one input: the same rectangle cut otherwise is not.
    func testOnlyTheSameRectangleCutTheSameWayIsOneInput() {
        let r = PixelRect(x: 0, y: 0, w: 600, h: 100)
        let pieces = Detector.pieces(r)
        XCTAssertGreaterThan(pieces.count, 1)
        XCTAssertTrue(Detector.sameInput(r, pieces, r, pieces))
        XCTAssertFalse(Detector.sameInput(r, [r], r, pieces), "the same rectangle in other pieces is another input")
        XCTAssertFalse(Detector.sameInput(r, pieces, PixelRect(x: 0, y: 0, w: 600, h: 101), pieces), "another rectangle")
    }
}
