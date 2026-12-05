// SPDX-License-Identifier: Apache-2.0
// Register constants the cover layer uses (register section 5), by their register names.
// Values marked "proposal" are set by a hands-on test later; none here is measured end to end.
import Foundation

public enum Register {
    /// `VIDEO_VOTE`: a covered region lifts only after this many clean judgements in a row of the same
    /// region, video or still (SD-230). As built.
    public static let VIDEO_VOTE = 4
    /// `TIME_TO_COVER`: 0.5 s, the mark for one new picture on an otherwise still screen. Proposal (ST-031).
    /// It also stays the step-2 rule: in a window left with unjudged entries this long, what is still unjudged is covered
    /// plainly (no longer only blurred) until it is judged.
    public static let TIME_TO_COVER: TimeInterval = 0.5
    /// The owner's goal (18 November 2026), tighter than `TIME_TO_COVER`: about 0.1 s from a new picture to
    /// its cover. Not a register value. When judging a window's new pictures would take longer than this, they
    /// are blurred first and shown when cleared (cover first).
    public static let COVER_GOAL: TimeInterval = 0.1
    /// `FULL_REJUDGE` for show-first: every window is re-judged in full at least this often. Proposal (ST-038).
    public static let FULL_REJUDGE_SHOW_FIRST: TimeInterval = 30
    /// `JUDGEMENT_BUDGET`: sustained model judgements per second, shared equally among displays. Proposal (ST-038).
    public static let JUDGEMENT_BUDGET: Double = 40
    /// `DETECTOR_CALL_CAP`: at most this many judgements in one call. As built.
    public static let DETECTOR_CALL_CAP = 400
    /// `JUDGEMENT_BURST`: the bucket depth. Not yet set by the register (ST-038); the working value is
    /// `DETECTOR_CALL_CAP`, so one full call can always be afforded from a full bucket.
    public static let JUDGEMENT_BURST: Double = Double(DETECTOR_CALL_CAP)
    /// `DISPLAYS_MAX`: judged displays the watcher handles inside its memory budget. Proposal: two on an
    /// 8 GB Mac (ST-039). Displays beyond it are covered whole.
    public static let DISPLAYS_MAX = 2
    /// How long judging may stall on one frame before the display is covered whole (step 3 of
    /// "slowness covers more"). Not in the register; a working value for step 1, tied to ST-038.
    public static let JUDGING_STALL: TimeInterval = 5
    /// How long content judged and shown before may stay in sight, unchanged, while it waits to be judged again for want
    /// of budget or time (`dueAgain`); after that it is covered until judged, as before. One full re-judge cycle
    /// (`FULL_REJUDGE_SHOW_FIRST`). The founder ruled 5 s (`JUDGING_STALL`) on 4 December 2026; 30 s was decided by
    /// Claude under the latitude the founder gave that day, after the replay of the sixth live run, and is reversible here.
    /// Anything that changes is covered as before, whatever this is. Not in the register; a working value.
    public static let KEPT_WHILE_JUDGED_AGAIN: TimeInterval = 30
    /// A cover whose window has gone from the window list stays where it last stood until that place is judged clean
    /// `VIDEO_VOTE` times, or until the window has been gone this long and the place has been judged clean
    /// `WINDOW_GONE_VOTE` times since it went (judgements from before it went never count). Not in the register;
    /// working values.
    public static let WINDOW_GONE: TimeInterval = 1
    public static let WINDOW_GONE_VOTE = 2
    /// How long one frame may be judged for (one `process` call). Parts of the frame not reached by then are blurred
    /// and judged in the next call, so one busy frame cannot hold up the other display's frames or leave new pictures
    /// sharp for long. Not in the register; a working value, tied to ST-038.
    public static let JUDGE_CALL_WALL: TimeInterval = 0.25
    /// A display's frame left waiting this long has its changed areas covered until it is judged (`TIME_TO_COVER`).
    public static let WAITING_FRAME_COVER: TimeInterval = TIME_TO_COVER
    /// How often the changed areas a frame reports are checked against its pixels (a comparison of every row outside
    /// them with the last frame's). Not in the register; a working value.
    public static let DIRTY_CHECK_EVERY: TimeInterval = 1
    /// After this many frames in a row judged slower than `COVER_GOAL` (from the first), the pictures in each new frame's
    /// changed parts are blurred before judging. Not in the register; a working value.
    public static let OVERRUN_FRAMES = 1
    /// A cover judged on its own and found flagged on a place that has not changed is judged again this often (a
    /// borderline place is not covered for good). Not in the register; a working value.
    public static let RECHECK_FLAGGED_EVERY: TimeInterval = 3
    /// The founder's decision of 5 December 2026: a plain cover made where scrolled content went, or one that a copy of
    /// scrolled content merged into, that no picture ever flagged, may be counted by a larger call (as a cover for entries
    /// left unjudged is), and grouped with other such covers, instead of each being judged at its own size every round.
    /// It needs the same four clean rounds, each of every pixel it hides; any change under it starts them again; it is not
    /// counted in the look its content moved in; any flag over it makes it a flag's cover again. False: the rules before.
    public static let SCROLLED_COVERS_COUNT_INSIDE = true
    /// A cover ever flagged has its clean rounds only from calls of its own size: a call larger than it (its window's call
    /// over a changed area, or the full re-judge `FULL_REJUDGE_SHOW_FIRST`) still starts its count again on a flag over it,
    /// but never counts a round for it. A tightening found in review on 5 December 2026: before it, a window's call that
    /// held all of such a cover counted a round for it. False: the rule before.
    public static let FLAGGED_COVERS_ROUNDS_OWN_SIZE_ONLY = true
    /// A cover of a window that left the window list whose call could afford no entry is not judged again until something
    /// under it changes, a call judges an entry inside it (which the cache may then give its own call), or its turn comes
    /// (step 3b). Such covers take turns, served longest ago first: the cover whose turn it is gets a share of
    /// what comes in set aside for it, and is judged once that and the bucket hold at least the entry its last call could
    /// not afford. A cover not left out is judged as before, except that once one such call in a look could afford no entry,
    /// no other is made in that look with less than the cheapest entry (one a look still finds what the cache holds for
    /// its cover). Nothing about what a cover needs to lift changes: only the
    /// order and the share of the budget. False: the rule before, every such cover judged at every look
    /// with what the bucket held.
    public static let GONE_WINDOW_COVERS_TAKE_TURNS = true
    /// A call of step 3b over a group of covers judges only the entries that touch a cover of its window, and the call's
    /// whole pass. Every entry over any cover is still judged, so each cover's round rests on the same entries as before
    /// (every entry over it judged clean in that call, the whole pass over the call's area among them); what is left out
    /// is the entries beside the covers, content already judged and shown, which the window's own calls and the full
    /// re-judge (`FULL_REJUDGE_SHOW_FIRST`) judge again as before. False: the rule before, every entry of the call's area.
    public static let GROUP_CALLS_JUDGE_ONLY_OVER_COVERS = true
    /// How long the models may take to warm up when the detector loads (`Detector.warmUp`), every display covered whole
    /// meanwhile. Past it, the detector counts as failed: the displays stay covered whole and the repair card offers to
    /// try again. Not in the register; a working value, well above the measured warm-up (spec/detector-contract.md).
    public static let WARM_UP_LIMIT: TimeInterval = 10
    /// How long a warm-up past `WARM_UP_LIMIT` may still end well. The first load at a new place builds Core ML's cache
    /// (12.3 s in a virtual Mac): past `WARM_UP_LIMIT` the displays are covered whole as for a failure, and if the warm-up
    /// then ends well within this, covering starts as after "try again". Not in the register; a working value.
    public static let WARM_UP_SLOW_LIMIT: TimeInterval = 120
    /// The watcher's quarter-second check on the main thread: judging that stalls, frames left waiting, the OS's display
    /// lists and session state (a change nobody announced, the lock screen), and the looks at a still screen. It is the
    /// one timer that runs at a settled screen; it backs up the OS's own notices and is kept at this rate in every energy
    /// mode. Not in the register; a working value.
    public static let TICK: TimeInterval = 0.25
}
