// SPDX-License-Identifier: Apache-2.0
// The cover layer for one display, show-first (chapter 05, sections 5.2, 5.5, 5.6, 5.11, 5.12).
//
// Every window is shown live and judged just after, on what changed. A flagged picture is covered as
// soon as its verdict arrives; a contained one is blurred. A picture can be seen for a moment first
// (SL-020). A covered region lifts only after `VIDEO_VOTE` clean judgements in a row of that region
// (SD-230). Slowness covers more, never shows more: unjudged regions are blurred or covered, what a window
// leaves unjudged for longer than `TIME_TO_COVER` is covered plainly, and a display that cannot be judged
// is covered whole.
//
// Nothing here stores a verdict, counts covers or sends anything. Frames stay in memory.
import CoreGraphics
import DetectorCore
import Foundation
import Preprocess
import RegionFinder

public final class DisplayPipeline {
    public private(set) var display: DisplayDescriptor
    let judger: Judging
    public var ignoredPIDs: Set<Int32>
    var bucket: TokenBucket

    /// A covered or blurred region waiting for its clean judgements. `rel` is relative to the target's
    /// origin (window or display), so a cover moves with its window.
    struct Held: Equatable {
        var target: JudgeTarget
        var rel: CGRect
        var whole: Bool
        var kind: CoverKind
        var clean: Int
        /// Where the cover last stood on screen (global points), for when its window is missing from the window list.
        var lastGlobal: CGRect? = nil
        /// Since when its window has been missing from the window list (a closed window, or a list read that left it out).
        var missingSince: TimeInterval? = nil
        /// Where and when its own judge call (step 3b) last found it flagged; judged there again once something changed,
        /// or after `RECHECK_FLAGGED_EVERY` in any case.
        var flaggedAt: CGRect? = nil
        var flaggedWhen: TimeInterval? = nil
        /// Made for entries left unjudged (`overload`, or the whole window after `TIME_TO_COVER`), not for a flag. Such a
        /// cover merged into one that already holds all of it changes nothing that was judged, so its clean count stands.
        var fromOverload = false
        /// For a cover made for entries left unjudged: the area of the call that left them (relative to the target's origin,
        /// as `rel`). Judged again by that same call (step 3b), the cover gets the entries that made it, the window's slices
        /// included, so its clean rounds come from the judgements the window's own calls make too. (Calls whose areas
        /// overlap are made as one over their bounding box: every pixel of each cover is still judged by it, with that box's
        /// entries.) With `SCROLLED_COVERS_COUNT_INSIDE`, a cover that moved with scrolled content, the part of one left
        /// behind, and a copy made where content went have the area the content moved in (`followMotion`); with the rules
        /// before, they have none. Nil once it was merged with another cover, its window changed size, or for any other
        /// cover: those are judged at their own size.
        var call: CGRect? = nil
        /// Made where a cover's content went when it did not simply move with it (`followMotion`): like a cover for entries
        /// left unjudged, it goes into a cover that already holds all of it, or stands on its own, never into the union of
        /// the two (which grew, frame by frame of scrolling, into a cover of the whole window).
        var fromMotion = false
        /// Ever found flagged (by its own call, a call it was shared into, or a flag cover merged into it). Such a cover is
        /// judged at its own size at every round, never only inside a larger cover's call (`countableInside`). With the rules
        /// before `SCROLLED_COVERS_COUNT_INSIDE`, a copy of scrolled content merged into a cover marked it so too.
        var everFlagged = false
        /// A copy of scrolled content merged into it (`followMotion`): its count started again, as it hides something new.
        /// Not a flag (`SCROLLED_COVERS_COUNT_INSIDE`; before it, such a merge marked the cover `everFlagged`).
        var scrolledInto = false
        /// The look (`runSerial`) in which its content last moved: it moved with scrolled content, was left behind by a
        /// cover that did, is where such content went, or had a copy of it merged in. It is not counted inside a larger call
        /// in that look (`SCROLLED_COVERS_COUNT_INSIDE`).
        var movedRun: Int? = nil
        /// Made only for entries left unjudged and never flagged: a larger cover of the same window that holds all of it
        /// may count it with its own call. A picture can flag only when looked at closely (a call its own size, where the
        /// whole pass is not shrunk as far): a cover ever flagged needs its own-size call every round. (The rules before
        /// `SCROLLED_COVERS_COUNT_INSIDE`; see `countableInsideScrolled`.)
        var countableInside: Bool { fromOverload && !everFlagged && !fromMotion }
        /// With `SCROLLED_COVERS_COUNT_INSIDE` (the founder's decision of 5 December 2026): a plain cover made where scrolled
        /// content went may be counted inside a larger call too, as a cover for entries left unjudged is, and so may one of
        /// those that a scrolled copy merged into, unless any picture ever flagged under it (or under a cover merged into
        /// it). It loses its own close-up check: what it hides is shown on the larger call's clean rounds.
        var countableInsideScrolled: Bool { !everFlagged && (fromOverload || (fromMotion && kind == .plain)) }
        /// Made for a flag. `covers(from:)` makes a flag's cover (a region, slice, whole-pass or whole-window cover, or a
        /// blur, for any reason but `overload`) with `everFlagged` false and neither `fromOverload` nor `fromMotion`: having
        /// neither mark is how such a cover is told from the others, which is why neither may be counted inside a larger
        /// call (`countableInside`, `countableInsideScrolled`), and why under `SCROLLED_COVERS_COUNT_INSIDE` a copy of one,
        /// or a cover merged with one on the same place, is marked `everFlagged`. `ScrolledCoversTests` pins it.
        var madeForAFlag: Bool { !(fromOverload || fromMotion) }
        /// The entries over it judged clean (freshly, or from the exact-match cache) since its last clean judgement: when
        /// every entry over it is in here, that is one more clean judgement of every pixel it hides, even if the budget
        /// spread the judging over several calls. Emptied by a flag, a change in its area, a move and each vote.
        var round: Set<EntryKey> = []
        /// Since when what it hides has not changed (set at the first look after it was made, and at every change under it):
        /// only a cover that holds still can lift, so only such a cover speeds the budget up (`settling`).
        var stillSince: TimeInterval? = nil
    }
    /// One entry of a judge call, by pass and rectangle (frame pixels).
    struct EntryKey: Hashable { var pass: JudgePass; var rect: PixelRect }
    var held: [Held] = []
    var pending: [CGRect] = []
    /// Parts of a full re-judge (`FULL_REJUDGE`) that a look had no time for, with nothing in them left unjudged and every
    /// pixel as in the last frame (a still screen, or a part of the screen that did not change while another did): judged
    /// at the next looks, and shown as judged before, unchanged, meanwhile (never blurred for want of time, so a still
    /// screen does not flicker at every full pass, and a page scrolling or a video playing does not hold up the rest).
    var dueAgain: [CGRect] = []
    /// Adds parts to judge again (`dueAgain`), leaving out any that one already there holds, and dropping any that a new
    /// one holds: the same parts came back at every look a window had no budget (with the clock ticking, 64 rectangles
    /// became 364 in 30 s, and each was split by window and compared pixel by pixel at every look).
    func addDue(_ rs: [CGRect]) {
        for r in rs where r.hasArea {
            if dueAgain.contains(where: { $0.insetBy(dx: -0.01, dy: -0.01).contains(r) }) { continue }
            dueAgain.removeAll { r.insetBy(dx: -0.01, dy: -0.01).contains($0) }
            dueAgain.append(r)
        }
    }
    /// Everything the last final plan drew: kept in every early plan of the next look, so an early plan only ever adds to
    /// what is on screen (the blurs over parts left for later, `pending`, and the reach ahead of covers moving with
    /// scrolled content included); only the final plan lifts anything.
    var lastDrawn: [CoverItem] = []
    /// Since when each window has had a part waiting on `dueAgain` (cleared once a call with budget judges it). Past
    /// `KEPT_WHILE_JUDGED_AGAIN`, what waits is covered until judged (`mayKeep`).
    var dueSince: [JudgeTarget: TimeInterval] = [:]
    /// The window list (on this display, front to back) at the last look: a look whose list differs (a window moved,
    /// opened, closed or came forward) may show what the last frame does not, so nothing in it waits as `dueAgain`.
    var lastWindows: [WindowInfo] = []
    var lastImage: RGBAImage?
    var lastMap: CaptureMap?
    var lastFullPass: TimeInterval?
    var lastBounds: [JudgeTarget: CGRect] = [:]
    var overloadSince: [JudgeTarget: TimeInterval] = [:]
    var hot: Set<JudgeTarget> = []
    /// How far each target's content has scrolled, in frame pixels: the slice grid moves with it.
    var contentOffset: [JudgeTarget: Translation] = [:]
    /// The last complete frame's row hashes per target, for finding motion (valid for the next frame only).
    var rowCache: [JudgeTarget: (serial: Int, area: PixelRect, rows: [UInt64?])] = [:]
    var frameSerial = 0
    /// When the reported changed areas were last checked against the pixels (`DIRTY_CHECK_EVERY`), and how often they
    /// were found wrong (a count only).
    var lastDirtyCheck: TimeInterval?
    /// The frame of the last check, and every changed area reported since (frame pixels). Holds one frame's pixels.
    var checkBase: (image: RGBAImage, map: CaptureMap, generation: Int)?
    var reportedSince: [PixelRect] = []
    public private(set) var dirtyMismatches = 0
    var lastFrameTime: TimeInterval?
    /// Cover first when judging a window's new pictures would end later than this after the frame arrived
    /// (`COVER_GOAL`; tests that run unoptimised builds raise it).
    public var coverGoalMs = Register.COVER_GOAL * 1000
    /// How long one `process` call may judge (`JUDGE_CALL_WALL`); what is left is blurred and judged next time. Tests
    /// that run unoptimised builds pass a longer limit when they make the pipeline.
    public var callWallMs: Double
    /// The monotonic clock (nanoseconds) that times each look against `callWallMs` and measures the stage timings. Tests
    /// pass a clock that only their fake judge moves, so what a look has time for never depends on how busy the machine is.
    var clock: () -> UInt64 = PipelineTimings.now
    func msSince(_ t: UInt64) -> Double { Double(clock() &- t) / 1_000_000 }
    /// About how long one model judgement takes here (fading average), to keep a call within `callWallMs`.
    var msPerJudgement = 5.0
    /// Adds one call to `msPerJudgement`: its time less what it cost whatever it judged (`FrameVerdict.overheadMs`: the
    /// finder and the exact keys over its area), per judgement. With that cost in, one call over a large area that made a
    /// few judgements (a background clean check over the whole display, say) made a judgement look five times dearer
    /// than it is for a minute after, and every call in that time was given a fifth of the judgements it had time for.
    func noteCallCost(_ callMs: Double, _ v: FrameVerdict) {
        guard v.judgements > 0 else { return }
        let each = max(0, callMs - v.overheadMs) / Double(v.judgements)
        msPerJudgement = max(0.01, 0.7 * msPerJudgement + 0.3 * each)
    }
    /// The covers' window level (`CoverLevel.canvas`). Another app's window at or above it that overlaps a cover would
    /// show over that cover: the display is then covered whole, under that window, until it goes. Nil turns this off.
    public var canvasLevel: Int? = CoverLevel.canvas
    /// How long a judging run takes (the recent longest, fading by a fifth a run): how far ahead a moving
    /// cover must reach.
    var runEstimateMs = 0.0
    /// Where the covers judged on their own (step 3b) take their turn from.
    var recheckTurn = 0
    /// The judgements a cover judged on its own gets even when the frame's time is used up.
    static let recheckFloor = 16
    /// A group of covers whose bounding box is at most this fraction of its call's area is judged over that box (step 3b).
    static let groupShrinksBelow: CGFloat = 16
    /// Frames in a row whose judging took longer than the goal.
    var overrunFrames = 0
    /// Runs so far, and the run in which each target last had judging time: targets with nothing new to judge (covers
    /// waiting to lift, work left over) take turns by it, so none waits for ever behind another.
    var runSerial = 0
    var served: [JudgeTarget: Int] = [:]
    /// The run in which each call judging covers again for the call that made them (step 3b) was last made.
    var originServed: [CallKey: Int] = [:]
    /// The calls step 3b made for groups of covers in the last look that had any: a group whose area shrank takes its
    /// saving and its place in line only from one of these, never from a call the parts made (a window's whole pass
    /// saving up would lose what it saved to the group each look, and never be judged).
    var prevOrigins: Set<CallKey> = []
    /// A judge call, by target and area (frame pixels).
    struct CallKey: Hashable { var target: JudgeTarget; var area: PixelRect }
    /// Calls that only judge again (nothing new in them) whose next entry costs more than they could be given (a long
    /// thin strip's whole pass, say): the budget is saved up for them, one at a time, in the order they started saving,
    /// and each is then judged whatever the call's time limit. While the first in line waits, a share of what comes in is
    /// set aside for it (`saverReserve`), which no other call can spend, so judging elsewhere (new pictures, a video)
    /// cannot keep it waiting for ever, and it never stops any other call from judging. Once there is enough, its cover is
    /// judged first among the covers judged on their own. Without this the cheaper calls spent the budget in every look,
    /// and that entry, and every cover over it, waited for ever (the virtual Mac's menu bar, and a long line of text on
    /// its desktop).
    struct Saving: Equatable { var cost: Int; var turn: Int; var since: TimeInterval }
    var saving: [CallKey: Saving] = [:]
    var savingTurns = 0
    /// The call saving up that is served next: the one that started first.
    var nextSaver: CallKey? { saving.min { $0.value.turn < $1.value.turn }?.key }
    /// Judgements set aside for the first call in line, and when it was last added to.
    var saverReserve = 0.0
    var reserveAt: TimeInterval?
    /// The share of what comes in that is set aside while a call waits first in line.
    static let saverShare = 0.25
    /// Covers of windows that left the list take turns when they starve (`GONE_WINDOW_COVERS_TAKE_TURNS`, step 3b). Judged
    /// each at every look with what the bucket held after every other call, they were given 0 or 1 judgement nearly every
    /// time (the eleventh live run: about 100 such calls a second for minutes, the bucket at 0 or 1, the covers still up
    /// after four minutes). Now one whose last call could afford no entry (judged none and left one unjudged) and completed
    /// nothing is left out (`goneIdle`) until something under it changes, a call judges an entry inside it (which the cache
    /// may now give its own call), or its turn comes: the cover whose turn it is (`goneTurn`, the one left out that was
    /// served longest ago) has a share of what comes in set aside for it (`goneReserve`, `goneShare` of it), and is judged
    /// once that and the bucket hold at least the entry its last call could not afford. The turn passes once its call completes an entry or could
    /// afford one, or after `goneTurnLongest`. Every other such cover is judged as before, except that once one such call in
    /// a look could afford no entry and completed nothing, no other is made in that look with less than the cheapest entry.
    var goneTurn: CallKey?
    var goneTurnSince: TimeInterval = 0
    var goneServed: [CallKey: Int] = [:]
    var goneReserve = 0.0
    static let goneTurnLongest: TimeInterval = 10
    /// The share of what comes in set aside for the gone window's cover whose turn it is.
    static let goneShare = saverShare
    /// The cost of the cheapest entry: one piece, judged by both family models.
    static let cheapestEntry = 2
    /// What a gone window's cover's last call could not afford when it judged nothing (`FrameVerdict.nextCost`): its turn
    /// waits for at least that much.
    var goneNeed: [CallKey: Int] = [:]
    /// Gone windows' covers whose last call could afford no entry and completed nothing, with since when the cover's content
    /// had held still and whether a call that made judgements since had an entry inside it: not judged again before their
    /// turn unless what is under them changed, or such an entry was judged (it may be in the cache now, for the cover's own
    /// call to find: a call given nothing still completes what the cache holds for it). One entry per cover, so nothing
    /// grows while they wait.
    var goneIdle: [CallKey: (still: TimeInterval?, judgedInside: Bool)] = [:]
    /// Marks every cover left out (`goneIdle`) that holds an entry of a call that made judgements.
    func noteFresh(_ map: CaptureMap, _ v: FrameVerdict) {
        guard goneTakeTurns, v.judgements > 0, goneIdle.values.contains(where: { !$0.judgedInside }) else { return }
        let entries = v.regions.filter { $0.reason != .overload }.map { map.toGlobal($0.rect) }
        for (k, m) in goneIdle where !m.judgedInside {
            let g = map.toGlobal(k.area).insetBy(dx: -map.pointsPerPixel, dy: -map.pointsPerPixel)
            if entries.contains(where: { g.contains($0) }) { goneIdle[k]?.judgedInside = true }
        }
    }
    /// The gone windows' covers in the last look (`GONE_WINDOW_COVERS_TAKE_TURNS`): counts only, for the lab event log.
    public struct GoneLook: Sendable, Equatable {
        /// Calls made for them, and of those, how many could afford no entry (judged none and left one unjudged).
        public var calls = 0, short = 0
        /// Covers not judged in this look: their last call completed nothing and nothing changed (or the turn's cover, not
        /// yet enough set aside for it).
        public var skipped = 0
        /// The budget given to the cover whose turn it is, if it was judged, and what its last call could not afford.
        public var turnBudget: Int? = nil, turnNeed: Int? = nil
    }
    public private(set) var lastGone = GoneLook()
    /// Held covers (by index) already judged in this run by their window's own call.
    var talliedThisRun: Set<Int> = []
    /// One call step 3b made in the last look: counts only, for the lab event log and the tests.
    public struct RecheckCall: Sendable, Equatable {
        public enum Kind: String, Sendable { case group, own, container }
        /// Why a cover was judged by a call of its own rather than with other covers.
        public enum Reason: String, Sendable {
            /// Made for a flag or ever found flagged, or made where moved content went: judged at its own size by a call of its
            /// own, every round.
            case flagged, moved
            /// Made by no call that can be made again (merged, moved with content, or a window that changed size).
            case noCall
            /// Not wholly inside its call's area where it stands now, not all on show as its window's, or its window gone.
            case outsideCall, notShownWhole, missing
            /// Its call's area is not on this frame.
            case noArea
        }
        public var kind: Kind
        public var budget: Int
        public var members: Int
        public var reason: Reason? = nil
        /// The call's area (frame pixels), its entries, those of them over any of the covers it was made for, and the
        /// judgements it made.
        public var area: PixelRect? = nil
        public var entries = 0, entriesOver = 0, spent = 0
        /// For a group call: of the entries over its largest cover, how many are in that cover's round after it, and
        /// whether its count rose.
        public var fill = 0, fillOf = 0, voted = false
        /// Judged no entry and left one unjudged: given less than the cheapest entry it had not yet (cache hits are free).
        public var short = false
        /// The call of the gone window's cover whose turn it is (`GONE_WINDOW_COVERS_TAKE_TURNS`).
        public var turn = false
    }
    public private(set) var lastRechecks: [RecheckCall] = []
    /// Pictures clearly clean so far are waiting for their remaining clean checks (`VerdictCache.CLEAN_CHECKS`, three), which
    /// the looks at a still screen give them in the background (step 3c), one a look, until they have them all or until
    /// `secondChecksUntil` at the latest. A picture that was ever borderline is marked (`CLEAN_STICKY`) and never waits.
    public private(set) var secondChecksDue = false
    /// When the looks stop waiting for second checks: `secondChecksFor` after the first look at a still screen. Any run on a
    /// frame with new pixels clears it, so only still time counts; looks (a full re-judge on a still screen included)
    /// never push it back, so the looks always come to an end.
    var secondChecksUntil: TimeInterval?
    /// How long, of still screen, second checks keep the looks going: on a slow Mac the budget's spare half may not reach
    /// them all, and a still screen must still come to rest. One not given its check by then gets it when it comes back.
    /// A working value, tied to `FULL_REJUDGE_SHOW_FIRST`.
    static let secondChecksFor: TimeInterval = Register.FULL_REJUDGE_SHOW_FIRST
    /// Whether step 3c runs. Off, a picture waiting for clean checks gets them only when it comes back (the lab
    /// bench measures both).
    public var backgroundSecondChecks = true
    /// How often a still screen is looked at (the app's `LookPace`): once a tick (`Register.TICK`) while work is left over
    /// (`hasLeftOverWork`) or a password prompt waits for its hole, and once every `EnergyMode.lookEvery` while only covers
    /// wait to lift. The app sets it from its energy mode; nil (tests and the harness, which pace their own looks) looks at
    /// every "nothing changed" frame. The capture sends such frames many times a second on some Macs (about 30 in the
    /// virtual Mac), and each was a look: the bucket was spent a few judgements at a time by looks that each paid for
    /// finding and hashing every cover's pictures again, so no cover was ever given enough to finish a round. A look at a
    /// still screen can only lift a cover or judge again a picture already shown clear, so looking at the app's pace
    /// covers longer, never shows anything sooner; a frame with new pixels is always judged at once.
    public var stillLookPace: (tick: TimeInterval, every: TimeInterval)?
    /// When the last look ran (a frame judged, with or without new pixels).
    var lastLookAt: TimeInterval?
    func stillLookDue(_ now: TimeInterval) -> Bool {
        guard let pace = stillLookPace, let last = lastLookAt else { return true }
        let every = looksEveryTick || promptLookDue ? pace.tick : pace.every
        // Half a tick early is still due: the app's own offers come on its tick, and the look starts a little after.
        return now - last >= every - pace.tick / 2
    }
    /// True once a frame of this display has been judged and drawn since it was last covered whole.
    public private(set) var judged = false
    /// Frames from streams older than this generation are never judged here: the display has changed since they
    /// were captured (raised by `cover(because:until:)`).
    public private(set) var requiredGeneration = 0
    /// The stream generation of the last frame judged. The first frame of another stream is judged whole: its changed
    /// areas say nothing about what this display showed before.
    var judgedGeneration: Int?
    public private(set) var lastPlan: CoverPlan
    /// Stage timings of the last `process` call (durations and counts only; nothing is written anywhere).
    public private(set) var lastTimings = PipelineTimings()
    /// The window that made the last plan whole (`windowAboveCovers`), for the lab event log: geometry and layer only.
    public private(set) var lastAbove: WindowInfo?
    /// Password prompts (`PasswordPrompt`) whose own pixels have been judged whole since they appeared, with nothing left
    /// unjudged: only these get their hole (`promptHoles`). A prompt that leaves the window list, or moves, is judged
    /// again before its hole opens again.
    var promptJudged: Set<JudgeTarget> = []
    /// The judgements a password prompt not yet judged is given even when the budget is spent, so its hole opens soon
    /// after it appears on a slow Mac too (the dialog holds one small icon and some text: a handful of entries).
    static let promptFloor = 16
    /// Blocks (global points) inside an open prompt hole whose pixels changed since the prompt was judged and are not
    /// judged yet: each is covered plainly, as the prompt's own cover, until a call judges it (cover first). A small change
    /// (typing, the caret) keeps the hole open this way and is judged within the normal budget.
    var promptCoverFirst: [JudgeTarget: [CGRect]] = [:]
    /// The pictures the finder saw in each prompt when it was last judged whole (global points; its icon). A change that
    /// reaches one, or that the finder could not be asked about, closes the whole hole until the prompt is judged again.
    var promptPictures: [JudgeTarget: [CGRect]] = [:]
    /// A change above this share of a prompt's visible area closes its whole hole (a new request in the same window).
    static let promptLargeChange: CGFloat = 0.25
    /// A prompt on screen whose hole is not open yet (dropped by a look with nothing to judge, or left unjudged): another
    /// look is wanted, so the prompt becomes usable without waiting for a pixel to change.
    var promptLookDue = false
    /// The changed blocks of each open prompt since it was last judged whole (global points): small changes add up, and
    /// once they pass `promptLargeChange` of it the whole hole closes, so a prompt replaced piece by piece is judged whole.
    var promptChangedSince: [JudgeTarget: [CGRect]] = [:]
    /// When each prompt last had the budget floor (`promptFloor`): at most once a second, so a prompt that can never be
    /// judged (a model fault every time) never takes judgements outside the budget for long.
    var promptFloorAt: [JudgeTarget: TimeInterval] = [:]
    /// What of each judged prompt showed (global points) when it was judged whole: its hole never reaches beyond it.
    var promptJudgedArea: [JudgeTarget: [CGRect]] = [:]
    /// The last plan before its prompt holes were made: when the window list changes without a new look (a prompt goes),
    /// the holes are made again from it, so a hole never outlives its prompt.
    var lastBase: CoverPlan?

    public init(display: DisplayDescriptor, judger: Judging, budgetShare: Double, ignoredPIDs: Set<Int32>,
                callWallMs: Double = Register.JUDGE_CALL_WALL * 1000) {
        self.display = display; self.judger = judger; self.ignoredPIDs = ignoredPIDs; self.callWallMs = callWallMs
        self.bucket = TokenBucket(rate: budgetShare)
        self.budgetShare = budgetShare
        // A display starts covered whole until its first judged frame.
        self.lastPlan = .covered(display, because: .notYetJudged)
    }

    public func setBudgetShare(_ rate: Double) { budgetShare = rate; bucket.rate = settling ? rate * Self.settlingBoost : rate }
    /// This display's share of the judging budget (`Register.JUDGEMENT_BUDGET`, shared between the judged displays).
    public private(set) var budgetShare: Double
    /// While covers are up or work is left over, the budget comes in this many times faster, so covers lift and work left
    /// over is judged sooner; a screen with nothing covered and nothing waiting costs exactly what it did. Lifting a cover
    /// takes four clean rounds, and an entry is remembered as clean only after three clean judgements: at launch the
    /// virtual Mac's desktop needed about three judgements of every one of its pictures, which the budget alone took
    /// minutes to pay for. A working value.
    public static let settlingBoost = 2.5
    /// The energy mode (the app sets it). Saving energy only ever covers longer: the faster budget while settling
    /// (`settlingBoost`) and the looks every tick while covers wait (`looksEveryTick`) are for `full` only.
    public var energyMode: EnergyMode = .full
    /// Covers that can lift waiting, or work left over: the budget comes in faster (`settlingBoost`), at full power only.
    /// - Covers count only if made for entries left unjudged or where moved content went, never found flagged (a cover
    ///   over a flagged picture, rechecked every `RECHECK_FLAGGED_EVERY`, is not settling; nor is a new flag cover before
    ///   its first re-check), and only once their content has held still for `settleStillFor`: content that keeps
    ///   changing (a video, an animation, a strip redrawn every second) cannot lift, and judging it faster would only
    ///   cost more for nothing.
    /// - Work left over (pictures not yet judged, parts judged before waiting to be judged again) counts only once the
    ///   screen has held still as long, and never what a model failed on (a faulting model would keep the faster pace for
    ///   ever). Under a strip of new content redrawn every second, the replay of the sixth live run judged at 50% of a
    ///   core with it counted at once, and about a quarter of a core this way, covering more than the strip's own 1%
    ///   (see `LiveReplayTests`): saving energy may cover more, never show sooner.
    /// It ends once nothing has made progress for `settleWithoutProgress` (no clean count rose, no waiting part was
    /// judged), and starts again with progress. A cover or the screen newly holding still starts it too, but only once
    /// until something makes progress (`stillArmAt`): content that changes every few seconds (a carousel) would otherwise
    /// keep it on with no cover ever lifting.
    var settling: Bool {
        guard !rulesBeforeRunSix && energyMode == .full, let since = settleCause else { return false }
        let armed = max(lastProgressAt, stillArmAt, mayArmOnStillness ? since : -.infinity)
        return paceNow - armed < Self.settleWithoutProgress
    }
    /// When what can speed the budget up now began to (covers that can lift holding still, or work left on a still
    /// screen), or nil when there is none.
    var settleCause: TimeInterval? {
        let still = paceNow - lastNewPixelsAt >= Self.settleStillFor
        // A cover a scrolled copy merged into does not count, as before `SCROLLED_COVERS_COUNT_INSIDE` (when it was marked
        // `everFlagged`). With the switch, more covers are marked `everFlagged` than before (a copy of a flag's cover, one
        // merged with a flag's cover on the same place, one under a flag found in the look its content moved or by a second
        // check): they do not count either, which only ever slows the budget down.
        let lifting = held.filter { h in
            !h.everFlagged && !h.scrolledInto && (h.fromOverload || h.fromMotion) && paceNow - (h.stillSince ?? paceNow) >= Self.settleStillFor
        }
        let work = still && (!dueAgain.isEmpty || pending.contains { r in !faultPending.contains(r) })
        guard !lifting.isEmpty || work else { return nil }
        let newestStill = lifting.compactMap { $0.stillSince.map { $0 + Self.settleStillFor } }.max() ?? -.infinity
        return max(newestStill, still ? lastNewPixelsAt + Self.settleStillFor : -.infinity)
    }
    /// The last time something newly holding still started the faster budget (for `settling`).
    var stillArmAt: TimeInterval = -.infinity
    /// Stillness may start the faster budget the first time, and again only after progress since it last did.
    var mayArmOnStillness: Bool { stillArmAt == -.infinity || lastProgressAt >= stillArmAt }
    /// How long the faster budget lasts without progress (seconds): a cover that can never finish a round (an entry
    /// dearer than any call) must not keep it for ever. A working value: a round of the virtual Mac's desktop at the
    /// faster pace took about 7 s.
    public static let settleWithoutProgress: TimeInterval = 10
    /// The last time a cover's clean count rose or a part waiting to be judged again was judged (for `settling`).
    var lastProgressAt: TimeInterval = -.infinity
    /// Pictures left over because a model failed on them (part of `pending`): they never speed the budget up.
    var faultPending: [CGRect] = []
    /// How long a cover's content (or, for pictures left over, the screen) must have held still before the budget speeds
    /// up for it (seconds). A working value: longer than the once-a-second redraws the virtual Mac showed.
    public static let settleStillFor: TimeInterval = 2
    /// The time of the last look, and of the last frame with new pixels (for `settling`).
    var paceNow: TimeInterval = 0
    var lastNewPixelsAt: TimeInterval = -.infinity
    /// Sets the budget's pace from what is held now (after refilling at the pace it had until now).
    func paceBudget(_ now: TimeInterval) {
        paceNow = now
        bucket.refill(now: now)
        let on = settling
        if on, mayArmOnStillness, let since = settleCause, since > stillArmAt { stillArmAt = since }
        bucket.rate = on ? budgetShare * Self.settlingBoost : budgetShare
    }
    /// Work that must not wait for the slower pace of looks: new pictures left over, parts of a full re-judge a look had
    /// no time for, and the background clean checks of pictures shown clear (a check that flags must cover as soon as on
    /// main). The app then looks every tick, not every `EnergyMode.lookEvery`.
    public var hasLeftOverWork: Bool { !pending.isEmpty || !dueAgain.isEmpty || secondChecksWanted }
    /// Looks come every tick (`Register.TICK`), not every `EnergyMode.lookEvery`: work left over, or, at full power, covers
    /// waiting to lift that were never found flagged. A look at a still screen with such covers judges them again within
    /// the budget (one call for all the covers a call made, step 3b), and the budget comes in faster meanwhile
    /// (`settlingBoost`): looked at once a second, a look could judge only what one look's time allows
    /// (`JUDGE_CALL_WALL`), and the covers took that much longer to lift. With nothing to lift and nothing left over (a
    /// flagged picture covered for good included), the pace is the energy mode's, as before.
    public var looksEveryTick: Bool { hasLeftOverWork || settling }

    /// What the pipeline holds now, in counts only (for the lab event log and tests; nothing about screen content).
    public struct Diagnostics: Sendable, Equatable {
        public var heldPlain = 0, heldBlur = 0, heldWhole = 0, heldWaiting = 0, pending = 0
        public var tokens = 0.0, msPerJudgement = 0.0, runEstimateMs = 0.0, overrunFrames = 0
        public var judged = false
    }
    /// True while something is still to be judged with nothing new on screen: covers waiting to lift, or entries left for
    /// a later call. The capture sends no frame while the screen is still, so the watcher then asks for a look at the last
    /// frame itself (an idle frame); without one a still screen would never settle.
    /// Pictures waiting for clean checks count as something left (step 3c), until they have had them all or until
    /// `secondChecksFor` has passed.
    public var needsAnotherLook: Bool {
        judged && (!(held.isEmpty && pending.isEmpty && dueAgain.isEmpty) || secondChecksWanted || promptLookDue)
    }
    var secondChecksWanted: Bool { secondChecksDue && backgroundSecondChecks }

    /// A judge call left pictures waiting for clean checks: the looks at a still screen give them the rest, for at most
    /// `secondChecksFor` of still screen (`secondChecksUntil`).
    func noteSecondChecks(_ v: FrameVerdict, now: TimeInterval) {
        guard v.secondChecksLeft > 0 else { return }
        secondChecksDue = true
    }

    /// Every held cover as "target rect whole/kind clean", for the lab tools (geometry and counts only).
    public var heldLines: [String] {
        held.map { h in
            let t: String
            switch h.target { case let .window(n, pid): t = "w\(n)/\(pid)"; case .surface: t = "surface" }
            let r = h.rel
            return String(format: "%@ %@ %.0f,%.0f,%.0f,%.0f clean=%d round=%d", t, h.whole ? "whole" : (h.kind == .plain ? "plain" : "blur"),
                          r.minX, r.minY, r.width, r.height, h.clean, h.round.count)
        }
    }
    public var diagnostics: Diagnostics {
        var d = Diagnostics()
        for h in held {
            if h.whole { d.heldWhole += 1 } else if case .plain = h.kind { d.heldPlain += 1 } else { d.heldBlur += 1 }
        }
        d.pending = pending.count; d.tokens = bucket.tokens; d.msPerJudgement = msPerJudgement
        d.runEstimateMs = runEstimateMs; d.overrunFrames = overrunFrames; d.judged = judged
        return d
    }

    /// Covers the whole display: it cannot be judged. It stays covered until a frame is judged again; with `until`,
    /// until a frame from a stream of at least that generation is judged (a display change).
    @discardableResult
    public func cover(because cause: FaultCause, until generation: Int? = nil) -> CoverPlan {
        if let g = generation { requiredGeneration = max(requiredGeneration, g) }
        judged = false
        // A display that cannot be judged has no hole: a prompt's own pixels could not be judged either.
        lastBase = nil
        lastPlan = .covered(display, because: cause)
        return lastPlan
    }

    /// Drops every cover and all memory of the screen (used when the owner pauses, in practice state only).
    public func reset() {
        held = []; pending = []; dueAgain = []; lastDrawn = []; dueSince = [:]; lastWindows = []; lastImage = nil; lastMap = nil; lastFullPass = nil; lastLookAt = nil
        saving = [:]; saverReserve = 0; reserveAt = nil; goneTurn = nil; goneServed = [:]; goneReserve = 0; goneNeed = [:]; goneIdle = [:]
        originServed = [:]; prevOrigins = []; lastNewPixelsAt = -.infinity; lastProgressAt = -.infinity; stillArmAt = -.infinity; faultPending = []
        lastBounds = [:]; overloadSince = [:]; hot = []; contentOffset = [:]; rowCache = [:]; lastFrameTime = nil
        judgedGeneration = nil; lastDirtyCheck = nil; checkBase = nil; reportedSince = []; secondChecksDue = false; secondChecksUntil = nil
        promptJudged = []; lastBase = nil; promptCoverFirst = [:]; promptPictures = [:]; promptLookDue = false
        promptChangedSince = [:]; promptFloorAt = [:]; promptJudgedArea = [:]
        cover(because: .notYetJudged)
    }

    /// Handles one frame and returns everything to draw on this display.
    ///
    /// `provisional`, when given, receives plans to draw at once, before judging ends: covers moved with
    /// content that scrolled; new pictures blurred first when judging them would take longer than
    /// `COVER_GOAL`; and a blur (a cover under Either) on any picture the fastest model flags, before the full
    /// rule decides. Every provisional plan holds every cover the last plan held (moved where its picture
    /// moved), plus every cover already decided in this frame, so drawing one never shows anything the last
    /// plan covered. The returned plan is the final one for this frame and replaces them: only the full rule
    /// lifts anything, and only by `VIDEO_VOTE`.
    ///
    /// `pointer` (global points), when known, puts the window under it, and the pictures nearest it, first.
    public func process(_ f: CapturedFrame, snapshot: WindowSnapshot, now: TimeInterval, date: Date = Date(),
                        pointer: CGPoint? = nil, provisional: ((CoverPlan) -> Void)? = nil) -> CoverPlan {
        // A frame captured before the last display change is never judged: the display stays as it was (covered).
        guard f.generation >= requiredGeneration else { return lastPlan }
        display = f.display
        // A window list that cannot be read is a fault, never an empty screen: no cover may be placed or lifted on it.
        // Every held cover is kept for when it can be read again.
        guard snapshot.readable else { return cover(because: .windowListUnreadable) }
        switch f.status {
        case .blank, .suspended, .stopped:
            return cover(because: .frameNotJudgeable)
        case .started:
            return judged ? refreshHoles(snapshot) : cover(because: .notYetJudged)
        case .idle:
            // Nothing changed. Keep judging regions waiting to lift, on the last frame's pixels (of this stream only).
            // Pictures waiting for clean checks get them meanwhile (step 3c). At most one such look a tick while work is
            // left over (a prompt waiting for its hole included), and one every `stillLookEvery` while only covers wait
            // (`stillLookDue`).
            guard judged, judgedGeneration == f.generation, let img = lastImage, let map = lastMap,
                  !(held.isEmpty && pending.isEmpty && dueAgain.isEmpty && !secondChecksWanted && !promptLookDue),
                  stillLookDue(now) else {
                return judged ? refreshHoles(snapshot) : lastPlan
            }
            return run(img, previous: nil, frameInterval: 0, map: map, dirty: [], snapshot: snapshot, now: now, date: date, pointer: pointer,
                       idle: true, provisional: provisional)
        case .complete:
            guard let img = f.image, let map = f.map, map.pixelWidth == img.width, map.pixelHeight == img.height, map.coversDisplay else {
                return cover(because: .badFrameMetadata)
            }
            // The first frame of another stream, or of another map (size, scale or place) on the same stream, is judged
            // whole, with no motion carried over: what changed cannot be read against the last frame.
            let sameStream = judgedGeneration == f.generation
            let sameMap = lastMap.map { $0 == map } == true
            let previous = sameStream && sameMap ? lastImage : nil
            var dirty = previous != nil ? f.dirty : nil
            // A frame that reports nothing changed is compared with the last judged frame here too. Where no pixel changed,
            // it is a "nothing changed" frame: what is held or waiting is judged again, as on an idle frame, and nothing
            // else is. Where pixels changed, those places are judged (everything, when the comparison cannot say).
            if f.dirty?.isEmpty == true, judged, let prev = previous {
                let found = DirtyRegions.changedBlocks(old: prev, new: img)
                if found == [] {
                    return process(CapturedFrame(display: f.display, status: .idle, image: nil, map: nil, dirty: [], time: f.time,
                                                 generation: f.generation, windows: f.windows),
                                   snapshot: snapshot, now: now, date: date, pointer: pointer, provisional: provisional)
                }
                dirty = found
            }
            // The reported changed areas are checked against the pixels now and then: this frame is compared with the frame
            // of the last check, outside every area reported since. A change anywhere else, in any frame between, means they
            // cannot be trusted, and the whole frame is judged.
            if let reported = dirty, let base = checkBase, base.map == map, base.generation == f.generation {
                reportedSince += reported
                if reportedSince.count > 256 { reportedSince = DirtyRegions.prepare(reportedSince, width: img.width, height: img.height) }
                if f.time - (lastDirtyCheck ?? -.infinity) >= Register.DIRTY_CHECK_EVERY {
                    if DirtyRegions.changedOutside(old: base.image, new: img, reported: reportedSince) { dirty = nil; dirtyMismatches += 1 }
                    checkBase = (img, map, f.generation); reportedSince = []; lastDirtyCheck = f.time
                }
            } else {
                // Judged whole (or the first frame of a stream or size): the next check starts from this frame.
                checkBase = (img, map, f.generation); reportedSince = []
                if lastDirtyCheck == nil { lastDirtyCheck = f.time }
            }
            let dt = lastFrameTime.map { f.time - $0 } ?? 0
            lastImage = img; lastMap = map; lastFrameTime = f.time
            judgedGeneration = f.generation
            frameSerial += 1
            return run(img, previous: previous, frameInterval: dt, map: map, dirty: dirty, snapshot: snapshot, now: now, date: date, pointer: pointer, provisional: provisional)
        }
    }

    func origin(of t: JudgeTarget, _ snapshot: WindowSnapshot) -> CGPoint {
        snapshot.bounds(of: t)?.origin ?? display.bounds.origin
    }

    func run(_ img: RGBAImage, previous: RGBAImage?, frameInterval: TimeInterval, map: CaptureMap, dirty: [PixelRect]?, snapshot: WindowSnapshot,
             now: TimeInterval, date: Date, pointer: CGPoint? = nil, idle: Bool = false, provisional: ((CoverPlan) -> Void)?) -> CoverPlan {
        var timing = PipelineTimings()
        let tRun = clock()
        lastLookAt = now
        defer {
            timing.totalMs = msSince(tRun); lastTimings = timing
            runEstimateMs = max(timing.totalMs, 0.8 * runEstimateMs)
            overrunFrames = timing.totalMs > coverGoalMs ? overrunFrames + 1 : 0
        }
        var tStage = tRun
        let d = display.bounds
        let visible = visibleByTarget(snapshot)
        // A cover whose window is missing from this list stays where it last stood (see `fullRect`).
        for i in held.indices {
            if present(held[i].target, snapshot) {
                held[i].missingSince = nil
            } else if held[i].missingSince == nil {
                // Clean judgements made while the window was there say nothing about its place now: they start again.
                held[i].missingSince = now
                held[i].clean = 0
                held[i].round = []
            }
        }
        runSerial += 1
        talliedThisRun = []
        lastRechecks = []
        paceBudget(now)
        // Only still time counts towards the second checks' bound: a frame with new pixels starts it again.
        if !idle { secondChecksUntil = nil; lastNewPixelsAt = now }
        // Windows that moved or changed size since the last snapshot.
        var moved: [(JudgeTarget, CGRect, CGRect)] = []
        for (t, old) in lastBounds { if let nb = snapshot.bounds(of: t), nb != old { moved.append((t, old, nb)) } }
        // What the frame itself shows changed (global points): nothing for a frame that says nothing changed, the whole
        // display when it cannot say. A full re-judge on the `FULL_REJUDGE` rhythm, or covers judged again, is no change:
        // nothing new is blurred first for them.
        // A change under a cover starts its count again: only clean judgements of what it hides now count, so four more
        // are needed, the first possibly in this very frame. (The count is not kept for content that keeps changing, a
        // playing video included: a cover over it lifts once it has been still for four clean judgements.) Elsewhere, an
        // entry judged before a change that touched it no longer counts towards any cover's next clean judgement.
        let changedAreas: [CGRect] = dirty.map { DirtyRegions.prepare($0, width: img.width, height: img.height).map(map.toGlobal) } ?? [d]
        // Under a cover, a new frame's pixels are compared with the last judged frame's wherever it stands, whatever the frame
        // reports (the reported areas can miss a change): pixels that differ are a change, and pixels that are the same
        // are none, even where a change is reported. With no last frame of this stream to compare, a reported change, or
        // a frame that cannot say what changed, counts as one. An entry is dropped from a round where a reported change
        // touches it and its pixels differ.
        func coverChanged(_ g: CGRect) -> Bool {
            if let prev = previous, let px = map.toPixels(g) { return DirtyRegions.differ(prev, img, px) }
            return changedAreas.contains { $0.intersects(g) }
        }
        func entryChanged(_ g: CGRect) -> Bool {
            guard changedAreas.contains(where: { $0.intersects(g) }) else { return false }
            guard let prev = previous, let px = map.toPixels(g) else { return true }
            return DirtyRegions.differ(prev, img, px)
        }
        // Only a frame with new pixels can change anything (a "nothing changed" frame is judged on the last frame's).
        let newPixels = previous != nil || !changedAreas.isEmpty
        for i in held.indices {
            if let m = moved.first(where: { $0.0 == held[i].target }) {
                held[i].round = []
                // A window that changed size laid its content out again: the call that made the cover no longer stands for
                // what it holds. It is judged at its own size from now on.
                if m.1.size != m.2.size { held[i].call = nil }
                // The window moved: what the cover hides now must be what it hid before, moved with it, or its count starts
                // again (a change under a cover during a move is a change like any other).
                guard newPixels else { continue }
                let h = held[i]
                let was = (h.whole ? m.1 : h.rel.offsetBy(dx: m.1.minX, dy: m.1.minY)).intersection(d)
                if let gNow = fullRect(h, snapshot, visible), let nowPx = map.toPixels(gNow), let wasPx = map.toPixels(was), let prev = previous,
                   nowPx.w == wasPx.w, nowPx.h == wasPx.h,
                   MotionFinder.matches(old: prev, new: img, r: nowPx, t: Translation(dx: nowPx.x - wasPx.x, dy: nowPx.y - wasPx.y)) {
                    continue
                }
                held[i].clean = 0; held[i].stillSince = now
                continue
            }
            if held[i].stillSince == nil { held[i].stillSince = now }
            guard newPixels else { continue }
            if let g = fullRect(held[i], snapshot, visible), coverChanged(g) {
                held[i].clean = 0; held[i].round = []; held[i].stillSince = now
            } else if !held[i].round.isEmpty {
                held[i].round = held[i].round.filter { e in !entryChanged(map.toGlobal(e.rect)) }
            }
        }

        // Password prompts on this display. One that appeared, left the list, moved or changed size is judged whole again
        // before its hole opens again: until then it is covered as before. Where only its pixels changed: a large change
        // (more than `promptLargeChange` of it, or one reaching a picture in it, its icon) closes the whole hole the same
        // way, so a new request in the same window is judged afresh; a small one (typing, the caret) keeps the hole, with a
        // plain cover over each changed block until that block is judged (`promptCoverFirst`).
        let prompts = promptCandidates(snapshot)
        let promptTargets = Set(prompts.map { JudgeTarget.window(number: $0.number, ownerPID: $0.ownerPID) })
        promptJudged = promptJudged.filter { t in promptTargets.contains(t) && !promptMoved(t, snapshot) && !promptGrew(t, snapshot) }
        promptJudgedArea = promptJudgedArea.filter { promptJudged.contains($0.key) }
        promptCoverFirst = promptCoverFirst.filter { promptJudged.contains($0.key) }
        promptPictures = promptPictures.filter { promptJudged.contains($0.key) }
        promptChangedSince = promptChangedSince.filter { promptJudged.contains($0.key) }
        promptFloorAt = promptFloorAt.filter { promptTargets.contains($0.key) }
        // Open prompts with a change big enough to hold a picture: judged over all of them, not over the changed blocks
        // alone, so the finder sees any picture whole.
        var promptWide: Set<JudgeTarget> = []
        if newPixels {
            for t in promptJudged {
                let vis = visible[t] ?? []
                guard let found = promptChanges(vis, previous: previous, img, map, changedAreas: changedAreas) else {
                    promptJudged.remove(t); promptCoverFirst[t] = nil; continue
                }
                let changed = found.blocks
                guard !changed.isEmpty else { continue }
                let visArea = vis.reduce(0) { $0 + $1.width * $1.height }
                // Changes since the last whole judgement, added up (each block once).
                var since = promptChangedSince[t] ?? []
                for c in changed where !since.contains(c) { since.append(c) }
                promptChangedSince[t] = since
                let area = since.reduce(0) { $0 + $1.width * $1.height }
                let reachesPicture = promptPictures[t].map { pics in changed.contains { c in pics.contains { $0.intersects(c) } } } ?? true
                if area > Self.promptLargeChange * visArea || reachesPicture {
                    promptJudged.remove(t); promptCoverFirst[t] = nil; promptChangedSince[t] = nil
                } else {
                    promptCoverFirst[t, default: []] += changed
                    if found.couldBePicture { promptWide.insert(t) }
                }
            }
        }
        let promptsDue = promptTargets.subtracting(promptJudged)
        /// Prompts whose call in this look faulted or left entries unjudged: retried by the normal path (`pending`), not
        /// by asking for extra looks.
        var promptFailed: Set<JudgeTarget> = []

        // 1. What to judge: the changed areas; regions waiting to lift; overflow from earlier calls;
        //    old and new places of moved windows; and a full pass on the `FULL_REJUDGE` rhythm.
        var areas: [CGRect]
        // What the frame itself reports as changed (global points), without the areas added for re-judging.
        var reported: [CGRect] = [d]
        let fullDue = lastFullPass.map { now - $0 >= Register.FULL_REJUDGE_SHOW_FIRST } ?? true
        if dirty == nil || fullDue || !judged {
            areas = [d]
            lastFullPass = now
        } else {
            areas = DirtyRegions.prepare(dirty!, width: img.width, height: img.height).map(map.toGlobal)
            reported = areas
            areas += pending + dueAgain
            // Covers waiting to lift are judged on their own (step 3b), over exactly what each hides, so the entries over
            // each stay the same from one call to the next and its clean judgements can be gathered over several calls.
            for (_, old, new) in moved { areas += [old.intersection(d), new.intersection(d)].filter(\.hasArea) }
            // A prompt not yet judged is judged whole, so its hole can open; its changed blocks waiting are judged too.
            for t in promptsDue { areas += visible[t] ?? [] }
            for (_, blocks) in promptCoverFirst { areas += blocks }
            for t in promptWide { areas += visible[t] ?? [] }
        }
        // What was left unjudged before this look (work left over, failures to judge again, a window turned hot).
        let pendingBefore = pending
        pending = []
        faultPending = []
        dueAgain = []

        // 2. Split by window: one judge call per window (C05-6). Hot windows first; then the window under the
        //    pointer and the ones nearest it; otherwise front to back (SD-120's order of work).
        var parts = snapshot.split(changed: areas, display: display, ignoring: ignoredPIDs)
        func pointerDistance(_ p: TargetArea) -> CGFloat {
            guard let q = pointer else { return 0 }
            return p.visible.map { r in hypot(max(0, max(r.minX - q.x, q.x - r.maxX)), max(0, max(r.minY - q.y, q.y - r.maxY))) }.min() ?? .infinity
        }
        let order = Dictionary(uniqueKeysWithValues: parts.enumerated().map { ($0.element.target, $0.offset) })
        /// The part of a target's changed area that the frame shows changed (empty when it is only judged again).
        func freshChange(_ p: TargetArea) -> [CGRect] {
            p.changed.flatMap { c in changedAreas.map { $0.intersection(c) } }.filter(\.hasArea)
        }
        let fresh = Set(parts.filter { !freshChange($0).isEmpty }.map(\.target))
        // Hot windows first; then what changed (the window under the pointer and the ones nearest it, else front to
        // back); then what is only judged again (covers waiting to lift, work left over), the one served longest ago first.
        parts.sort { a, b in
            // A password prompt waiting for its first judgement goes before everything.
            let pa = promptsDue.contains(a.target) || promptCoverFirst[a.target] != nil
            let pb = promptsDue.contains(b.target) || promptCoverFirst[b.target] != nil
            if pa != pb { return pa }
            let ha = hot.contains(a.target), hb = hot.contains(b.target)
            if ha != hb { return ha }
            let fa = fresh.contains(a.target), fb = fresh.contains(b.target)
            if fa != fb { return fa }
            if !fa {
                let sa = served[a.target] ?? -1, sb = served[b.target] ?? -1
                if sa != sb { return sa < sb }
            }
            let da = pointerDistance(a), db = pointerDistance(b)
            if da != db { return da < db }
            return order[a.target]! < order[b.target]!
        }
        // Work left unjudged by an earlier look (pictures it had no time or budget for, or a model failed on) is new content
        // still to be judged: a part holding some that has not been served for two looks goes right after the hot windows,
        // so a window whose content keeps changing (a video, typing) never keeps it waiting for ever.
        if judged {
            let waitingWork = parts.indices.filter { k in
                !hot.contains(parts[k].target) && !fresh.contains(parts[k].target)
                    && pendingBefore.contains { r in parts[k].changed.contains { $0.intersects(r) } }
                    && runSerial - (served[parts[k].target] ?? -1) > 2
            }
            let firstNotHot = parts.firstIndex { !hot.contains($0.target) && !promptsDue.contains($0.target) } ?? parts.count
            let promoted = waitingWork.map { parts[$0] }
            parts.removeAll { p in promoted.contains { $0.target == p.target } }
            parts.insert(contentsOf: promoted, at: min(firstNotHot, parts.count))
        }
        timing.changeMs = msSince(tStage)

        // 2a. A window moved: its covers are drawn at its new place (and its old one) now, before anything is judged.
        if judged, !moved.isEmpty, let provisional {
            provisional(guarded(CoverPlan(display: display, items: drawItems(snapshot, visible, map, moved: moved, lead: []) + lastDrawn), snapshot))
            timing.provisionalMs.append(msSince(tRun))
        }

        // 2b. Content that moved by a translation (scrolling): its covers move with it now, in this update,
        //     before the moved area is judged again. Each moved cover is also drawn reaching ahead along the
        //     motion, for this update, as far as the content will go before the next plan.
        var lead: [Held] = []
        if judged, let prev = previous, dirty != nil {
            tStage = clock()
            lead = followMotion(prev, img, parts: parts, map: map, snapshot: snapshot, frameInterval: frameInterval, reported: reported)
            timing.translateMs = msSince(tStage)
            if !lead.isEmpty, let provisional {
                provisional(guarded(CoverPlan(display: display, items: drawItems(snapshot, visible, map, moved: moved, lead: lead) + lastDrawn), snapshot))
                timing.provisionalMs.append(msSince(tRun))
            }
        }

        // 3. Judge and turn classes into covers.
        var newCovers: [Held] = []
        // Covers and blurs handed out early in this frame (cover first, fast flags): drawn in provisional plans
        // only. The final plan comes from the full rule alone.
        var early: [CoverItem] = []
        func publishEarly() {
            guard let provisional, judged else { return }
            provisional(guarded(CoverPlan(display: display, items: drawItems(snapshot, visible, map, moved: moved, lead: lead + newCovers) + early + lastDrawn), snapshot))
            timing.provisionalMs.append(msSince(tRun))
        }
        // A part a look may leave for the next looks (`dueAgain`) rather than blur: see the parts loop.
        // The window list compared is every window that can show anything here: not this app's own, and not the window
        // server's small overlays (the pointer, the recording indicator), which draw nothing of anyone's.
        let windowsHere = snapshot.windows.filter { $0.bounds.intersects(d) && !ignoredPIDs.contains($0.ownerPID) && !$0.systemOverlay }
        let sameWindows = windowsHere == lastWindows
        // A part whose every pixel is exactly as in the last frame judged: for that part, this frame is a "nothing changed"
        // frame, whatever changes elsewhere (a page scrolling, a video playing in another part of the screen). On a frame
        // that says nothing changed, every part is.
        func unchanged(_ p: TargetArea) -> Bool {
            if idle { return true }
            guard let prev = previous else { return false }
            return p.changed.allSatisfy { r in map.toPixels(r).map { !DirtyRegions.differ(prev, img, $0) } ?? false }
        }
        /// How long what was judged and shown before may wait as it was to be judged again (`KEPT_WHILE_JUDGED_AGAIN`).
        let keptFor = rulesBeforeRunSix ? Register.JUDGING_STALL : Register.KEPT_WHILE_JUDGED_AGAIN
        func onlyDue(_ p: TargetArea) -> Bool {
            let known: Bool
            if case .surface = p.target { known = true } else { known = lastBounds[p.target] != nil }
            return judged && sameWindows && known && !moved.contains(where: { $0.0 == p.target }) && !hot.contains(p.target)
                && !fresh.contains(p.target) && !pendingBefore.contains { r in p.changed.contains { $0.intersects(r) } }
                && unchanged(p) && now - (dueSince[p.target] ?? now) < keptFor
        }
        // What an entry left unjudged must cover (`mustCover`), block by block (`DirtyRegions.block` frame pixels): every
        // block that could show anything not judged before. Only a block that the last final plan showed in sight (no cover,
        // no blur of anything drawn there, nothing held over it, nothing left over for later in it), whose every byte is the
        // same as in the last frame judged (compared here, whatever the frame reports), that no reported change touches,
        // and that no change in the window list touches (a window that opened, closed, moved, changed or came forward) shows
        // exactly what was judged and shown before: an entry left unjudged there is judged again at a later look
        // (`dueAgain`) and shown as it was meanwhile, as a still look's parts are. Every other block it holds is covered.
        let canKeep = leavesShownWhenOutOfTime && judged && lastPlan.wholeDisplay == nil && (previous != nil || idle)
        let neverKept: [CGRect] = canKeep
            ? changedAreas + pendingBefore + lastDrawn.map(\.rect) + promptCoverFirst.values.flatMap { $0 }
                + held.flatMap { h in [fullRect(h, snapshot, visible), h.lastGlobal].compactMap { $0 } }
                + Self.windowListChanges(windowsHere, before: lastWindows)
            : []
        // Covers held now (where they stand). A block wholly under one is hidden already, and stays hidden until that cover
        // has had its own clean rounds of what it hides now (a change under it starts its count again): an entry left
        // unjudged adds no cover there. Without this, the pieces an entry must cover took in every cover beside them and
        // were drawn as one cover far larger than what changed.
        // Only region covers: they are drawn over all of their rectangle. A whole-window cover is not drawn over its window's
        // control band (`WayOut.controlBand`), so what it holds there is in sight, and an entry left unjudged there is covered.
        let heldNow: [CGRect] = canKeep ? held.filter { !$0.whole }.compactMap { fullRect($0, snapshot, visible) } : []
        func hidden(_ px: PixelRect) -> Bool {
            let g = map.toGlobal(px).insetBy(dx: 0.25, dy: 0.25)
            return heldNow.contains { $0.contains(g) }
        }
        let blockSide = DirtyRegions.block
        let blockCols = (img.width + blockSide - 1) / blockSide
        var blockKept: [Int: Bool] = [:]
        /// Whether `px` (one block, or the part of one inside an entry) shows exactly what was judged and shown before.
        func keepsPixels(_ px: PixelRect) -> Bool {
            let g = map.toGlobal(px)
            var ok = canKeep && !neverKept.contains { $0.intersection(g).hasArea }
            if ok && !idle { ok = previous.map { !DirtyRegions.differ($0, img, px) } ?? false }
            return ok
        }
        func keeps(_ bx: Int, _ by: Int, within c: PixelRect) -> Bool {
            let block = PixelRect(x: bx * blockSide, y: by * blockSide, w: min(blockSide, img.width - bx * blockSide), h: min(blockSide, img.height - by * blockSide))
            // Part of a block, at an entry's edge: that part alone is looked at (the rest of the block is not the entry's).
            if let part = block.intersection(c), part != block { return keepsPixels(part) }
            let k = by * blockCols + bx
            if let s = blockKept[k] { return s }
            let ok = keepsPixels(block)
            blockKept[k] = ok
            return ok
        }
        /// The parts of `r` (frame pixels) that an entry left unjudged over it must cover: all of it, unless some of its
        /// blocks show exactly what was judged and shown before (see above).
        func mustCover(_ r: PixelRect) -> [PixelRect] {
            guard canKeep, let c = r.clamped(width: img.width, height: img.height), c.w > 0, c.h > 0 else { return [r] }
            var out: [PixelRect] = []
            var keptAny = false
            for by in (c.y / blockSide)...((c.maxY - 1) / blockSide) {
                for bx in (c.x / blockSide)...((c.maxX - 1) / blockSide) {
                    if keeps(bx, by, within: c) { keptAny = true; continue }
                    if let piece = PixelRect(x: bx * blockSide, y: by * blockSide, w: blockSide, h: blockSide).intersection(c), !hidden(piece) { out.append(piece) }
                }
            }
            // Nothing of it is in sight as judged before: it is left unjudged as before (covered where it is not hidden
            // already, and judged again as work left over), not judged again later in place of a cover that hides nothing.
            if !keptAny { return [r] }
            if out.isEmpty { return [] }
            let merged = Self.coalesce(out)
            // The whole of it, when that is what is left (or the clamping lost something): never less than what it must cover.
            return merged
        }
        /// Whether a call's entries left unjudged may leave what was judged and shown before as it was (above): never for a
        /// window that is hot or turned hot, a password prompt, or a call with a model failure (a fault covers more), and
        /// for at most `KEPT_WHILE_JUDGED_AGAIN` (30 s, one full re-judge cycle) while it waits: after that the whole entry is
        /// covered until judged. (5 s until the sixth live run: there the time-out grew the cover from what was unjudged to
        /// the bounding box of two changes far apart, 72% of the display for ten minutes after 14 changed blocks, because
        /// the budget stayed short.) Everything new, changed or never shown is covered as before, at once. A prompt
        /// changed by more than `promptLargeChange` is covered whole until judged again whole (`promptJudged`): left to the
        /// rule here, only its changed blocks were covered and the rest of it stayed in sight. A window that moved needs no
        /// rule of its own: a window that moved, opened or closed has its old and new bounds in `windowListChanges`, so
        /// nothing in it is left as it was.
        func mayKeep(_ t: JudgeTarget, _ v: FrameVerdict? = nil) -> Bool {
            canKeep && (v?.modelFaults ?? 0) == 0 && !(v?.hot ?? false) && !hot.contains(t) && !promptTargets.contains(t)
                && now - (dueSince[t] ?? now) < keptFor
        }
        /// Splits a call's verdict: the entries it left unjudged are cut to what they must cover (`mustCover`); each one cut
        /// (in part or whole) is judged again at a later look, over its whole rectangle (`dueAgain`), so the same entry comes
        /// back. Returns the verdict to cover from and the rectangles to judge again (global points).
        func keepJudged(_ v: FrameVerdict, _ t: JudgeTarget) -> (FrameVerdict, [CGRect]) {
            guard v.overloaded > 0, mayKeep(t, v), v.regions.contains(where: { $0.reason == .overload }) else { return (v, []) }
            var regions: [RegionVerdict] = [], again: [CGRect] = [], left = 0
            for e in v.regions {
                guard e.reason == .overload else { regions.append(e); continue }
                let pieces = mustCover(e.rect)
                if pieces == [e.rect] { regions.append(e); left += 1; continue }
                again.append(map.toGlobal(e.rect))
                for r in pieces { var piece = e; piece.rect = r; regions.append(piece); left += 1 }
            }
            var out = v
            out.regions = regions
            out.overloaded = left
            return (out, again)
        }
        // Cover first, for the whole frame, on pictures only. When recent frames took longer than the goal, a large changed
        // part (a quarter of the display or more, where the picture finder itself takes a while) is blurred whole at once,
        // and only until the finder has looked at it: then only the pictures it found stay blurred, until judged, and text
        // and other areas without pictures are sharp again. When judging has overrun the goal `OVERRUN_FRAMES` frames in a
        // row, the pictures in every changed part are found and blurred before any judging. (Each judge call's own cover
        // first still blurs its pictures when it runs.)
        if judged, provisional != nil {
            // Only what the frame shows changed: covers judged again and full re-judges blur nothing first.
            func px(_ p: TargetArea) -> PixelRect? {
                guard let changedBox = freshChange(p).boundingBox, let visBox = p.visible.boundingBox else { return nil }
                return map.toPixels(changedBox.intersection(visBox))
            }
            /// What the frame shows changed in a part, rectangle by rectangle (frame pixels). The bounding box of two changes
            /// far apart (a window's title and its Dock icon) was most of the display, and all of it was blurred at once
            /// though only its 14 blocks had changed; the rest was judged and shown before, and stays as it was (an early
            /// plan keeps everything the last plan drew).
            func changedPx(_ p: TargetArea) -> [PixelRect] {
                guard let visBox = p.visible.boundingBox else { return [] }
                if rulesBeforeRunSix { return px(p).map { [$0] } ?? [] }
                return freshChange(p).compactMap { map.toPixels($0.intersection(visBox)) }
            }
            func blurItems(_ r: PixelRect, _ vis: [CGRect], _ t: JudgeTarget) -> [CoverItem] {
                let kind: CoverKind = ContainBlur.make(img, r).map { .blur($0) } ?? .plain
                return vis.clipped(to: map.toGlobal(r)).map { CoverItem(rect: CoordinateSpace.snapOutward($0, pointsPerPixel: map.pointsPerPixel), kind: kind, source: t) }
            }
            let quarter = img.width * img.height / 4
            // Large by the bounding box of what changed, as before: two changes far apart still get blurred at once (the
            // picture finder takes as long over the box). Only the changed rectangles are blurred.
            let large = runEstimateMs > coverGoalMs ? parts.filter { (px($0)?.area ?? 0) >= quarter } : []
            if !large.isEmpty { timing.blurAtOnceFirings += 1 }
            let look = overrunFrames >= Register.OVERRUN_FRAMES ? parts : large
            if !large.isEmpty {
                early = large.flatMap { p in changedPx(p).flatMap { blurItems($0, p.visible, p.target) } }
                timing.blurredAtOnce += large.count
                publishEarly()
            }
            if !look.isEmpty {
                var found: [CoverItem] = [], unknown: [CoverItem] = []
                for p in look {
                    guard let a = px(p) else { continue }
                    if let pics = judger.pictureRegions(img, within: a) {
                        // Not the pictures that show exactly what was judged and shown before (`mustCover`): the bounding
                        // box of two changes far apart (a window opening, the Dock's icons) held 48 of them.
                        let keep = mayKeep(p.target)
                        for r in pics where !keep || !mustCover(r).isEmpty { found += blurItems(r, p.visible, p.target) }
                    } else if large.contains(where: { $0.target == p.target }) {
                        // This judge cannot say where its pictures are: what changed stays blurred.
                        unknown += changedPx(p).flatMap { blurItems($0, p.visible, p.target) }
                    }
                }
                timing.blurredAtOnce += found.count
                early = found + unknown
                publishEarly()
            }
        }
        // Parts this call had no time for: blurred in this plan, and judged in the next call.
        var leftOver: [CoverItem] = []
        // The calls that only judge again made in this look: a saving lasts while its call is made, or, for the first in line,
        // while its cover is held, so a saving never waits for a call that no longer comes.
        var savingUsed: Set<CallKey> = []
        // The first in line, once served in this look.
        var saverServed: CallKey?
        // A share of what came in since the last look is set aside for the first in line. One that has waited longer than
        // that share could take to reach its cost, and `FULL_REJUDGE` more, goes to the back of the line (its call may not
        // have come round), so none holds the share for ever. With no call saving up, what was set aside goes back.
        bucket.refill(now: now)
        // The share set aside for the gone window's cover whose turn it is (`GONE_WINDOW_COVERS_TAKE_TURNS`), while one
        // holds the turn: never more than what its turn waits for, or two calls' floor; with none, it goes back.
        if judged, goneTakeTurns, goneTurn != nil, held.contains(where: { $0.missingSince != nil }) {
            let cap = Double(max(2 * Self.recheckFloor, goneTurn.flatMap { goneNeed[$0] } ?? 0))
            if goneReserve > cap { bucket.give(goneReserve - cap); goneReserve = cap }
            let dt = reserveAt.map { max(0, now - $0) } ?? 0
            goneReserve += bucket.take(min(dt * bucket.rate * Self.goneShare, cap - goneReserve))
        } else {
            bucket.give(goneReserve); goneReserve = 0
        }
        if judged, let first = nextSaver, let s = saving[first] {
            if now - s.since > Double(s.cost) / max(bucket.rate * Self.saverShare, 0.001) + Register.FULL_REJUDGE_SHOW_FIRST {
                saving[first] = Saving(cost: s.cost, turn: savingTurns, since: now); savingTurns += 1
            }
            let cost = Double(saving[nextSaver!]!.cost)
            if saverReserve > cost { bucket.give(saverReserve - cost); saverReserve = cost }
            let dt = reserveAt.map { max(0, now - $0) } ?? 0
            saverReserve += bucket.take(min(dt * bucket.rate * Self.saverShare, cost - saverReserve))
        } else {
            bucket.give(saverReserve); saverReserve = 0
        }
        reserveAt = now
        /// True when the first in line can be served now, from what was set aside and the bucket.
        func saverReady(_ key: CallKey) -> Bool {
            guard key == nextSaver, saverServed == nil, let s = saving[key] else { return false }
            return bucket.available + Int(saverReserve) >= s.cost
        }
        /// The budget for a call that only judges again: for the first in line, once there is enough, what it is saving up
        /// for (from what was set aside first); otherwise `normal`. No call is ever held back for another.
        func againBudget(_ key: CallKey, normal: Int) -> Int {
            savingUsed.insert(key)
            // Never more than half of `JUDGING_STALL` on one entry: on a Mac that slow it is left. Its covers stay, and what
            // waits on it as judged before is covered once it has waited `KEPT_WHILE_JUDGED_AGAIN` (`mayKeep`).
            if let s = saving[key], Double(s.cost) * msPerJudgement > Register.JUDGING_STALL * 500 { saving[key] = nil }
            guard saverReady(key), let s = saving[key] else { return normal }
            bucket.give(saverReserve); saverReserve = 0
            saverServed = key
            return max(normal, s.cost)
        }
        func afterAgain(_ key: CallKey, given: Int, _ v: FrameVerdict) {
            // Saving up and not served in this call: it keeps its place in line.
            if saving[key] != nil, saverServed != key { return }
            if v.nextCost > given {
                // Newly short, or served and still short (cheaper entries came first in the call): to the back of the line.
                saving[key] = Saving(cost: min(v.nextCost, Register.DETECTOR_CALL_CAP), turn: savingTurns, since: now)
                savingTurns += 1
            } else {
                saving[key] = nil
            }
        }
        // The first frame after the display was covered whole is judged within one call's worth in all.
        let firstFrame = !judged
        var firstLeft = Register.DETECTOR_CALL_CAP
        // A fifth of the time is kept for covers judged on their own (step 3b), when there are any.
        let partsWallMs = held.isEmpty ? callWallMs : 0.8 * callWallMs
        for p in parts {
            guard let changedBox = p.changed.boundingBox, let visBox = p.visible.boundingBox,
                  let area = map.toPixels(changedBox.intersection(visBox)) else { continue }
            let spentMs = msSince(tRun)
            if spentMs >= partsWallMs {
                // A part only due to be judged again (the `FULL_REJUDGE` rhythm), with nothing in it left unjudged and every
                // pixel as in the last frame, shows what was judged before, unchanged, until its turn: it is not blurred for
                // want of time. Anything left unjudged before, anything new, any
                // pixel not as in the last frame (reported or not), a window that is hot, and every part of a look whose
                // window list changed (a window moved, opened, closed or came forward) are blurred.
                if onlyDue(p) {
                    addDue(p.changed); if dueSince[p.target] == nil { dueSince[p.target] = now }
                    timing.leftForLater += 1; continue
                }
                // Otherwise only what could show anything not judged before is blurred (`mustCover`): a window the size of
                // the display (the Dock's) with one small change in it, on a look with no time left for it, is blurred over
                // that change, not over the whole display. The rest of the part waits, shown as it was, and the whole part
                // is judged at the next looks.
                var blurred = p.changed
                if mayKeep(p.target) {
                    blurred = p.changed.flatMap { r -> [CGRect] in
                        guard let px = map.toPixels(r) else { return [r] }
                        let pieces = mustCover(px)
                        return pieces == [px] ? [r] : pieces.map(map.toGlobal).clipped(to: r)
                    }
                    if blurred != p.changed {
                        // What is blurred is work left over (`pending`); the rest of the part waits to be judged again.
                        addDue(blurred.reduce(p.changed) { $0.subtracting($1) })
                        if dueSince[p.target] == nil { dueSince[p.target] = now }
                    }
                }
                pending += blurred
                leftOver += blurred.compactMap { r in
                    map.toPixels(r).map { px in
                        CoverItem(rect: CoordinateSpace.snapOutward(r, pointsPerPixel: map.pointsPerPixel),
                                  kind: ContainBlur.make(img, px).map { .blur($0) } ?? .plain, source: p.target)
                    }
                }
                timing.leftForLater += 1
                continue
            }
            bucket.refill(now: now)
            // The first judgement after the display was covered whole is not limited by the budget (SD-120), but by one
            // call's worth over the whole frame; every call is kept within the time left.
            var budget = firstFrame ? firstLeft : min(bucket.available, Register.DETECTOR_CALL_CAP)
            budget = min(budget, Int(min(Double(Register.DETECTOR_CALL_CAP), max(0, (partsWallMs - spentMs) / msPerJudgement))))
            let callKey = CallKey(target: p.target, area: area)
            let again = judged && !fresh.contains(p.target)
            if again { budget = againBudget(callKey, normal: budget) }
            let promptDue = promptsDue.contains(p.target)
            // The floor, at most once a second for each prompt; otherwise the prompt is judged within the budget like
            // any window (it still goes first).
            if promptDue, now - (promptFloorAt[p.target] ?? -.infinity) >= 1 {
                promptFloorAt[p.target] = now
                budget = max(budget, min(Self.promptFloor, Register.DETECTOR_CALL_CAP))
            }
            let focus = pointer.flatMap { q in map.toPixels(CGRect(x: q.x - 1, y: q.y - 1, width: 2, height: 2)) }
            let ctx = JudgeContext(windowID: p.target.contextID, startsCovered: false, display: .trusted, isVideo: false, now: date,
                                   sliceAnchor: sliceAnchor(p.target, snapshot, map), focus: focus)
            let vis = p.visible
            let partIsFresh = fresh.contains(p.target)
            func item(_ r: PixelRect, _ kind: CoverKind) -> [CoverItem] {
                vis.clipped(to: map.toGlobal(r)).map { CoverItem(rect: CoordinateSpace.snapOutward($0, pointsPerPixel: map.pointsPerPixel), kind: kind, source: p.target) }
            }
            func blur(_ r: PixelRect) -> CoverKind { ContainBlur.make(img, r).map { .blur($0) } ?? .plain }
            let progress: ((JudgeProgress) -> Void)? = provisional == nil || !judged ? nil : { event in
                switch event {
                case let .found(pending, coveredByCache, estimatedMs):
                    // A cached cover is shown at once if it is not on screen already (a flagged picture seen
                    // before, back in view). Cover first: if judging the new pictures would overrun the goal,
                    // blur them until judged.
                    let shown = (self.held + lead + newCovers).filter { $0.target == p.target }.compactMap { self.fullRect($0, snapshot, visible) }
                    var added = coveredByCache.filter { r in
                        let gr = map.toGlobal(r).insetBy(dx: map.pointsPerPixel, dy: map.pointsPerPixel)
                        return !shown.contains { $0.contains(gr) }
                    }.flatMap { item($0, .plain) }
                    let spent = self.msSince(tRun)
                    // Cover first is for new pictures: a part only judged again has nothing new to blur first.
                    // Pictures that show exactly what was judged and shown before (`mustCover`) are not new: not blurred
                    // first either.
                    let new = mayKeep(p.target) ? pending.filter { !mustCover($0).isEmpty } : pending
                    if !new.isEmpty && partIsFresh && spent + estimatedMs > self.coverGoalMs {
                        added += new.flatMap { item($0, blur($0)) }
                        timing.coveredFirst += new.count
                    }
                    if !added.isEmpty { early += added; publishEarly() }
                case let .fastFlag(rv):
                    early += item(rv.rect, rv.display == .cover ? .plain : blur(rv.rect))
                    timing.fastFlags += 1
                    publishEarly()
                }
            }
            tStage = clock()
            let v = judger.judgeArea(img, context: ctx, within: area, budget: budget, progress: progress)
            let callMs = msSince(tStage)
            timing.judgeMs += callMs
            noteFresh(map, v)
            if again { afterAgain(callKey, given: budget, v) }
            // What the call left unjudged covers only what could show anything not judged before (`keepJudged`); the
            // entries it left over what was judged and shown before are judged again at the next looks, as they were.
            let (vCover, judgeAgain) = keepJudged(v, p.target)
            if !judgeAgain.isEmpty {
                addDue(judgeAgain.clipped(to: visBox))
                if dueSince[p.target] == nil { dueSince[p.target] = now }
            }
            // A part is judged again only by a call with budget. One given none (the bucket was empty), unchanged, waits
            // on `dueAgain`, shown as judged before, while that may be (`onlyDue`); past it, it is blurred until a call with
            // budget judges it (its wait is not forgotten, so the next look without budget blurs it again, never shows it).
            if budget == 0 && dueSince[p.target] == nil && onlyDue(p) {
                addDue(p.changed); dueSince[p.target] = now
            } else if dueSince[p.target] != nil {
                if budget > 0 {
                    // Judged with budget: it waits no longer, unless this call left some of it to judge again, or a model
                    // failed in it (faults cover more: its wait goes on, and it is covered at the limit). A call that left
                    // entries unjudged still ends it: those entries were covered where they are, and what is covered
                    // stays covered until judged (`neverKept`), so nothing is in sight longer; a video's new frame, left
                    // unjudged in every call, would otherwise cover its whole window after `KEPT_WHILE_JUDGED_AGAIN`.
                    // Only a call that judged everything counts as progress (`settling`).
                    if judgeAgain.isEmpty && v.modelFaults == 0 {
                        dueSince[p.target] = nil
                        if v.overloaded == 0 { lastProgressAt = now }
                    }
                } else if onlyDue(p) {
                    addDue(p.changed)
                } else {
                    pending += p.changed
                    leftOver += p.changed.compactMap { r in
                        map.toPixels(r).map { px in
                            CoverItem(rect: CoordinateSpace.snapOutward(r, pointsPerPixel: map.pointsPerPixel),
                                      kind: ContainBlur.make(img, px).map { .blur($0) } ?? .plain, source: p.target)
                        }
                    }
                }
            }
            if budget > 0 && (v.judgements > 0 || v.overloaded == 0) { served[p.target] = runSerial }
            // A prompt's hole opens once a call has judged all of it with nothing left unjudged.
            let callBox = changedBox.intersection(visBox).insetBy(dx: -0.5, dy: -0.5)
            if promptTargets.contains(p.target), v.overloaded > 0 || v.modelFaults > 0 { promptFailed.insert(p.target) }
            if promptDue, budget > 0, v.overloaded == 0, v.modelFaults == 0, callBox.contains(visBox) {
                promptJudged.insert(p.target)
                promptJudgedArea[p.target] = (promptOpenRects(p.target, snapshot)?.rects ?? []).clipped(to: callBox)
                promptChangedSince[p.target] = nil
                // Its pictures (the icon), for telling a small change from one that reaches them.
                promptPictures[p.target] = judger.pictureRegions(img, within: area).map { $0.map(map.toGlobal) }
            }
            // Changed blocks of an open prompt that this call judged, with nothing left unjudged, lose their cover.
            if let blocks = promptCoverFirst[p.target], budget > 0, v.overloaded == 0, v.modelFaults == 0 {
                let left = blocks.filter { !callBox.contains($0) }
                promptCoverFirst[p.target] = left.isEmpty ? nil : left
            }
            noteCallCost(callMs, v)
            if firstFrame { firstLeft = max(0, firstLeft - v.judgements) }
            timing.calls += 1
            timing.judgements += v.judgements
            timing.overloaded += v.overloaded
            timing.modelFaults += v.modelFaults
            noteSecondChecks(v, now: now)
            tStage = clock()
            defer { timing.planMs += msSince(tStage) }
            if judged { bucket.spend(v.judgements) }
            let wasHot = hot.contains(p.target)
            if v.hot { hot.insert(p.target) } else { hot.remove(p.target) }
            // A window that has just turned hot is judged again wherever it shows, so pictures judged before it turned
            // hot are held to the hot rule too.
            if v.hot && !wasHot { pending += p.visible }

            let o = origin(of: p.target, snapshot)
            share(v, target: p.target, map: map)
            countCleanJudgements(p.target, judgedArea: map.toGlobal(area).intersection(visBox), verdict: v, map: map, img: img, snapshot, visible)
            newCovers += covers(from: vCover, target: p.target, origin: o, img: img, map: map,
                                callArea: map.toGlobal(area), visibleBox: visBox)

            // Slowness covers more (step 2): see `slownessCovers`. The clock runs on every entry left unjudged, those left
            // as they were included, so nothing new waits longer for its plain cover.
            if v.overloaded > 0 {
                let since = overloadSince[p.target] ?? now
                overloadSince[p.target] = since
                if now - since >= Register.TIME_TO_COVER {
                    newCovers += slownessCovers(vCover, target: p.target, origin: o, map: map, callArea: map.toGlobal(area))
                }
                // What is left for later is what this call left unjudged: each entry it did not reach, where it stands
                // (`leftUnjudged`). Every other entry of the call was judged, served from the clean cache or shown as
                // judged before on the same pixels; every entry left unjudged is held covered (or blurred) where it
                // stands until it has its own clean rounds (`covers(from:)`).
                if vCover.overloaded > 0 || judgeAgain.isEmpty {
                    let left = leftUnjudged(vCover, map: map, within: map.toGlobal(area).intersection(visBox))
                    pending += left
                    if v.modelFaults > 0 { faultPending += left }
                }
            } else {
                overloadSince[p.target] = nil
            }
        }
        // 3b. Every cover is judged on its own, over its whole rectangle where it stands on screen (whether or not it is all
        //     on show as its own window, and whether or not its window is still in the list): only clean judgements of
        //     every pixel it hides count towards lifting it.
        //     They take turns (from where the last frame stopped), within the time left; one already judged flagged on the
        //     same place is judged again only once something there has changed.
        let waiting = held.indices.filter { !talliedThisRun.contains($0) }
        let coverCalls = held.map { h in fullRect(h, snapshot, visible).flatMap { map.toPixels($0) }.map { CallKey(target: h.target, area: $0) } }
        var turns = waiting.indices.map { waiting[($0 + recheckTurn) % waiting.count] }
        // Covers of windows that left the list take turns (`GONE_WINDOW_COVERS_TAKE_TURNS`): they never save up in the line
        // other calls share; the one whose turn it is goes first among the covers judged on their own (after the cover first
        // in that line), and the turn passes to the one served longest ago (ties by place, so every run is the same).
        let goneOn = judged && goneTakeTurns
        var goneKey: [Int: CallKey] = [:]
        if goneOn { for i in waiting where held[i].missingSince != nil { if let k = coverCalls[i] { goneKey[i] = k } } }
        lastGone = GoneLook()
        var goneFirst: Int?
        /// Whether gone window's cover `i` (call `key`) is still left out: its last call could afford no entry and completed
        /// nothing, and since then nothing under it has changed and no call has judged an entry inside it.
        func goneIdleNow(_ i: Int, _ key: CallKey) -> Bool {
            guard let m = goneIdle[key] else { return false }
            if held[i].stillSince != m.still || m.judgedInside {
                goneIdle[key] = nil
                return false
            }
            return true
        }
        var leftOut: Set<CallKey> = []
        if goneOn {
            let live = Set(goneKey.values)
            goneServed = goneServed.filter { live.contains($0.key) }
            goneNeed = goneNeed.filter { live.contains($0.key) }
            goneIdle = goneIdle.filter { live.contains($0.key) }
            for (i, k) in goneKey.sorted(by: { $0.key < $1.key }) where goneIdleNow(i, k) { leftOut.insert(k) }
            // Only covers left out take turns; they do not save up in the line other calls share. Every other gone window's
            // cover is judged as before, at every look with what the bucket holds.
            for k in leftOut { saving[k] = nil }
            if let k = goneTurn, !leftOut.contains(k) || now - goneTurnSince > Self.goneTurnLongest { goneServed[k] = runSerial; goneTurn = nil }
            if goneTurn == nil, !leftOut.isEmpty {
                goneTurn = leftOut.min { a, b in
                    let sa = goneServed[a] ?? -1, sb = goneServed[b] ?? -1
                    return sa != sb ? sa < sb : (a.area.y, a.area.x, a.area.w, a.area.h) < (b.area.y, b.area.x, b.area.w, b.area.h)
                }
                goneTurnSince = now
            }
            goneFirst = goneTurn.flatMap { k in goneKey.first { $0.value == k }?.key }
        }
        // The cover whose call is first in line goes first once there is enough for it, so no look leaves it out for want of
        // time. It is taken out of the turns: they move on only by the covers judged in turn, so none is skipped.
        bucket.refill(now: now)
        var movedFirst: Int?
        if let first = nextSaver, saverReady(first), let j = turns.firstIndex(where: { coverCalls[$0] == first }) {
            movedFirst = turns[j]; turns.insert(turns.remove(at: j), at: 0)
        }
        // The gone window's cover whose turn it is goes next, taken out of the turns in the same way
        // (`GONE_WINDOW_COVERS_TAKE_TURNS`): moving it forward skips no other cover.
        if let g = goneFirst, g != movedFirst, let j = turns.firstIndex(of: g) {
            turns.insert(turns.remove(at: j), at: movedFirst == nil ? 0 : 1)
        }
        var checked = 0, inTurn = 0
        // Whether a gone window's cover's call in this look could afford no entry and completed nothing: after one, no other
        // is judged in this look with less than the cheapest entry (`GONE_WINDOW_COVERS_TAKE_TURNS`).
        var shortGoneCall = false
        // Covers already judged in this look, on their own or by the call of a cover that holds them (see below).
        var countedInside: Set<Int> = []
        let fulls = held.map { fullRect($0, snapshot, visible) }
        /// The largest waiting cover of the same window that holds all of cover `i` and is not judged yet in this look.
        func container(_ i: Int) -> Int? {
            guard countable(i), let gi = fulls[i] else { return nil }
            return waiting.filter { k in
                k != i && !countedInside.contains(k) && held[k].target == held[i].target && held[k].flaggedAt == nil
                    && (fulls[k].map { $0.insetBy(dx: -map.pointsPerPixel, dy: -map.pointsPerPixel).contains(gi) } ?? false)
            }.max { (fulls[$0]!.width * fulls[$0]!.height) < (fulls[$1]!.width * fulls[$1]!.height) }
        }
        // Covers made for entries a call left unjudged, never flagged, all on show as their window's, and still wholly inside
        // that call's area are judged again by that same call: one call for all the covers it made, over the same area with
        // the window's slice grid, so they get the entries that made them, and those entries' clean judgements count for all
        // of them at once (as a call over a window's changed area counts every cover inside it, `countCleanJudgements`).
        // A cover ever flagged is never judged this way: it needs its own call, at its own size, every round.
        // Judged each on its own instead, each cover's call made entries of its own (its own whole pass, its own slices,
        // the pictures beside it cut to it) that needed clean rounds of their own, and a hundred such calls a look shared out
        // the budget a judgement or two at a time: at launch the virtual Mac's three hundred covers spent three quarters of
        // the budget that way for minutes. The call served longest ago goes first (the first in line for a saving before
        // all), so a large one is never kept waiting by small ones.
        // Calls of the same window whose areas overlap are made as one, over their bounding box: a launch, or a burst of
        // changes, leaves covers from several calls over nearly the same area, and each such call judged the same pictures
        // again. Every cover is still judged by a call over all of it (as a cover inside a call over a window's changed
        // area is counted by that call).
        // Every other cover is judged by a call of its own (below); `ungrouped` keeps why, for the lab event log.
        var groups: [(target: JudgeTarget, area: CGRect, members: [Int])] = []
        var ungrouped: [Int: RecheckCall.Reason] = [:]
        let ppx = map.pointsPerPixel
        for i in waiting where !rulesBeforeRunSix {
            guard countable(i) else {
                let h = held[i]
                let scrolledNow = scrolledCoversCount && h.countableInsideScrolled
                ungrouped[i] = scrolledNow || (h.fromMotion && !h.everFlagged) ? .moved : .flagged
                continue
            }
            guard let c = held[i].call, let g = fulls[i] else { ungrouped[i] = .noCall; continue }
            guard present(held[i].target, snapshot) else { ungrouped[i] = .missing; continue }
            let o = origin(of: held[i].target, snapshot)
            let callG = c.offsetBy(dx: o.x, dy: o.y).intersection(d)
            guard callG.hasArea && callG.insetBy(dx: -ppx, dy: -ppx).contains(g) else { ungrouped[i] = .outsideCall; continue }
            guard shownWhole(held[i], snapshot, visible) else { ungrouped[i] = .notShownWhole; continue }
            var area = callG, members = [i]
            // Calls of the same window are one when their areas overlap.
            while let k = groups.firstIndex(where: { $0.target == held[i].target && $0.area.intersection(area).hasArea }) {
                area = area.union(groups[k].area); members += groups[k].members
                groups.remove(at: k)
            }
            groups.append((held[i].target, area, members))
        }
        // A group whose covers all stand in a small corner of its area (their bounding box a sixteenth of it or less,
        // `groupShrinksBelow`) is judged by a call over that box, not over the whole area. The call that made them can be a
        // window's whole visible area (a full re-judge, `FULL_REJUDGE`, of Notification Center's or the Dock's window, the
        // size of the display on macOS 26): judged over all of it, every round of a 16x2-point cover at the menu bar's edge
        // paid again for every borderline picture in the window, and the virtual Mac took about 40 calls, 10 s at 60–125 %
        // CPU, to lift it after one minute change of the clock (seventh live run). The box holds all of every cover in the
        // group, so each cover is still judged whole by one call, and only clean judgements over it count. A group whose
        // covers spread wider keeps its area and the entries the window's own calls made (splitting those by clusters of
        // covers made new entries needing rounds of their own, and session 2's replay cleared later).
        if !rulesBeforeRunSix && !rulesBeforeRunSeven {
            groups = groups.map { grp in
                guard let box = grp.members.compactMap({ fulls[$0] }).boundingBox,
                      box.width * box.height * Self.groupShrinksBelow <= grp.area.width * grp.area.height else { return grp }
                return (grp.target, box, grp.members)
            }
        }
        var origins: [CallKey: [Int]] = [:]
        for grp in groups {
            if let px = map.toPixels(grp.area) {
                origins[CallKey(target: grp.target, area: px), default: []] += grp.members
            } else { for m in grp.members { ungrouped[m] = .noArea } }
        }
        // A group's area shrinks when every cover of one of its calls has lifted: what it saved up for, and its place in
        // line, go with it to its new area (the call is still the same window's, over what is left of it), so a dear entry
        // is not sent to the back of the line each time covers lift.
        // Keys are taken in a fixed order, and the old area overlapping most is chosen (dictionaries have no order, and
        // the same screen must give the same covers in every run).
        let place = { (k: CallKey) in (k.area.area, k.area.y, k.area.x, k.area.w, k.area.h) }
        for key in origins.keys.sorted(by: { place($0) < place($1) }) where saving[key] == nil || originServed[key] == nil {
            let stale = { (k: CallKey) in
                self.prevOrigins.contains(k) && origins[k] == nil && k.target == key.target && k.area.intersects(key.area)
            }
            let nearest = { (ks: [CallKey]) in
                ks.filter(stale).max { a, b in
                    let oa = a.area.intersection(key.area)?.area ?? 0, ob = b.area.intersection(key.area)?.area ?? 0
                    return oa != ob ? oa < ob : place(a) > place(b)
                }
            }
            if saving[key] == nil, let old = nearest(Array(saving.keys)) {
                saving[key] = saving[old]; saving[old] = nil
            }
            if originServed[key] == nil, let old = nearest(Array(originServed.keys)) { originServed[key] = originServed[old] }
        }
        var originOrder = origins.keys.sorted { a, b in
            let sa = originServed[a] ?? -1, sb = originServed[b] ?? -1
            if sa != sb { return sa < sb }
            return (a.area.area, a.area.y, a.area.x) < (b.area.area, b.area.y, b.area.x)
        }
        if let first = nextSaver, saverReady(first), let j = originOrder.firstIndex(of: first) { originOrder.insert(originOrder.remove(at: j), at: 0) }
        for key in originOrder {
            let spent = msSince(tRun)
            guard spent < callWallMs || checked == 0 else { break }
            let members = origins[key]!.filter { !countedInside.contains($0) }
            guard !members.isEmpty else { continue }
            bucket.refill(now: now)
            var budget = judged ? min(bucket.available, Register.DETECTOR_CALL_CAP) : Register.DETECTOR_CALL_CAP
            budget = min(budget, Int(min(Double(Register.DETECTOR_CALL_CAP), max(Double(Self.recheckFloor), (callWallMs - spent) / msPerJudgement))))
            if judged { budget = againBudget(key, normal: budget) }
            let ctx = JudgeContext(windowID: key.target.contextID, startsCovered: false, display: .trusted, isVideo: false, now: date,
                                   sliceAnchor: sliceAnchor(key.target, snapshot, map))
            tStage = clock()
            let v = judger.judgeArea(img, context: ctx, within: key.area, budget: budget, progress: nil)
            let callMs = msSince(tStage)
            timing.judgeMs += callMs
            noteFresh(map, v)
            noteCallCost(callMs, v)
            timing.calls += 1; timing.judgements += v.judgements; timing.overloaded += v.overloaded
            timing.rechecks += 1
            checked += 1
            // Served only when it could judge something: one given nothing keeps its place at the front.
            if budget > 0 { originServed[key] = runSerial }
            if judged { afterAgain(key, given: budget, v) }
            noteSecondChecks(v, now: now)
            if judged { bucket.spend(v.judgements) }
            share(v, target: key.target, map: map, except: nil, skipping: Set(members))
            markMovedIfFlagged(v, target: key.target, map: map, skipping: Set(members), snapshot, visible)
            // For the lab event log: how far the call took its largest cover's round.
            let largest = members.filter { fulls[$0] != nil }.max { fulls[$0]!.width * fulls[$0]!.height < fulls[$1]!.width * fulls[$1]!.height }
            let memberRects = members.compactMap { fulls[$0] }
            var record = RecheckCall(kind: .group, budget: budget, members: members.count, area: key.area, entries: v.regions.count,
                                     entriesOver: v.regions.filter { e in let r = map.toGlobal(e.rect); return memberRects.contains { $0.intersects(r) } }.count,
                                     spent: v.judgements, short: v.judgements == 0 && v.nextCost > 0)
            for i in members {
                countedInside.insert(i)
                guard let g = fulls[i] else { continue }
                let result = tally(i, v, over: g, map: map, img: img)
                if result == .flagged {
                    held[i].flaggedWhen = now
                    held[i].flaggedAt = g
                }
                if i == largest {
                    let over = v.regions.filter { map.toGlobal($0.rect).intersects(g) }
                    record.fillOf = over.count
                    record.voted = result == .vote
                    record.fill = result == .vote ? over.count : over.filter { held[i].round.contains(EntryKey(pass: $0.pass, rect: $0.rect)) }.count
                }
            }
            lastRechecks.append(record)
        }
        originServed = originServed.filter { origins[$0.key] != nil }
        prevOrigins = Set(origins.keys)

        for turn in turns {
            // At least one takes its turn every frame, however long the rest took, so none waits for ever.
            let spent = msSince(tRun)
            guard spent < callWallMs || checked == 0 else { break }
            if countedInside.contains(turn) { if turn != movedFirst && turn != goneFirst { inTurn += 1 }; continue }
            // A cover for unjudged entries held inside a larger one of the same window is judged by that one's call first,
            // which counts it if it judged a picture exactly there, at its own size; otherwise it is judged on its own next.
            let candidates = turn == movedFirst || turn == goneFirst ? [turn] : (container(turn).map { [$0, turn] } ?? [turn])
            var turnTaken = false
            for i in candidates where !countedInside.contains(i) {
                guard msSince(tRun) < callWallMs || checked == 0 else { break }
                countedInside.insert(i)
                guard let g = fullRect(held[i], snapshot, visible), let area = map.toPixels(g) else { continue }
                if held[i].flaggedAt == g, !reported.contains(where: { $0.intersects(g) }), !moved.contains(where: { $0.0 == held[i].target }),
                   now - (held[i].flaggedWhen ?? now) < Register.RECHECK_FLAGGED_EVERY {
                    // Not judged in this look: it gives up its place in line (it saves up again when it is next judged).
                    saving[CallKey(target: held[i].target, area: area)] = nil
                    continue
                }
                bucket.refill(now: now)
                var budget = judged ? min(bucket.available, Register.DETECTOR_CALL_CAP) : Register.DETECTOR_CALL_CAP
                budget = min(budget, Int(min(Double(Register.DETECTOR_CALL_CAP), max(Double(Self.recheckFloor), (callWallMs - spent) / msPerJudgement))))
                let callKey = CallKey(target: held[i].target, area: area)
                let gone = goneKey[i] != nil
                if gone {
                    // A gone window's cover (`GONE_WINDOW_COVERS_TAKE_TURNS`). The one whose turn it is is judged with what was
                    // set aside for it and what the bucket holds, once that is at least what its last call could not afford;
                    // never more than half of `JUDGING_STALL` on one entry (on a Mac that slow its turn passes). Any other is
                    // judged as before, with what the bucket holds, unless it is left out (`goneIdle`: it then waits for its
                    // turn, or for a change under it or an entry judged inside it), or another such cover's call in this look
                    // could afford no entry and this one would be given less than the cheapest entry: it waits for a later
                    // look. One such call a look still finds what the cache holds for its cover.
                    if i == goneFirst {
                        let need = goneNeed[callKey] ?? 0
                        if Double(need) * msPerJudgement > Register.JUDGING_STALL * 500 {
                            goneServed[callKey] = runSerial; goneTurn = nil
                            lastGone.skipped += 1
                            if !turnTaken && turn != movedFirst && turn != goneFirst { inTurn += 1; turnTaken = true }
                            continue
                        }
                        let have = bucket.available + Int(goneReserve)
                        guard have >= max(need, Self.recheckFloor) else { lastGone.skipped += 1; continue }
                        let wall = Int(min(Double(Register.DETECTOR_CALL_CAP), max(Double(Self.recheckFloor), (callWallMs - spent) / msPerJudgement)))
                        budget = max(need, min(have, wall))
                        lastGone.turnBudget = budget; lastGone.turnNeed = need
                    } else if leftOut.contains(callKey) || (shortGoneCall && budget < Self.cheapestEntry) {
                        lastGone.skipped += 1
                        if !turnTaken && turn != movedFirst && turn != goneFirst { inTurn += 1; turnTaken = true }
                        continue
                    } else {
                        budget = againBudget(callKey, normal: budget)
                    }
                } else if judged {
                    budget = againBudget(callKey, normal: budget)
                }
                let before = (clean: held[i].clean, round: held[i].round.count)
                let kind: RecheckCall.Kind = i == turn ? .own : .container
                let why = ungrouped[i]
                let ctx = JudgeContext(windowID: held[i].target.contextID, startsCovered: false, display: .trusted, isVideo: false, now: date)
                tStage = clock()
                let v = judger.judgeArea(img, context: ctx, within: area, budget: budget, progress: nil)
                let callMs = msSince(tStage)
                timing.judgeMs += callMs
                noteFresh(map, v)
                noteCallCost(callMs, v)
                timing.calls += 1; timing.judgements += v.judgements; timing.overloaded += v.overloaded
                timing.rechecks += 1
                checked += 1
                let short = v.judgements == 0 && v.nextCost > 0
                lastRechecks.append(RecheckCall(kind: kind, budget: budget, members: 1, reason: why, area: area, entries: v.regions.count,
                                                spent: v.judgements, short: short, turn: gone && i == goneFirst))
                if turn != movedFirst && turn != goneFirst && !turnTaken { inTurn += 1; turnTaken = true }
                if judged && !(gone && i == goneFirst) { afterAgain(callKey, given: budget, v) }
                noteSecondChecks(v, now: now)
                if gone && i == goneFirst {
                    // What was set aside for the turn is spent first; the rest comes from the bucket.
                    let fromReserve = min(goneReserve, Double(v.judgements))
                    goneReserve -= fromReserve
                    bucket.spend(v.judgements - Int(fromReserve))
                } else if judged {
                    bucket.spend(v.judgements)
                }
                share(v, target: held[i].target, map: map, except: i)
                markMovedIfFlagged(v, target: held[i].target, map: map, skipping: [i], snapshot, visible)
                let result = tally(i, v, over: g, map: map, img: img)
                if result == .flagged {
                    if held[i].flaggedAt != g || now - (held[i].flaggedWhen ?? now) >= Register.RECHECK_FLAGGED_EVERY { held[i].flaggedWhen = now }
                    held[i].flaggedAt = g
                } else {
                    held[i].flaggedAt = nil
                }
                if gone {
                    lastGone.calls += 1
                    let progress = result == .vote || result == .flagged || held[i].round.count > before.round || held[i].clean != before.clean
                    if short { lastGone.short += 1 }
                    // Only a call that could afford no entry and completed nothing leaves its cover out and limits the look's
                    // other such calls: one given nothing that still completed entries from the cache keeps its cover in.
                    if short && !progress { shortGoneCall = true }
                    goneNeed[callKey] = short ? v.nextCost : nil
                    goneIdle[callKey] = short && !progress ? (held[i].stillSince, false) : nil
                    // The turn passes once the call completed an entry, or could afford one. One that could afford none and
                    // completed nothing keeps it, and waits for what it now knows it needs.
                    if i == goneFirst && (progress || !short) {
                        goneServed[callKey] = runSerial; goneTurn = nil
                    }
                }
                // Every other cover of the same window that lies wholly inside this call is counted by it too, as a call over a
                // window's changed area counts the covers it spans (`countCleanJudgements`): the call judged every pixel each of
                // them hides, and only its entries over each one count. They are not judged again on their own in this look.
                // Smaller covers inside a larger one (a picture's cover inside the cover of what was left unjudged around it)
                // no longer each pay for the same judgements again.
                let slack = g.insetBy(dx: -map.pointsPerPixel, dy: -map.pointsPerPixel)
                /// Whether this call judged a picture exactly where cover `gj` stands, at its own size (a region entry of that
                /// rectangle): only then has the larger call looked at what it hides as closely as its own call would.
                func judgedAtItsOwnSize(_ gj: CGRect) -> Bool {
                    v.regions.contains { e in
                        let r = map.toGlobal(e.rect)
                        return e.pass == .region && abs(r.minX - gj.minX) <= map.pointsPerPixel && abs(r.minY - gj.minY) <= map.pointsPerPixel
                            && abs(r.maxX - gj.maxX) <= map.pointsPerPixel && abs(r.maxY - gj.maxY) <= map.pointsPerPixel
                    }
                }
                for j in waiting where j != i && !countedInside.contains(j) && held[j].target == held[i].target && countable(j) {
                    guard let gj = fullRect(held[j], snapshot, visible), slack.contains(gj), judgedAtItsOwnSize(gj) else { continue }
                    if tally(j, v, over: gj, map: map, img: img) == .flagged {
                        if held[j].flaggedAt != gj || now - (held[j].flaggedWhen ?? now) >= Register.RECHECK_FLAGGED_EVERY { held[j].flaggedWhen = now }
                        held[j].flaggedAt = gj
                    } else {
                        held[j].flaggedAt = nil
                    }
                    countedInside.insert(j)
                }
            }
        }
        if !waiting.isEmpty { recheckTurn = (recheckTurn + (movedFirst == nil && goneFirst == nil ? max(1, checked) : inTurn)) % max(1, waiting.count) }

        // 3c. Second clean checks, as part of the looks at a still screen (`needsAnotherLook`; `VerdictCache.CLEAN_CHECKS`).
        //     On a look where nothing changed, after everything above, the pictures on show still waiting for clean checks
        //     are judged once more, with fresh jitter; a picture needs one look for each check it still lacks, so that
        //     when it comes back it is served from the cache. One that comes out borderline is marked and leaves the queue. Low
        //     priority: only from judgements beyond half the bucket, and within the time left. Nothing is lifted or cleared
        //     here, and no clean judgement here is counted towards lifting a cover (nothing is shared into a cover's round;
        //     once an entry is reusable, a cover's own next check gets it from the cache, as any cache hit): a
        //     flag covers (or a blur blurs) at once, a model failure is left unjudged and judged again over the same area,
        //     and a clean result only adds to the picture's count. Past `secondChecksFor` of still screen the looks stop for them.
        if idle, judged, secondChecksDue, backgroundSecondChecks, secondChecksUntil == nil {
            secondChecksUntil = now + Self.secondChecksFor   // the first look at a still screen starts the clock
        }
        if idle, judged, secondChecksDue, backgroundSecondChecks, now > (secondChecksUntil ?? now) {
            secondChecksDue = false; secondChecksUntil = nil
            timing.secondChecksGivenUp += 1
        } else if idle, judged, secondChecksDue, backgroundSecondChecks {
            var left = false
            bucket.refill(now: now)
            for p in snapshot.split(changed: [d], display: display, ignoring: ignoredPIDs) {
                guard let changedBox = p.changed.boundingBox, let visBox = p.visible.boundingBox,
                      let area = map.toPixels(changedBox.intersection(visBox)) else { continue }
                let spent = msSince(tRun)
                let spare = bucket.available - Int(Register.JUDGEMENT_BURST / 2)
                let budget = min(spare, Register.DETECTOR_CALL_CAP, Int(min(Double(Register.DETECTOR_CALL_CAP), max(0, (callWallMs - spent) / msPerJudgement))))
                guard budget > 0 else { left = true; break }
                // The same context as this target's own calls in step 3, so the keys and rules match: every window here is
                // show-first, on a trusted display, not judged as video. If covered-start apps, untrusted displays or video are
                // ever wired into step 3, pass the real values here too (they decide where a blur rule applies).
                let ctx = JudgeContext(windowID: p.target.contextID, startsCovered: false, display: .trusted, isVideo: false, now: date,
                                       sliceAnchor: sliceAnchor(p.target, snapshot, map))
                tStage = clock()
                guard let v = judger.checkAgainInBackground(img, context: ctx, within: area, budget: budget) else { continue }
                let callMs = msSince(tStage)
                timing.judgeMs += callMs
                noteFresh(map, v)
                noteCallCost(callMs, v)
                timing.secondCheckJudgements += v.judgements
                timing.modelFaults += v.modelFaults
                bucket.spend(v.judgements)
                if v.secondChecksLeft > 0 { left = true }
                // A model failure in a second check is a fault like any other: the entry is blurred or covered and judged
                // again in the next call.
                if v.overloaded > 0 {
                    let left = map.toGlobal(area).intersection(visBox)
                    pending.append(left)
                    if v.modelFaults > 0 { faultPending.append(left) }
                }
                let wasHot = hot.contains(p.target)
                if v.hot { hot.insert(p.target) }
                if v.hot && !wasHot { pending += p.visible }
                newCovers += covers(from: v, target: p.target, origin: origin(of: p.target, snapshot), img: img, map: map,
                                callArea: map.toGlobal(area), visibleBox: visBox)
                // With `SCROLLED_COVERS_COUNT_INSIDE`: a flag here also marks every cover it lies over as once flagged, and
                // starts its count again, as a flag in any other call does (`share`, `tally`), so that no such cover is then
                // counted inside a larger call. (With the rules before, only the cover the flag's own cover merges into is.)
                if scrolledCoversCount {
                    for i in held.indices where held[i].target == p.target {
                        if let g = fullRect(held[i], snapshot, visible) { markIfFlagged(i, v, over: g, map: map) }
                    }
                }
            }
            secondChecksDue = left
            if !left { secondChecksUntil = nil }
        }
        saving = saving.filter { savingUsed.contains($0.key) || ($0.key == nextSaver && (coverCalls.contains($0.key) || origins[$0.key] != nil)) }
        judged = true
        tStage = clock()
        defer { timing.planMs += msSince(tStage) }

        // 4. Lifted regions are gone; add the new covers, merging with any they overlap. A cover whose window has gone
        //    from the list stays where it stood until that place has been judged clean `VIDEO_VOTE` times, or the window
        //    has been gone `WINDOW_GONE` and the place has been judged clean `WINDOW_GONE_VOTE` times since it went.
        held.removeAll { h in
            h.clean >= Register.VIDEO_VOTE || (h.missingSince.map { now - $0 >= Register.WINDOW_GONE } ?? false && h.clean >= Register.WINDOW_GONE_VOTE)
        }
        for n in newCovers { merge(n) }
        clipToTargets(snapshot)
        mergeDuplicates()
        held.removeAll { fullRect($0, snapshot, visible) == nil }
        defer { paceBudget(now) }
        for i in held.indices where held[i].missingSince == nil { held[i].lastGlobal = fullRect(held[i], snapshot, visible) }
        contentOffset = contentOffset.filter { visible[$0.key] != nil }
        served = served.filter { visible[$0.key] != nil }

        // 5. Draw.
        let items = drawItems(snapshot, visible, map, moved: moved, lead: lead) + leftOver
        lastDrawn = items
        lastBounds = [:]
        for w in snapshot.windows where w.bounds.intersects(d) { lastBounds[.window(number: w.number, ownerPID: w.ownerPID)] = w.bounds }
        lastWindows = windowsHere
        dueSince = dueSince.filter { visible[$0.key] != nil }
        // Drawn only: what is held and judged carries on as before.
        promptLookDue = !promptTargets.subtracting(promptJudged).subtracting(promptFailed).isEmpty
            || promptCoverFirst.keys.contains { !promptFailed.contains($0) }
        lastBase = guardedBase(CoverPlan(display: display, items: items), snapshot)
        lastPlan = withPromptHoles(lastBase!, snapshot)
        lastAbove = lastPlan.wholeDisplay == .windowAboveCovers ? windowAbove(items, snapshot) : nil
        return lastPlan
    }

    /// Rectangles (pieces of a block grid, in rows) joined without covering anything they do not: pieces side by side in a
    /// row become one, and runs of the same width straight above each other become one. Merging by bounding boxes of
    /// pieces that touch (`DirtyRegions.prepare`) grew a cover from a video and the covers beside it to most of the display.
    static func coalesce(_ pieces: [PixelRect]) -> [PixelRect] {
        var runs: [PixelRect] = []
        for p in pieces.sorted(by: { ($0.y, $0.x) < ($1.y, $1.x) }) {
            if var last = runs.last, last.y == p.y, last.h == p.h, last.maxX == p.x {
                last.w += p.w; runs[runs.count - 1] = last
            } else {
                runs.append(p)
            }
        }
        var out: [PixelRect] = []
        for r in runs.sorted(by: { ($0.x, $0.w, $0.y) < ($1.x, $1.w, $1.y) }) {
            if var last = out.last, last.x == r.x, last.w == r.w, last.maxY == r.y {
                last.h += r.h; out[out.count - 1] = last
            } else {
                out.append(r)
            }
        }
        return out.sorted { ($0.y, $0.x) < ($1.y, $1.x) }
    }

    /// Allowed by the founder on 4 December 2026 (pull request 41). When a call has no budget left for an entry, and part of that entry
    /// shows exactly what was judged and shown before (unchanged, in sight in the last plan), that part stays in sight
    /// while the entry is judged again at the next looks, each tick, for at most `KEPT_WHILE_JUDGED_AGAIN`; only the rest
    /// is covered. (Until the sixth live run this lasted at most `JUDGING_STALL`, 5 s.) Most often this is the 30-second full re-judge of a still window. Those pixels were judged before, but
    /// possibly only in smaller pieces, not at the whole pass's scale. Set to false to go back to covering every entry left
    /// unjudged at once, over all of it, as before.
    var leavesShownWhenOutOfTime = true

    /// Tests only: the rules as they stood in the sixth live run (4 December 2026), for the replay that reproduces it
    /// (`LiveReplayTests`). True turns off, together: covers judged again by the call that made them (step 3b), the faster
    /// budget while covers are up (`settlingBoost`), looks every tick while covers are up (`looksEveryTick`), keeping what
    /// was judged and shown before for `KEPT_WHILE_JUDGED_AGAIN` rather than `JUDGING_STALL` (`mayKeep`), and blurring at
    /// once only what changed (`changedPx`).
    var rulesBeforeRunSix = false
    /// The rules of the seventh live run (`LiveReplayRunSevenTests`). True turns off judging a group of covers that stand
    /// in a small corner of its call's area over their own box (`groupShrinksBelow`, step 3b).
    var rulesBeforeRunSeven = false
    /// Tests only: the rules before `SCROLLED_COVERS_COUNT_INSIDE` (true: a cover made where scrolled content went, or
    /// one a copy of it merged into, is judged at its own size every round, as one ever flagged).
    var rulesBeforeScrollCovers = false
    /// Whether covers of scrolled content may be counted inside a larger call (`SCROLLED_COVERS_COUNT_INSIDE`).
    var scrolledCoversCount: Bool { Register.SCROLLED_COVERS_COUNT_INSIDE && !rulesBeforeScrollCovers }
    /// Tests only: the rule before `FLAGGED_COVERS_ROUNDS_OWN_SIZE_ONLY` (true: a window's call that holds all of a cover
    /// ever flagged counts a clean round for it).
    var rulesBeforeFlaggedOwnSize = false
    /// Whether a cover ever flagged has its clean rounds only from calls of its own size (`FLAGGED_COVERS_ROUNDS_OWN_SIZE_ONLY`).
    var flaggedRoundsOwnSizeOnly: Bool { Register.FLAGGED_COVERS_ROUNDS_OWN_SIZE_ONLY && !rulesBeforeFlaggedOwnSize }
    /// Tests only: the rule before `GONE_WINDOW_COVERS_TAKE_TURNS` (true: every cover of a gone window judged at every
    /// look with what the bucket holds, saving up in the line every call shares).
    var rulesBeforeGoneTurns = false
    /// Whether covers of windows that left the list take turns (`GONE_WINDOW_COVERS_TAKE_TURNS`).
    var goneTakeTurns: Bool { Register.GONE_WINDOW_COVERS_TAKE_TURNS && !rulesBeforeGoneTurns }
    /// Whether held cover `i` may be counted inside a larger call in this look: never one whose content moved in this look.
    func countable(_ i: Int) -> Bool {
        guard scrolledCoversCount else { return held[i].countableInside }
        return held[i].countableInsideScrolled && held[i].movedRun != runSerial
    }

    /// Where the window list changed between two looks (global points): the old and new bounds of every window that opened,
    /// closed, moved, changed size, layer or opacity, and of every window whose place front to back among the windows in
    /// both lists changed (one that came forward, and those it passed). What shows there may not be what was judged as
    /// shown there, whatever the pixels say.
    static func windowListChanges(_ now: [WindowInfo], before: [WindowInfo]) -> [CGRect] {
        var out: [CGRect] = []
        let old = Dictionary(before.map { ($0.number, $0) }, uniquingKeysWith: { a, _ in a })
        let new = Dictionary(now.map { ($0.number, $0) }, uniquingKeysWith: { a, _ in a })
        for w in now where old[w.number] != w {
            out.append(w.bounds)
            if let o = old[w.number] { out.append(o.bounds) }
        }
        for w in before where new[w.number] == nil { out.append(w.bounds) }
        let stayed = now.filter { old[$0.number] == $0 }.map(\.number)
        let stayedBefore = before.filter { new[$0.number] == $0 }.map(\.number)
        if stayed != stayedBefore {
            for (i, n) in stayed.enumerated() where i >= stayedBefore.count || stayedBefore[i] != n { if let w = new[n] { out.append(w.bounds) } }
        }
        return out
    }

    /// Another app's window at or above the covers' level that overlaps a cover in `items` (it would show over that
    /// cover), or nil. The window server's own small overlays at the cursor's level (the pointer, the screen-recording
    /// indicator: `WindowInfo.systemOverlay`) are not another app's windows and draw nothing of anyone's; every other
    /// window there, whatever its size, counts.
    func windowAbove(_ items: [CoverItem], _ snapshot: WindowSnapshot) -> WindowInfo? {
        guard let level = canvasLevel else { return nil }
        return snapshot.windows.first { w in
            w.layer >= level && w.shows && !w.systemOverlay && !ignoredPIDs.contains(w.ownerPID) && items.contains { $0.rect.intersects(w.bounds) }
        }
    }

    /// A plan as it may be drawn: covered whole, under that window, when another app's window shows over one of its
    /// covers. Provisional plans and the final plan go through the same check, so the display never alternates between
    /// the two.
    func guarded(_ plan: CoverPlan, _ snapshot: WindowSnapshot) -> CoverPlan {
        withPromptHoles(guardedBase(plan, snapshot), snapshot)
    }

    /// The plan covered whole under a window above the covers, its items kept for a password prompt's own covers.
    func guardedBase(_ plan: CoverPlan, _ snapshot: WindowSnapshot) -> CoverPlan {
        guard plan.wholeDisplay == nil, windowAbove(plan.items, snapshot) != nil else { return plan }
        return CoverPlan(display: display, items: plan.items, wholeDisplay: .windowAboveCovers)
    }

    /// The last plan with its holes made again for this window list (a look with nothing to judge): a prompt that went
    /// has its place covered again at once.
    public func refreshHoles(_ snapshot: WindowSnapshot) -> CoverPlan {
        guard let base = lastBase, snapshot.readable else { return lastPlan }
        // As in a look: a prompt that moved (or is not where the last look saw it) is judged again first.
        let before = promptJudged
        // A prompt that shows more of itself than when it was judged (a window in front of it went) is judged again too:
        // a hole made again from a newer list never grows.
        promptJudged = promptJudged.filter { !promptMoved($0, snapshot) && !promptGrew($0, snapshot) }
        promptJudgedArea = promptJudgedArea.filter { promptJudged.contains($0.key) }
        promptCoverFirst = promptCoverFirst.filter { promptJudged.contains($0.key) }
        // A prompt dropped here is judged at the next look, which is asked for now (`needsAnotherLook`).
        if promptJudged != before { promptLookDue = true }
        lastPlan = withPromptHoles(base, snapshot)
        return lastPlan
    }

    /// The blocks (global points, cut to `visible`) whose pixels differ from the last judged frame, or, with no last frame
    /// to compare, the reported changed areas there; and whether the changed pixels' bounding box is large enough to hold
    /// a picture (both sides at least the finder's smallest picture side, `FinderConfig.minRegionSide`). Nil when it cannot
    /// be said.
    func promptChanges(_ visible: [CGRect], previous: RGBAImage?, _ img: RGBAImage, _ map: CaptureMap,
                       changedAreas: [CGRect]) -> (blocks: [CGRect], couldBePicture: Bool)? {
        guard let prev = previous else { return (changedAreas.flatMap { visible.clipped(to: $0) }, true) }
        guard prev.width == img.width, prev.height == img.height else { return nil }
        var out: [CGRect] = []
        var box: (x0: Int, y0: Int, x1: Int, y1: Int)?
        let b = DirtyRegions.block
        for v in visible {
            guard let r = map.toPixels(v) else { return nil }
            var y = r.y
            while y < r.maxY {
                var x = r.x
                while x < r.maxX {
                    let blk = PixelRect(x: x, y: y, w: min(b, r.maxX - x), h: min(b, r.maxY - y))
                    if DirtyRegions.differ(prev, img, blk) {
                        out += visible.clipped(to: map.toGlobal(blk))
                        // The changed pixels' bounding box.
                        for py in blk.y..<blk.maxY { for px in blk.x..<blk.maxX {
                            let i = (py * img.width + px) * 4
                            guard prev.pixels[i] != img.pixels[i] || prev.pixels[i + 1] != img.pixels[i + 1] || prev.pixels[i + 2] != img.pixels[i + 2] else { continue }
                            if let c = box { box = (min(c.x0, px), min(c.y0, py), max(c.x1, px), max(c.y1, py)) } else { box = (px, py, px, py) }
                        } }
                    }
                    x += b
                }
                y += b
            }
        }
        let side = FinderConfig().minRegionSide
        let big = box.map { $0.x1 - $0.x0 + 1 >= side && $0.y1 - $0.y0 + 1 >= side } ?? false
        return (out, big)
    }

    // MARK: The password prompt's hole

    /// True when a prompt is not exactly where the last look saw it (moved, resized, or not seen then).
    func promptMoved(_ t: JudgeTarget, _ snapshot: WindowSnapshot) -> Bool {
        guard let old = lastBounds[t], let now = snapshot.bounds(of: t) else { return true }
        return old != now
    }

    /// Password prompts on this display: windows the window list marks as the prompt (`WindowInfo.passwordPrompt`, its
    /// owner checked), not this app's, that fit the display (`PasswordPrompt.fits`).
    func promptCandidates(_ snapshot: WindowSnapshot) -> [WindowInfo] {
        snapshot.windows.filter { w in
            w.passwordPrompt && w.shows && !ignoredPIDs.contains(w.ownerPID)
                && PasswordPrompt.shapeQualifies(layer: w.layer, bounds: w.bounds, alpha: w.alpha)
                && PasswordPrompt.fits(w.bounds, display: display.bounds)
        }
    }

    /// What of a prompt shows now: its own rectangle, less every window in front of it (the pointer and the window
    /// server's other small overlays excepted: they show nothing of anyone's). Nil when it is not in the list, or another
    /// window behind it sits at or above the level of the cover drawn behind it (`CoverLevel.behindPrompt`): that window
    /// would show through a see-through part of the prompt.
    func promptOpenRects(_ t: JudgeTarget, _ snapshot: WindowSnapshot) -> (window: WindowInfo, rects: [CGRect])? {
        guard snapshot.readable else { return nil }
        let others = snapshot.windows.filter { $0.shows && !ignoredPIDs.contains($0.ownerPID) && !$0.systemOverlay }
        guard let i = others.firstIndex(where: { JudgeTarget.window(number: $0.number, ownerPID: $0.ownerPID) == t }) else { return nil }
        let w = others[i]
        if others[(i + 1)...].contains(where: { $0.layer >= CoverLevel.behindPrompt && $0.bounds.intersects(w.bounds) }) { return nil }
        return (w, others[..<i].reduce([w.bounds]) { $0.subtracting($1.bounds) }.filter(\.hasArea))
    }

    /// True when more of a judged prompt shows now than was showing when it was judged (`promptJudgedArea`): a window
    /// that stood in front of it went or moved away, and what it uncovered was never judged as the prompt.
    func promptGrew(_ t: JudgeTarget, _ snapshot: WindowSnapshot) -> Bool {
        guard let judged = promptJudgedArea[t] else { return true }
        guard let open = promptOpenRects(t, snapshot) else { return false }
        return !open.rects.allSatisfy { r in judged.reduce([r]) { $0.subtracting($1) }.filter(\.hasArea).isEmpty }
    }

    /// Where each password prompt is left clear: what of it shows (`promptOpenRects`), only for a prompt judged since it
    /// appeared (`promptJudged`), and only where it showed when it was judged (`promptGrew`: more of it showing closes it).
    func promptHoles(_ snapshot: WindowSnapshot) -> [(target: JudgeTarget, window: WindowInfo, rects: [CGRect])] {
        guard snapshot.readable else { return [] }
        var out: [(JudgeTarget, WindowInfo, [CGRect])] = []
        for w in promptCandidates(snapshot) {
            let t = JudgeTarget.window(number: w.number, ownerPID: w.ownerPID)
            guard promptJudged.contains(t), !promptGrew(t, snapshot), let open = promptOpenRects(t, snapshot), !open.rects.isEmpty
            else { continue }
            out.append((t, open.window, open.rects))
        }
        // In front-to-back order, as the window list has them.
        return out
    }

    /// The plan as drawn around password prompts: every cover of anything else is cut out of each prompt's hole (a cover
    /// cut in pieces keeps its way-out line on its largest piece); the prompt's own covers stay. A whole-display cover is
    /// drawn around the holes with the prompts' own covers inside. Every hole is listed, whether or not it cuts a cover,
    /// so the plain cover behind it (`CoverPlan.promptHoles`) stays up for as long as the prompt does instead of coming
    /// and going with the covers around it; with it, each prompt's window and whole rectangle (`CoverPlan.promptFrames`),
    /// so the drawing can check that same prompt is still there (`HoleGate.confirm`), and which holes cut no cover.
    func withPromptHoles(_ plan: CoverPlan, _ snapshot: WindowSnapshot) -> CoverPlan {
        var p = plan
        p.promptHoles = []
        p.promptFrames = []
        let holes = promptHoles(snapshot)
        // Changed blocks of an open prompt not judged yet: plain covers of its own, inside its hole.
        let coverFirst = holes.flatMap { h in (promptCoverFirst[h.target] ?? []).map { CoverItem(rect: $0, kind: .plain, source: h.target) } }
        var plan = plan
        plan.items += coverFirst
        if p.wholeDisplay != nil {
            let own = Set(holes.map(\.target))
            p.items = holes.isEmpty ? [] : plan.items.filter { $0.source.map(own.contains) == true }
            p.promptHoles = holes.flatMap(\.rects)
            p.promptFrames = holes.map { PromptFrame(number: $0.window.number, ownerPID: $0.window.ownerPID, frame: $0.window.bounds, holes: $0.rects) }
            return p
        }
        guard !holes.isEmpty else { return p }
        var items: [CoverItem] = []
        var used: [CGRect] = []
        for item in plan.items {
            // A cover of unknown source is never cut (it covers more).
            guard let source = item.source else { items.append(item); continue }
            let cutBy = holes.filter { $0.target != source }.flatMap(\.rects).filter { $0.intersects(item.rect) }
            if cutBy.isEmpty { items.append(item); continue }
            used += cutBy
            var pieces = cutBy.reduce([item.rect]) { $0.subtracting($1) }.filter(\.hasArea)
                .map { CoverItem(rect: $0, kind: item.kind, wayOut: false, source: item.source) }
            if item.wayOut, let i = pieces.indices.max(by: { pieces[$0].rect.width * pieces[$0].rect.height < pieces[$1].rect.width * pieces[$1].rect.height }) {
                pieces[i].wayOut = true
            }
            items += pieces
        }
        p.items = items
        // Every hole, in the order the prompts were found; those that cut no cover are marked so: nothing waits on them.
        p.promptHoles = holes.flatMap(\.rects)
        p.promptFrames = holes.map { h in
            PromptFrame(number: h.window.number, ownerPID: h.window.ownerPID, frame: h.window.bounds, holes: h.rects,
                        uncut: h.rects.filter { r in !used.contains(r) })
        }
        return p
    }

    /// Every held region, in full, wherever it stands: a window in front of it never trims it (that window may be see-through,
    /// and drawing over it only covers more); for a window that just moved, its old place too, for this update (old and
    /// new frames are both covered); and the lead of covers that moved with scrolled content.
    ///
    /// A whole-window cover leaves the window's control band (`WayOut.controlBand`) uncovered, so the owner
    /// can see how to leave. Every other cover is drawn in full, inside the band too.
    func drawItems(_ snapshot: WindowSnapshot, _ visible: [JudgeTarget: [CGRect]], _ map: CaptureMap,
                   moved: [(JudgeTarget, CGRect, CGRect)], lead: [Held]) -> [CoverItem] {
        let d = display.bounds
        var items: [CoverItem] = []
        for h in held + lead {
            guard let full = fullRect(h, snapshot, visible) else { continue }
            var rects = [full]
            let w = h.whole ? snapshot.info(of: h.target) : nil
            if case .surface = h.target, h.whole { rects = visible[h.target] ?? [] }
            if let w, let band = WayOut.controlBand(of: w, display: d) { rects = rects.subtracting(band) }
            var its = rects.map { CoverItem(rect: CoordinateSpace.snapOutward($0, pointsPerPixel: map.pointsPerPixel), kind: h.kind, source: h.target) }
            // The way-out line goes on the largest visible piece of a whole-window cover.
            if let w, WayOut.carriesLine(w), let i = its.indices.max(by: { its[$0].rect.width * its[$0].rect.height < its[$1].rect.width * its[$1].rect.height }) {
                its[i].wayOut = true
            }
            items += its
        }
        for (t, old, _) in moved {
            for h in held where h.target == t {
                let r = (h.whole ? old : h.rel.offsetBy(dx: old.minX, dy: old.minY)).intersection(d)
                if r.hasArea { items.append(CoverItem(rect: CoordinateSpace.snapOutward(r, pointsPerPixel: map.pointsPerPixel), kind: h.kind, source: t)) }
            }
        }
        return items
    }

    /// The slice grid's anchor for a target: its origin, plus how far its content has scrolled.
    func sliceAnchor(_ t: JudgeTarget, _ snapshot: WindowSnapshot, _ map: CaptureMap) -> SliceAnchor {
        let o = map.pixelPoint(global: origin(of: t, snapshot))
        let off = contentOffset[t] ?? Translation(dx: 0, dy: 0)
        return SliceAnchor(x: Int(o.x.rounded()) + off.dx, y: Int(o.y.rounded()) + off.dy)
    }

    /// Finds content that moved by a translation in each changed part, and moves the covers over it. A cover
    /// moves only when the pixels at its new place are exactly the pixels it covered; otherwise its new place
    /// is covered as well as its old one. Returns each moved cover stretched along the motion as far as the
    /// content will go before the next plan can be drawn (drawn for this update only). Nothing is lifted here.
    func followMotion(_ prev: RGBAImage, _ img: RGBAImage, parts: [TargetArea], map: CaptureMap, snapshot: WindowSnapshot,
                      frameInterval: TimeInterval, reported: [CGRect]) -> [Held] {
        // True when all of a pixel rectangle lies in what the frame reported as changed.
        func inChanged(_ r: PixelRect) -> Bool {
            reported.reduce([map.toGlobal(r)]) { $0.subtracting($1) }.allSatisfy { $0.width < 0.5 || $0.height < 0.5 }
        }
        var lead: [Held] = [], copies: [Held] = [], split: [Held] = []
        let ppx = map.pointsPerPixel
        for p in parts {
            guard let changedBox = p.changed.boundingBox, let visBox = p.visible.boundingBox,
                  let area = map.toPixels(changedBox.intersection(visBox)), area.w >= 32, area.h >= 32 else { continue }
            let newRows = MotionFinder.rowLines(img, area)
            let cached = rowCache[p.target].flatMap { $0.serial == frameSerial - 1 && $0.area == area ? $0.rows : nil }
            rowCache[p.target] = (frameSerial, area, newRows)
            guard let t = MotionFinder.find(old: prev, new: img, area: area, oldRows: cached ?? MotionFinder.rowLines(prev, area), newRows: newRows)
            else { continue }
            let off = contentOffset[p.target] ?? Translation(dx: 0, dy: 0)
            contentOffset[p.target] = Translation(dx: off.dx + t.dx, dy: off.dy + t.dy)
            let o = origin(of: p.target, snapshot)
            let step = (dx: CGFloat(t.dx) * ppx, dy: CGFloat(t.dy) * ppx)
            // How far the content moves before the next plan: its speed times one judging run (at least 0.25 s)
            // and a margin; at least one step, at most 2 s of motion.
            let ahead = frameInterval > 0 ? min(2, (max(runEstimateMs, 250) + 50) / 1000) / frameInterval : 1
            let reach = (dx: step.dx * max(1, CGFloat(ahead)), dy: step.dy * max(1, CGFloat(ahead)))
            // With `SCROLLED_COVERS_COUNT_INSIDE`: the covers of moved content are judged again by a call over where the
            // content moved (as the window's call over it judged it), so they can be grouped (step 3b).
            let motionCall: CGRect? = scrolledCoversCount ? map.toGlobal(area).offsetBy(dx: -o.x, dy: -o.y) : nil
            for i in held.indices where held[i].target == p.target && !held[i].whole {
                let g = held[i].rel.offsetBy(dx: o.x, dy: o.y)
                guard let px = map.toPixels(g), px.intersects(area) else { continue }
                // Only the part of a cover inside what the frame reports as changed can have moved; the rest stays put.
                guard let inside = reported.map({ $0.intersection(g) }).filter(\.hasArea).boundingBox,
                      let insidePx = map.toPixels(inside) else { continue }
                let dest = PixelRect(x: insidePx.x + t.dx, y: insidePx.y + t.dy, w: insidePx.w, h: insidePx.h)
                let movedInside = inside.offsetBy(dx: step.dx - o.x, dy: step.dy - o.y)
                if insidePx.intersection(area) == insidePx, dest.intersection(area) == dest, inChanged(insidePx), inChanged(dest),
                   MotionFinder.matches(old: prev, new: img, r: dest, t: t) {
                    // The part that moved goes with its content; each part that did not stays, as a cover of its own.
                    for rest in [g].subtracting(inside) where rest.width >= 0.5 && rest.height >= 0.5 {
                        var c = held[i]; c.rel = rest.offsetBy(dx: -o.x, dy: -o.y); c.clean = 0; c.round = []; c.call = motionCall; c.stillSince = nil
                        if motionCall != nil { c.movedRun = runSerial }
                        split.append(c)
                    }
                    held[i].rel = movedInside
                    held[i].call = motionCall
                    if motionCall != nil { held[i].movedRun = runSerial }
                } else {
                    // The content did not simply move: its new place is covered too (at most one copy per cover per frame,
                    // merged with what it overlaps, starting with no clean judgements). Only where this frame's pixels
                    // changed: content cannot have moved onto a pixel that shows what it showed before, and such a pixel is
                    // still covered, or shown, exactly as it was judged. Without this a copy reached past the scrolled
                    // area into what never changed (the menu bar, the Dock), and was merged there into ever larger covers.
                    let dest = movedInside.offsetBy(dx: o.x, dy: o.y)
                    let areaG = map.toGlobal(area)
                    let outside = [dest].subtracting(areaG).filter { r in
                        r.width >= 0.5 && r.height >= 0.5 && (map.toPixels(r).map { DirtyRegions.differ(prev, img, $0) } ?? true)
                    }
                    for r in [dest.intersection(areaG)] + outside where !r.isNull && r.width >= 0.5 && r.height >= 0.5 {
                        var c = held[i]; c.rel = r.offsetBy(dx: -o.x, dy: -o.y); c.clean = 0; c.round = []; c.fromOverload = false; c.fromMotion = true; c.stillSince = nil
                        if let mc = motionCall {
                            // A copy of a flag's cover (made neither for unjudged entries nor where content went) is a flag's.
                            if held[i].madeForAFlag { c.everFlagged = true }
                            c.call = mc; c.movedRun = runSerial
                        }
                        copies.append(c)
                    }
                }
                var l = held[i]
                l.rel = movedInside.union(movedInside.offsetBy(dx: reach.dx, dy: reach.dy))
                lead.append(l)
            }
        }
        held += split
        for c in copies { merge(c) }
        clipToTargets(snapshot)
        mergeDuplicates()
        return lead
    }

    /// Where each target is visible on this display.
    func visibleByTarget(_ snapshot: WindowSnapshot) -> [JudgeTarget: [CGRect]] {
        var out: [JudgeTarget: [CGRect]] = [:]
        for (t, vis) in snapshot.visibleAreas(on: display.bounds, ignoring: ignoredPIDs) {
            if case .surface = t { out[.surface(display: display.id)] = vis } else { out[t] = vis }
        }
        // The display surface always exists, even when windows cover all of it.
        if out[.surface(display: display.id)] == nil { out[.surface(display: display.id)] = [] }
        return out
    }

    /// True when the target is in the window list and on this display (the display surface always is).
    func present(_ t: JudgeTarget, _ snapshot: WindowSnapshot) -> Bool {
        guard case .window = t else { return true }
        return snapshot.info(of: t).map { $0.shows && $0.bounds.intersects(display.bounds) } ?? false
    }

    /// The whole of what a held cover hides, in global points, cut to the display: a whole-window cover is the window's
    /// bounds; a region is its rectangle on its window. Nothing in front of the window trims it. A cover whose window is
    /// missing from the list stands where it last stood. A whole cover of the display surface is the surface's visible
    /// part (every window is in front of the desktop by definition).
    func fullRect(_ h: Held, _ snapshot: WindowSnapshot, _ visible: [JudgeTarget: [CGRect]]) -> CGRect? {
        let r: CGRect?
        if !present(h.target, snapshot) {
            r = h.lastGlobal
        } else if case .surface = h.target {
            r = h.whole ? visible[h.target]?.boundingBox : h.rel.offsetBy(dx: display.bounds.minX, dy: display.bounds.minY)
        } else if let b = snapshot.bounds(of: h.target) {
            r = h.whole ? b : h.rel.offsetBy(dx: b.minX, dy: b.minY)
        } else {
            r = nil
        }
        guard let c = r?.intersection(display.bounds), c.hasArea else { return nil }
        return c
    }

    /// True when every point a held cover hides is on show as its own target's, so the target's own judge calls see all
    /// of it (no window in front of it, and the window is in the list).
    func shownWhole(_ h: Held, _ snapshot: WindowSnapshot, _ visible: [JudgeTarget: [CGRect]]) -> Bool {
        guard present(h.target, snapshot), let g = fullRect(h, snapshot, visible), let vis = visible[h.target] else { return false }
        if case .surface = h.target, h.whole { return true }
        return vis.reduce([g]) { $0.subtracting($1) }.allSatisfy { $0.width < 0.5 || $0.height < 0.5 }
    }

    /// The contract's duties (SD-133): a region-pass `cover` covers that picture whole; a slice-pass
    /// `cover` covers every picture region the slice touches, or the whole window and the slice itself if it
    /// touches none (the whole-window cover leaves the control band, the slice cover does not); a
    /// whole-pass `cover` or the cover-window flag covers the whole window. `contain` is blurred. An
    /// entry left unjudged (`overload`) keeps the detector's class and is judged again.
    ///
    /// The whole pass is over the call's area. When the call spanned the window's visible area, a flagged
    /// whole pass covers the whole window. When the call covered only changed parts of the window, the judged
    /// area is covered, whatever region covers the same call made: a region cover does not explain the flag away.
    func covers(from v: FrameVerdict, target: JudgeTarget, origin o: CGPoint, img: RGBAImage, map: CaptureMap,
                callArea: CGRect, visibleBox: CGRect) -> [Held] {
        func rel(_ r: PixelRect) -> CGRect { map.toGlobal(r).offsetBy(dx: -o.x, dy: -o.y) }
        let callRel = callArea.offsetBy(dx: -o.x, dy: -o.y)
        let spansWindow = callArea.insetBy(dx: -map.pointsPerPixel, dy: -map.pointsPerPixel).contains(visibleBox)
        func wholeOrArea() -> [Held] {
            if spansWindow { return [Held(target: target, rel: .null, whole: true, kind: .plain, clean: 0)] }
            return [Held(target: target, rel: callArea.offsetBy(dx: -o.x, dy: -o.y), whole: false, kind: .plain, clean: 0)]
        }
        var out: [Held] = []
        if v.coverWindow { out += wholeOrArea() }
        let regionEntries = v.regions.filter { $0.pass == .region }
        for e in v.regions {
            switch e.display {
            case .clear:
                continue
            case .cover:
                if e.pass == .region || e.reason == .overload {
                    out.append(Held(target: target, rel: rel(e.rect), whole: false, kind: .plain, clean: 0, fromOverload: e.reason == .overload,
                                    call: e.reason == .overload ? callRel : nil))
                } else if e.pass == .slice {
                    let touched = regionEntries.filter { $0.rect.intersects(e.rect) }
                    if touched.isEmpty {
                        out.append(Held(target: target, rel: .null, whole: true, kind: .plain, clean: 0))
                        // The whole-window cover leaves the control band; the flagged slice stays covered there too.
                        out.append(Held(target: target, rel: rel(e.rect), whole: false, kind: .plain, clean: 0))
                    }
                    for r in touched { out.append(Held(target: target, rel: rel(r.rect), whole: false, kind: .plain, clean: 0)) }
                } else {
                    out += wholeOrArea()
                }
            case .contain:
                // A blurred copy of the region; if it cannot be made, a plain cover instead.
                let kind: CoverKind = ContainBlur.make(img, e.rect).map { .blur($0) } ?? .plain
                out.append(Held(target: target, rel: rel(e.rect), whole: false, kind: kind, clean: 0, fromOverload: e.reason == .overload,
                                call: e.reason == .overload ? callRel : nil))
            }
        }
        return out
    }

    /// SD-230: a held region counts one clean judgement when a call that includes it returns only
    /// `clear` entries over it. Any `cover` or `contain` over it resets the count. Calls that do not
    /// include the region, and entries left unjudged, do not count.
    func countCleanJudgements(_ t: JudgeTarget, judgedArea: CGRect, verdict v: FrameVerdict, map: CaptureMap, img: RGBAImage,
                              _ snapshot: WindowSnapshot, _ visible: [JudgeTarget: [CGRect]]) {
        let slack = judgedArea.insetBy(dx: -map.pointsPerPixel, dy: -map.pointsPerPixel)
        // Covers not all on show as this target's are counted by their own judge call (step 3b). One counted here is not
        // judged on its own in the same run: at most one clean judgement per cover per frame.
        for i in held.indices where held[i].target == t && !talliedThisRun.contains(i) {
            guard let g = fullRect(held[i], snapshot, visible) else { continue }
            let inside = shownWhole(held[i], snapshot, visible) && slack.contains(g)
            // A cover whose content moved in this look (`SCROLLED_COVERS_COUNT_INSIDE`): a flag of this call anywhere over
            // where it stands now marks it and starts its count again, as a tally would (where it stood, or its source stood,
            // is all `share` knows of it in this look). A larger call does not count it in this look: it is counted from the
            // next. Nor is it judged again on its own in this look (step 3b), as on main, where this call counted it.
            if scrolledCoversCount && held[i].movedRun == runSerial {
                if !inside { markIfFlagged(i, v, over: g, map: map); continue }
                if g.width * g.height < judgedArea.width * judgedArea.height {
                    markIfFlagged(i, v, over: g, map: map); talliedThisRun.insert(i); continue
                }
            }
            guard inside else { continue }
            // A cover ever flagged (`FLAGGED_COVERS_ROUNDS_OWN_SIZE_ONLY`): a call larger than it only looks for a flag over
            // it. It is left to be judged at its own size (step 3b), which alone counts its rounds.
            if flaggedRoundsOwnSizeOnly && held[i].everFlagged && g.width * g.height < judgedArea.width * judgedArea.height {
                markIfFlagged(i, v, over: g, map: map); continue
            }
            _ = tally(i, v, over: g, map: map, img: img)
            talliedThisRun.insert(i)
        }
    }

    enum Tally { case flagged, vote, partial, none }

    /// Every entry a call judged clean (freshly, or from the exact-match cache) joins the round of every cover of the same
    /// window it lies over, not only the cover the call was for: the same entry, by pass and rectangle, on the same pixels
    /// (a change empties the rounds) is the same judgement. Covers that overlap then gather their clean judgements together
    /// instead of each judging the same borderline pictures again. A flag over a cover starts its count again here too.
    /// Counting still happens only in a call that spans the cover (`tally`).
    func share(_ v: FrameVerdict, target: JudgeTarget, map: CaptureMap, except: Int? = nil, skipping: Set<Int> = []) {
        let entries = v.regions.map { ($0, map.toGlobal($0.rect)) }
        for i in held.indices where i != except && !skipping.contains(i) && held[i].target == target {
            if v.coverWindow { held[i].clean = 0; held[i].round = []; held[i].everFlagged = true; continue }
            guard let g = held[i].missingSince == nil ? held[i].lastGlobal : nil else { continue }
            for (e, r) in entries where r.intersects(g) {
                if e.display != .clear && e.reason != .overload {
                    held[i].clean = 0; held[i].round = []; held[i].everFlagged = true
                    break
                }
                if ![.overload, .judgedEarlier, .rejudgeDue].contains(e.reason) { held[i].round.insert(EntryKey(pass: e.pass, rect: e.rect)) }
            }
        }
    }

    /// `share` knows a cover by where it stood after the last look. For a cover whose content moved in this look
    /// (`SCROLLED_COVERS_COUNT_INSIDE`) that is the old place, or its source's, so a flag that a call made to judge covers
    /// again (step 3b) found over where it stands now would pass it by, and from the next look a larger call could count
    /// it. This marks every such cover of the window the flag lies over, as the window's own call does.
    func markMovedIfFlagged(_ v: FrameVerdict, target: JudgeTarget, map: CaptureMap, skipping: Set<Int>,
                            _ snapshot: WindowSnapshot, _ visible: [JudgeTarget: [CGRect]]) {
        guard scrolledCoversCount else { return }
        for i in held.indices where !skipping.contains(i) && held[i].target == target && held[i].movedRun == runSerial {
            if let g = fullRect(held[i], snapshot, visible) { markIfFlagged(i, v, over: g, map: map) }
        }
    }

    /// The flag half of `tally`: when the call flagged anything over held cover `i` (standing at `g`), or the whole window,
    /// the cover is marked as once flagged and its count starts again. Returns whether it was.
    @discardableResult
    func markIfFlagged(_ i: Int, _ v: FrameVerdict, over g: CGRect, map: CaptureMap) -> Bool {
        guard v.coverWindow || v.regions.contains(where: { $0.display != .clear && $0.reason != .overload && map.toGlobal($0.rect).intersects(g) })
        else { return false }
        held[i].clean = 0; held[i].round = []; held[i].everFlagged = true
        return true
    }

    /// One judge call that included all of held cover `i` (standing at `g`). Any flag over it starts its count again.
    /// Otherwise every entry over it judged clean in this call (freshly, or from the exact-match cache) joins its round;
    /// entries left unjudged, or shown as judged earlier, do not. When every entry over it now is in its round, that is one
    /// clean judgement of every pixel it hides (SD-230): its count goes up and a new round starts. With budget enough for
    /// all of them in one call, this is exactly one clean judgement per call, as before.
    func tally(_ i: Int, _ v: FrameVerdict, over g: CGRect, map: CaptureMap, img: RGBAImage) -> Tally {
        if markIfFlagged(i, v, over: g, map: map) { return .flagged }
        let over = v.regions.filter { map.toGlobal($0.rect).intersects(g) }
        guard !over.isEmpty else { return .none }
        for e in over where ![.overload, .judgedEarlier, .rejudgeDue].contains(e.reason) { held[i].round.insert(EntryKey(pass: e.pass, rect: e.rect)) }
        guard over.allSatisfy({ held[i].round.contains(EntryKey(pass: $0.pass, rect: $0.rect)) }),
              !(map.toPixels(g).map { OwnCoverColours.shown(in: img, $0) } ?? true) else { return .partial }
        held[i].clean += 1
        held[i].round = []
        lastProgressAt = paceNow
        return .vote
    }

    /// Step 2 of "slowness covers more" (register ST-031): what a window has left unjudged for longer than
    /// `TIME_TO_COVER`. Every entry still unjudged in the call is covered plainly (not only blurred) until it is judged.
    /// Only those: the detector returns every entry a call did not judge as `overload` with its own rectangle (an
    /// unjudged whole pass is the whole call area), and everything else in the window was judged, freshly, from the cache,
    /// or on exactly these pixels before. (The rule was the whole window covered; on macOS 26 the Dock owns a window the
    /// size of the display, so that was the whole display, for minutes, over one small change.) To go back to the
    /// whole-window rule, return `[Held(target: target, rel: .null, whole: true, kind: .plain, clean: 0, fromOverload: true)]`.
    func slownessCovers(_ v: FrameVerdict, target: JudgeTarget, origin o: CGPoint, map: CaptureMap, callArea: CGRect) -> [Held] {
        v.regions.filter { $0.reason == .overload }.map { e in
            Held(target: target, rel: map.toGlobal(e.rect).offsetBy(dx: -o.x, dy: -o.y), whole: false, kind: .plain, clean: 0, fromOverload: true,
                 call: callArea.offsetBy(dx: -o.x, dy: -o.y))
        }
    }

    /// The work a call left for later (global points, cut to `within`, the call's area where its window shows): the
    /// rectangle of every entry it left unjudged (`overload`, a model failure included), and nothing else.
    ///
    /// It was the whole call area. After a full re-judge (`FULL_REJUDGE`) of a window the size of the display (the Dock's,
    /// on macOS 26), that kept every later call display-sized for as long as anything in it kept changing: each such call's
    /// whole pass was a new picture of the whole display, and when the budget did not reach it the whole display was
    /// covered, for as long as a page scrolled or a video played. Every entry left out of `pending` now was judged in this
    /// call (freshly, from the cache, or shown as judged before on exactly these pixels, which is the same display rule as
    /// before): nothing in it waits for anything. And `pending` decides only what is judged again sooner: what was left
    /// unjudged is held covered (or blurred) where it stands by `covers(from:)`, and that cover lifts only after its own
    /// clean rounds, whatever `pending` holds. A change after this frame is reported, or found by the pixel checks, as
    /// before.
    func leftUnjudged(_ v: FrameVerdict, map: CaptureMap, within area: CGRect) -> [CGRect] {
        let left = v.regions.filter { $0.reason == .overload }.map { map.toGlobal($0.rect).intersection(area) }.filter(\.hasArea)
        // A call that says it left something unjudged without saying where: all of it is judged again.
        return left.isEmpty ? [area] : left
    }

    /// Cuts every region cover to its window's bounds (or the display, for the display surface), so merging and moving
    /// with content never grow one past where its window can show anything. One left with nothing is dropped: no part of
    /// its window is there.
    func clipToTargets(_ snapshot: WindowSnapshot) {
        for i in held.indices.reversed() where !held[i].whole && present(held[i].target, snapshot) {
            let frame: CGRect
            if let b = snapshot.bounds(of: held[i].target) {
                frame = CGRect(origin: .zero, size: b.size).intersection(display.bounds.offsetBy(dx: -b.minX, dy: -b.minY))
            } else {
                frame = CGRect(origin: .zero, size: display.bounds.size)
            }
            let r = held[i].rel.intersection(frame)
            if let c = held[i].call { let cc = c.intersection(frame); held[i].call = cc.hasArea ? cc : nil }
            if r.hasArea { held[i].rel = r } else { held.remove(at: i) }
        }
    }

    /// Covers of the same target over exactly the same rectangle are one cover: they hide the same pixels and are judged
    /// by the same calls. Covers moving with scrolled content, the pieces they leave behind and the copies where their
    /// content went often land exactly on one another (half the covers held after a minute of scrolling a busy page), and
    /// each then took its own call at every round. They become one cover with the most cautious state of them all: the
    /// lowest clean count and only the round entries they all hold, the stronger kind, ever flagged if any was, counted inside
    /// a larger cover only if all could be, and judged again as soon as the first of them was due. It lifts no sooner than
    /// the last of them would have, and every pixel any of them hid stays hidden until then.
    func mergeDuplicates() {
        struct Place: Hashable { var target: JudgeTarget; var whole: Bool; var x, y, w, h: CGFloat }
        var first: [Place: Int] = [:]
        var drop: [Int] = []
        for i in held.indices {
            let h = held[i]
            let key = Place(target: h.target, whole: h.whole, x: h.whole ? 0 : h.rel.minX, y: h.whole ? 0 : h.rel.minY,
                            w: h.whole ? 0 : h.rel.width, h: h.whole ? 0 : h.rel.height)
            guard let j = first[key] else { first[key] = i; continue }
            var k = held[j]
            // A flag's cover (made neither for unjudged entries nor where content went) makes the one left a flag's too.
            if scrolledCoversCount && (k.madeForAFlag || h.madeForAFlag) { k.everFlagged = true }
            k.scrolledInto = k.scrolledInto || h.scrolledInto
            if let m = h.movedRun { k.movedRun = max(k.movedRun ?? m, m) }
            k.round = k.clean == h.clean ? k.round.intersection(h.round) : (k.clean < h.clean ? k.round : h.round)
            k.clean = min(k.clean, h.clean)
            k.kind = k.kind.stronger(h.kind)
            k.everFlagged = k.everFlagged || h.everFlagged
            k.fromOverload = k.fromOverload && h.fromOverload
            k.fromMotion = k.fromMotion || h.fromMotion
            if k.call != h.call { k.call = nil }
            if h.flaggedAt != nil && (k.flaggedAt == nil || (h.flaggedWhen ?? 0) < (k.flaggedWhen ?? 0)) { k.flaggedAt = h.flaggedAt; k.flaggedWhen = h.flaggedWhen }
            if let m = h.missingSince { k.missingSince = min(k.missingSince ?? m, m) }
            if k.lastGlobal == nil { k.lastGlobal = h.lastGlobal }
            held[j] = k
            drop.append(i)
        }
        for i in drop.reversed() { held.remove(at: i) }
    }

    func merge(_ n: Held) {
        // A cover for entries left unjudged goes into a cover that already holds all of it, or stands on its own: never
        // into the union of the two, which grew from 512-point slices to a cover of the whole window that could only lift
        // once every entry in the window had been judged again.
        if (n.fromOverload || n.fromMotion) && !n.whole {
            if let i = held.firstIndex(where: { $0.target == n.target && !$0.whole && $0.rel.insetBy(dx: -0.5, dy: -0.5).contains(n.rel) }) {
                held[i].kind = held[i].kind.stronger(n.kind)
                held[i].everFlagged = held[i].everFlagged || n.everFlagged
                // A copy of a cover whose content went here hides something new: the count starts again.
                if n.fromMotion {
                    held[i].clean = 0; held[i].round = []
                    if scrolledCoversCount { held[i].scrolledInto = true; held[i].movedRun = runSerial } else { held[i].everFlagged = true }
                }
            } else {
                held.append(n)
            }
            return
        }
        if let i = held.firstIndex(where: { $0.target == n.target && $0.whole == n.whole && (n.whole || $0.rel.intersects(n.rel)) }) {
            let rel = n.whole ? CGRect.null : held[i].rel.union(n.rel)
            // A cover for a flag starts the count again, as does one that makes the cover bigger. A cover for entries left
            // unjudged that it already holds all of changes nothing judged: its count and round stand (or a budget too
            // small for a busy window would start them again at every call, and nothing would ever lift).
            if !n.fromOverload || rel != held[i].rel { held[i].clean = 0; held[i].round = [] }
            if rel != held[i].rel || n.call != held[i].call { held[i].call = nil }
            held[i].rel = rel
            held[i].kind = held[i].kind.stronger(n.kind)
            if !n.fromOverload || n.everFlagged { held[i].everFlagged = true }
        } else {
            held.append(n)
        }
    }
}
