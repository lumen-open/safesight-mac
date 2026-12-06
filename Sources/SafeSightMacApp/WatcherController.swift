// SPDX-License-Identifier: Apache-2.0
// The watcher, glued together. Capture streams feed a frame queue; one serial judging queue runs the detector and
// the cover layer, one frame at a time with every display in turn; the main thread decides what every display shows
// and draws it (CoverCoordinator: a canvas for every display the OS lists, covered whole until judged, and every
// display covered the moment macOS announces a change). In the practice state there is no keeper, no shield, no
// heartbeat and no fault ladder (SD-223 (d)). Faults cover more; nothing here can lock the screen, log anyone out
// or send anything. For the Testing edition it also carries the edition's line to the covers and the repair card,
// lets the emergency quit take every cover down at once, and tells the stall watchdog whether a cover is up.
import AppKit
import DetectorCore
import SafeSightMacCapture
import SafeSightMacCover
import SafeSightMacWatcher
import Foundation
import SafeSightMacCore
#if SAFESIGHTMAC_LAB
import LabStandIn
#endif

final class WatcherController: CaptureSink, @unchecked Sendable {
    // Capture queues, the judging queue and the main thread.
    private let frames = FrameQueue()

    // Judging queue only.
    private let judgeQueue = DispatchQueue(label: Identifiers.Queue.judge, qos: .userInitiated)
    private var detector: Detector?
    private var pipelines: [UInt32: DisplayPipeline] = [:]
    /// The judged displays, counted on the main thread from the OS's display lists.
    private var judgedIDs: [UInt32] = []
    /// Per display: the stream generation its frames must have (raised by every display change).
    private var required: [UInt32: Int] = [:]

    // Main thread only.
    /// The presenter the coordinator draws with, watched for the stall watchdog.
    private let presenter: WatchedPresenter
    private let coordinator: CoverCoordinator
    /// Capture requests and reports between the coordinator and the stream scheduler (ready once the detector is).
    private let link: CaptureLink
    private var busySince: [UInt32: TimeInterval] = [:]
    /// What the frame being judged on each display shows unjudged (nil: the whole display), for covering it if judging
    /// it runs long.
    private var busyAreas: [UInt32: [CGRect]?] = [:]
    private var wholeSince: TimeInterval?
    private(set) var detectorFailed = false
    private(set) var running = false
    private let repairCard: RepairCard
    private var timer: Timer?
    var onChange: (() -> Void)?
    /// Told whether any cover may be up: before every drawing, and after it (the Testing edition's stall watchdog).
    @MainActor var onCoversShown: ((Bool) -> Void)? {
        get { presenter.onCoversShown }
        set { presenter.onCoversShown = newValue }
    }
    var repairActions: RepairCard.Actions?
    /// Told about every judged frame, on the main thread: the display, judging time and time from capture to the plan
    /// (ms), the plan, whether it was a "nothing changed" frame, and the pipeline's own counts for it (the Testing
    /// report's numbers).
    @MainActor var onJudged: ((UInt32, Double, Double, CoverPlan, Bool, PipelineTimings) -> Void)?
    /// Told about every update drawn, on the main thread (every display in it).
    @MainActor var onDrawn: (([CoverPlan]) -> Void)?
    /// What the presenter reports drawn (nothing, when every canvas is taken off): logged in lab builds, then `onDrawn`.
    @MainActor private func drawn(_ plans: [CoverPlan]) {
        #if SAFESIGHTMAC_LAB
        LabEventLog.shared.log(plans.isEmpty ? "draw removed" : "draw " + plans.map { p in
            "d=\(p.display.id) items=\(p.items.count) plain=\(p.plainCount) whole=\(p.wholeDisplay?.rawValue ?? "-") covered=\(String(format: "%.3f", LabEventLog.coveredShare(p))) hole=\(presenter.lastHoles.field(display: p.display.id)) rects=\(p.items.prefix(12).map { LabEventLog.rect($0.rect) }.joined(separator: ";"))"
        }.joined(separator: " | "))
        // The draw line lists 12 rectangles. When a display's plan has more, every one of them, on a line of its own,
        // whenever that list differs from the last one written for the display (`LabEventLog.allRects`).
        for p in plans where p.items.count > 12 {
            let all = LabEventLog.allRects(p.items.map(\.rect))
            if labDrawnAll[p.display.id] != all {
                labDrawnAll[p.display.id] = all
                LabEventLog.shared.log("drawall d=\(p.display.id) n=\(p.items.count) rects=\(all)")
            }
        }
        for p in plans where p.items.count <= 12 { labDrawnAll[p.display.id] = nil }
        if plans.isEmpty { labDrawnAll = [:] }
        labFlash.canvasChanged(at: ProcessInfo.processInfo.systemUptime)
        #endif
        onDrawn?(plans)
    }
    #if SAFESIGHTMAC_LAB
    /// The last full list of rectangles written per display (`drawall`), on the main thread.
    @MainActor private var labDrawnAll: [UInt32: String] = [:]
    /// Large changes: the window in front of each, and whether the frame differs from the last judged one at all.
    private let labFlash = LabFlashLog(ownPID: getpid())
    /// When each display's held covers were last written (`held`), and whether any were; under `labHeldLock`.
    private var labHeldAt: [UInt32: (at: TimeInterval, any: Bool)] = [:]
    private let labHeldLock = NSLock()
    /// Whether to write the display's held covers now: once a second while any is held, and once when none is left.
    private func labHeldDue(_ id: UInt32, now: TimeInterval, empty: Bool) -> Bool {
        labHeldLock.lock(); defer { labHeldLock.unlock() }
        let last = labHeldAt[id]
        if empty {
            guard last?.any == true else { return false }
            labHeldAt[id] = (now, false)
            return true
        }
        guard last == nil || last?.any == false || now - last!.at >= 1 else { return false }
        labHeldAt[id] = (now, true)
        return true
    }
    #endif
    /// Told on every timer tick that covers changes left waiting too long to be judged.
    @MainActor var onWaitingCover: (() -> Void)?
    /// Per display: the last frame's display and stream generation, and when it came; and frames captured by status.
    /// Written on the capture queues and read on the main thread, under `seenLock` (no hop to the main thread per frame).
    private let seenLock = NSLock()
    private var lastFrame: [UInt32: (display: DisplayDescriptor, generation: Int, at: TimeInterval)] = [:]
    private var captured: [String: Int] = [:]
    /// Frames captured so far, by the status the capture gave them (the Testing report's numbers).
    func capturedCounts() -> [String: Int] { seenLock.withLock { captured } }
    /// Displays whose pipeline still has something to judge on a still screen (main thread only).
    private var wantsLook: Set<UInt32> = []
    /// How often the watcher looks at a still screen while only covers wait to lift (main thread): once a second, and less
    /// often in Low Power Mode or when the Mac is hot. Covers stay up a little longer; nothing is shown sooner.
    @MainActor private(set) var energy = EnergyMode.full
    /// The same mode's look interval, for the judging queue (under `seenLock`): each pipeline looks at a still screen at
    /// the pace `LookPace` asks for, however often the capture sends "nothing changed" frames
    /// (`DisplayPipeline.stillLookPace`).
    private var lookEvery = EnergyMode.full.lookEvery
    /// The same mode, for the judging queue (under `seenLock`): the faster budget while covers lift is for full power only
    /// (`DisplayPipeline.energyMode`).
    private var judgingMode = EnergyMode.full
    /// Displays with new pictures left over to judge: looked at every tick, whatever the mode (main thread only).
    private var leftOver: Set<UInt32> = []
    /// What every display shows now: one plan per display the OS lists.
    /// The listed displays' plans (a display kept after it left is not one the owner works on: `listedShown`).
    @MainActor var plans: [CoverPlan] { coordinator.listedShown }

    let ownPID = getpid()

    @MainActor init(presenter: CoverPresenter) {
        self.repairCard = RepairCard()
        let watched = WatchedPresenter(presenter)
        self.presenter = watched
        let c = CoverCoordinator(presenter: watched, generations: GenerationCounter())
        self.coordinator = c
        // The link sets the coordinator's capture requests: every request carries a generation taken on this thread.
        self.link = CaptureLink(coordinator: c)
        coordinator.judging = { [weak self] judged, required in
            self?.judgeQueue.async { self?.setJudging(judged, required) }
        }
        coordinator.onShown = { [weak self] _ in self?.shownChanged() }
        watched.onDrawn = { [weak self] plans in self?.drawn(plans) }
        #if SAFESIGHTMAC_LAB
        // A hole opens on the drawing after its backing is up, which the presenter makes by itself: logged here, so the
        // log says whether a prompt's opening was ever cut (`coveredShare` does not count holes).
        watched.onHolesRedrawn = { h in
            let ids = Set((h.cut.union(h.shut)).map(\.display)).sorted()
            LabEventLog.shared.log("redraw " + (ids.isEmpty ? "hole=-" : ids.map { "d=\($0) hole=\(h.field(display: $0))" }.joined(separator: " | ")))
        }
        #endif
        coordinator.wake = { [weak self] delay in
            DispatchQueue.main.asyncAfter(deadline: .now() + delay + 0.01) { MainActor.assumeIsolated { self?.tick() } }
        }
    }

    /// The models folder: the app's own Resources/models (the shipped place in the practice state, SD-223 (b)). Default
    /// and Testing builds read models only from inside the app bundle. Lab builds only (never the Testing edition) may
    /// name another folder with `SAFESIGHTMAC_MODELS`, or use models/local in the working folder when the app has none.
    static func modelsFolder() -> URL {
        let inside = Bundle.main.resourceURL?.appendingPathComponent(Identifiers.File.modelsFolder) ?? Bundle.main.bundleURL.appendingPathComponent("Contents/Resources/" + Identifiers.File.modelsFolder)
        #if SAFESIGHTMAC_LAB && !SAFESIGHTMAC_TESTING
        if let p = ProcessInfo.processInfo.environment[Identifiers.Switch.models] { return URL(fileURLWithPath: p) }
        if FileManager.default.fileExists(atPath: inside.path) { return inside }
        return URL(fileURLWithPath: FileManager.default.currentDirectoryPath).appendingPathComponent(Identifiers.File.labLocalModels)
        #else
        return inside
        #endif
    }

    /// What the covers and the repair card carry besides the way out (the Testing edition's line).
    @MainActor var notice: CoverNotice? {
        get { presenter.notice }
        set { presenter.notice = newValue; repairCard.notice = newValue; coordinator.present(urgent: true) }
    }

    /// Waits, at most `timeout` seconds, for the judging queue to finish what it is doing. True when it did.
    func waitForJudging(timeout: TimeInterval) -> Bool {
        let done = DispatchSemaphore(value: 0)
        judgeQueue.async { done.signal() }
        return done.wait(timeout: .now() + timeout) == .success
    }

    /// Takes every cover and the repair card off the screen at once, without stopping anything (the emergency quit
    /// does this just before the app ends).
    @MainActor func hideEverything() {
        presenter.removeAll()
        coordinator.presenterCleared()
        repairCard.hide()
    }

    // MARK: Start, stop

    #if SAFESIGHTMAC_LAB
    /// Lab only: the last prompt check logged, so it is logged once per change.
    private var lastPromptCheck = ""
    /// Lab only: whether the window server's own overlays can be told apart inside the sandbox, and the windows above
    /// the covers (levels and rectangles only).
    func logOverlays(_ when: String) {
        LabEventLog.shared.log(when + " " + WindowList.overlayCheck() + " above=" + WindowList.snapshot().windows
            .filter { $0.layer >= CoverLevel.canvas && $0.ownerPID != ownPID }
            .map { "L\($0.layer)@\(LabEventLog.rect($0.bounds)) overlay=\($0.systemOverlay)" }.joined(separator: ",")
            + " " + WindowList.promptCheck())
    }
    #endif

    /// Covers every display whole at once, before any stream exists; loads the detector; then starts capture.
    @MainActor func start(rule: DetectorRule) {
        guard !running else { return }
        #if SAFESIGHTMAC_LAB
        logOverlays("start")
        #endif
        running = true
        detectorFailed = false
        frames.open()
        coordinator.start()
        link.attach(ScreenCaptureBackend(sink: self, ownPID: ownPID))
        startTimer()
        loadDetector(rule: rule)
        onChange?()
    }

    /// Stops capture and removes every cover. Used for Pause (practice state only) and Quit.
    @MainActor func stop() {
        running = false
        frames.close()
        seenLock.withLock { lastFrame = [:] }
        wantsLook = []; leftOver = []
        // Not waited for: anything the old streams still send carries a generation outranked when covering starts again.
        link.detach()
        judgeQueue.async { [weak self] in
            self?.pipelines.values.forEach { $0.reset() }
            self?.pipelines = [:]
        }
        timer?.invalidate(); timer = nil
        coordinator.stop()
        busySince = [:]; busyAreas = [:]; wholeSince = nil
        repairCard.hide()
        onChange?()
    }

    /// Try again: every display stays covered whole while capture (and the detector, if it failed) starts again.
    /// Unlike stopping and starting, no cover comes down in between.
    @MainActor func restart(rule: DetectorRule) {
        guard running else { start(rule: rule); return }
        detectorFailed = false
        busySince = [:]; busyAreas = [:]
        coordinator.restart()
        loadDetector(rule: rule)
        onChange?()
    }

    /// macOS announced a display change: every display is covered whole now, before the change is applied.
    @MainActor func displaysWillChange() { coordinator.willChange(.change) }

    /// A display change has been applied: the displays are read again, each is covered whole until judged, and capture
    /// restarts once the change has settled.
    @MainActor func displaysDidChange() { coordinator.didChange(.change) }

    /// macOS said a display was removed (not asleep): its canvas is not kept after it leaves the lists.
    @MainActor func displayRemoved(_ id: UInt32) { coordinator.displayRemoved(id) }
    @MainActor func displayAdded(_ id: UInt32) { coordinator.displayAdded(id) }

    /// The Mac or its displays are going to sleep, the session is going away, or the screen saver started: every display
    /// is covered whole until `resume` with the same reason (or, for the screen saver, any other hold's end or the owner
    /// seen using the Mac again).
    @MainActor func suspend(_ reason: HoldReason) { coordinator.willChange(reason) }

    /// The Mac or its displays woke, the session came back, or the screen saver stopped: as a display change, for that
    /// reason.
    @MainActor func resume(_ reason: HoldReason) { coordinator.didChange(reason) }

    /// macOS said the screen was locked or unlocked: the OS's own state is read now rather than at the next tick.
    @MainActor func lockMayHaveChanged() { coordinator.lockMayHaveChanged() }

    @MainActor func setEnergy(_ mode: EnergyMode) {
        energy = mode
        seenLock.withLock { lookEvery = mode.lookEvery; judgingMode = mode }
    }

    func setRule(_ rule: DetectorRule) { judgeQueue.async { [weak self] in self?.detector?.setRule(rule) } }

    /// Counts loads, so that only the latest one's outcome counts (main thread only).
    private var loadToken = 0
    /// A load whose warm-up ran past `WARM_UP_LIMIT` and is still going: if it ends well, covering starts after all.
    private let warmUp = WarmUpWatch()

    /// Loads the detector and warms its models up before anything is judged. Every display stays covered whole until
    /// it is ready: a load that fails, a warm-up that fails or one that runs past `Register.WARM_UP_LIMIT` is a
    /// detector failure, and the displays stay covered whole.
    @MainActor private func loadDetector(rule: DetectorRule) {
        link.ready = false
        loadToken += 1
        let token = loadToken
        judgeQueue.async { [weak self] in
            guard let self else { return }
            if self.detector == nil {
                let d: Detector
                do {
                    d = try WatcherModels.loadDetector(folder: Self.modelsFolder(), rule: rule)
                    #if SAFESIGHTMAC_LAB
                    // Lab builds only: the synthetic stand-in (a magenta and green checker) is flagged like an explicit
                    // picture, so the cover can be seen working through the real app without any explicit material.
                    d.standIn = CheckerStandIn()
                    #endif
                }
                catch { DispatchQueue.main.async { self.loadFailed(token) }; return }
                // A backstop on the main thread in case a model call itself does not come back.
                DispatchQueue.main.async { self.armWarmUpDeadline(token) }
                // The first load at a new place can take longer than `WARM_UP_LIMIT` while Core ML builds its cache (12.3 s
                // in the virtual Mac). Past the limit the main thread reports a failure (covered whole, the repair card);
                // a warm-up that still ends well within `WARM_UP_SLOW_LIMIT` then starts covering as "try again" would,
                // so a slow first load never leaves the displays covered for good. Nothing is judged or shown before.
                guard d.warmUp(limit: Register.WARM_UP_SLOW_LIMIT) else { DispatchQueue.main.async { self.loadFailed(token) }; return }
                self.detector = d
            } else {
                self.detector?.setRule(rule)
            }
            DispatchQueue.main.async {
                guard self.running, token == self.loadToken else { return }
                // Only a warm-up that ran past the limit and then ended well recovers by itself; any other failure stays.
                let wasFailed = self.detectorFailed
                guard self.warmUp.ready(token, detectorFailed: wasFailed) else { return }
                if wasFailed {
                    // Every hold stays (asleep, locked, another session): `restartNow` waits for them to end.
                    self.detectorFailed = false
                    self.coordinator.detectorRecovered()
                    self.onChange?()
                }
                self.link.ready = true
                self.coordinator.restartNow()
            }
        }
    }

    @MainActor private func loadFailed(_ token: Int) {
        guard token == loadToken else { return }
        warmUp.failed(token)
        reportDetectorFailure()
    }

    /// If the warm-up of load `token` has not finished a little after `WARM_UP_LIMIT`, the detector has failed.
    @MainActor private func armWarmUpDeadline(_ token: Int) {
        DispatchQueue.main.asyncAfter(deadline: .now() + Register.WARM_UP_LIMIT + 1) { [weak self] in
            guard let self, token == self.loadToken, !self.link.ready, !self.detectorFailed else { return }
            self.warmUp.deadlinePassed(token)
            self.reportDetectorFailure()
        }
    }

    @MainActor private func reportDetectorFailure() {
        guard running else { return }
        detectorFailed = true
        coordinator.detectorFailed()
        onChange?()
    }

    // MARK: CaptureSink (capture queues)

    func capture(_ frame: CapturedFrame) {
        let at = ProcessInfo.processInfo.systemUptime
        seenLock.withLock {
            lastFrame[frame.display.id] = (frame.display, frame.generation, at)
            captured[frame.status.rawValue, default: 0] += 1
        }
        #if SAFESIGHTMAC_LAB
        let area = frame.dirty?.reduce(0) { $0 + $1.w * $1.h }
        let box = frame.dirty?.reduce(CGRect.null) { $0.union(CGRect(x: $1.x, y: $1.y, width: $1.w, height: $1.h)) }
        LabEventLog.shared.log("cap d=\(frame.display.id) g=\(frame.generation) st=\(frame.status.rawValue) img=\(frame.image != nil) dirty=\(frame.dirty.map { String($0.count) } ?? "nil") px=\(area.map(String.init) ?? "-") box=\(box.map { $0.isNull ? "-" : LabEventLog.rect($0) } ?? "-")")
        for line in labFlash.lines(for: frame, now: at, windows: Self.labWindows) { LabEventLog.shared.log(line) }
        #endif
        if frames.offer(frame, now: ProcessInfo.processInfo.systemUptime) {
            judgeQueue.async { [weak self] in self?.judgeNext() }
        }
    }

    #if SAFESIGHTMAC_LAB
    /// The on-screen windows, front to back: numbers only (pid, layer, window number, bounds), never a name or title.
    private static func labWindows() -> [LabFlashLog.Window] {
        let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]] ?? []
        return list.compactMap { d in
            guard let pid = d[kCGWindowOwnerPID as String] as? Int32, let layer = d[kCGWindowLayer as String] as? Int,
                  let number = d[kCGWindowNumber as String] as? UInt32,
                  let b = d[kCGWindowBounds as String] as? NSDictionary,
                  let bounds = CGRect(dictionaryRepresentation: b as CFDictionary) else { return nil }
            return LabFlashLog.Window(pid: pid, layer: layer, number: number, bounds: bounds)
        }
    }
    #endif

    // MARK: Judging queue

    /// The judged displays and each display's required generation, from the main thread. A display whose generation
    /// was raised is covered whole until a frame of a new stream is judged; displays no longer judged are dropped.
    private func setJudging(_ judged: [UInt32], _ required: [UInt32: Int]) {
        judgedIDs = judged
        self.required = required
        let share = Register.JUDGEMENT_BUDGET / Double(max(1, judged.count))
        pipelines = pipelines.filter { judged.contains($0.key) }
        for (id, p) in pipelines {
            p.setBudgetShare(share)
            if let r = required[id], r > p.requiredGeneration { p.cover(because: .displayChanging, until: r) }
        }
    }

    /// Judges one frame, then lets every other display, and any other work waiting, have its turn.
    private func judgeNext() {
        guard let f = frames.next(windows: { WindowList.snapshot() }) else { return }
        judge(f)
        judgeQueue.async { [weak self] in self?.judgeNext() }
    }

    private func judge(_ f: CapturedFrame) {
        let id = f.display.id
        // Only judged displays, and only frames of a stream started since the display's last change.
        guard let det = detector, judgedIDs.contains(id), let need = required[id], f.generation >= need else { return }
        let p: DisplayPipeline
        if let existing = pipelines[id] {
            p = existing
        } else {
            p = DisplayPipeline(display: f.display, judger: det, budgetShare: Register.JUDGEMENT_BUDGET / Double(max(1, judgedIDs.count)),
                                ignoredPIDs: [ownPID])
            p.cover(because: .notYetJudged, until: need)
            pipelines[id] = p
        }
        p.stillLookPace = (Register.TICK, seenLock.withLock { lookEvery })
        p.energyMode = seenLock.withLock { judgingMode }
        let start = ProcessInfo.processInfo.systemUptime
        let unjudged = FrameQueue.unjudgedAreas(f)
        DispatchQueue.main.async { self.busySince[id] = start; self.busyAreas[id] = unjudged }
        // Plans handed out before judging ends (moved covers, cover-first blurs, fast flags) are drawn at once.
        // The pointer, in global points: the window under it and the pictures nearest it go first.
        let pointer = CGEvent(source: nil)?.location
        let generation = f.generation
        var plan = p.process(f, snapshot: f.windows ?? WindowList.snapshot(), now: start, pointer: pointer) { [weak self] early in
            #if SAFESIGHTMAC_LAB
            LabEventLog.shared.log("prov d=\(id) items=\(early.items.count) plain=\(early.plainCount) whole=\(early.wholeDisplay?.rawValue ?? "-")")
            #endif
            DispatchQueue.main.async { self?.coordinator.deliver(early, generation: generation) }
        }
        // Judging takes a while, and the window list the plan was made with was read before it began: a password
        // prompt's hole is made again from the list as it is now, so a prompt that went in the meantime is covered at
        // once (the covers check again just before drawing too).
        if !plan.promptHoles.isEmpty {
            let fresh = WindowList.snapshot()
            plan = fresh.readable ? p.refreshHoles(fresh) : p.cover(because: .windowListUnreadable)
        }
        let ended = ProcessInfo.processInfo.systemUptime
        #if SAFESIGHTMAC_LAB
        if f.status == .complete, let img = f.image, let map = f.map { labFlash.judged(id, image: img, map: map, generation: f.generation) }
        #endif
        let wants = p.needsAnotherLook, leftOver = p.looksEveryTick, timings = p.lastTimings, idle = f.status == .idle
        #if SAFESIGHTMAC_LAB
        do {
            let t = p.lastTimings, g = p.diagnostics
            let above = p.lastAbove.map { "L\($0.layer)@\(LabEventLog.rect($0.bounds))" } ?? "-"
            // A password prompt's hole (rectangles only), and once per change, what its owner checks found.
            let holes = plan.promptHoles.map { LabEventLog.rect($0) }.joined(separator: ",")
            if !holes.isEmpty || (f.windows ?? .empty).windows.contains(where: { $0.layer == PasswordPrompt.level }) {
                let check = WindowList.promptCheck()
                if check != lastPromptCheck { lastPromptCheck = check; LabEventLog.shared.log("prompt d=\(id) holes=[\(holes)] " + check) }
            }
            LabEventLog.shared.log("judge d=\(id) st=\(f.status.rawValue) dirty=\(f.dirty.map { String($0.count) } ?? "nil") ms=\(Int((ended - start) * 1000)) lat=\(Int((ended - f.time) * 1000)) items=\(plan.items.count) plain=\(plan.plainCount) whole=\(plan.wholeDisplay?.rawValue ?? "-") above=\(above) calls=\(t.calls) jd=\(t.judgements) ovl=\(t.overloaded) prov=\(t.provisionalMs.count) atOnce=\(t.blurredAtOnce) first=\(t.coveredFirst) fast=\(t.fastFlags) left=\(t.leftForLater) rechk=\(t.rechecks) held=\(g.heldPlain)/\(g.heldBlur)/\(g.heldWhole) pend=\(g.pending) tok=\(Int(g.tokens)) mpj=\(String(format: "%.1f", g.msPerJudgement)) est=\(Int(g.runEstimateMs)) over=\(g.overrunFrames)")
            // The covers judged again in this look (step 3b): each call, by kind, with its budget, how many
            // covers it judged, and why a cover had a call of its own. Counts and kinds only. The first 24 calls in full, then
            // the totals.
            let rk = p.lastRechecks
            if !rk.isEmpty {
                let each = rk.prefix(24).map { c in
                    "\(c.kind.rawValue):\(c.budget):\(c.members)\(c.reason.map { ":" + $0.rawValue } ?? "")"
                }.joined(separator: ",")
                LabEventLog.shared.log("rechk d=\(id) n=\(rk.count) under2=\(rk.filter { $0.budget < 2 }.count) calls=[\(each)]")
            }
            // Each call of step 3b in full (the first 24 of each kind): its area (frame pixels), its entries and how many of
            // them lie over its covers, of those how many were shown as judged earlier and how many left unjudged, the
            // judgements it was given and made, what the first entry it could not afford would have cost, and of the entries
            // over its largest cover (a group) or its cover how many are in that cover's round after it ("v": its count rose;
            // "s": it could afford no entry). Calls of one cover also say why it had one. Rectangles and counts only.
            func detail(_ c: DisplayPipeline.RecheckCall) -> String {
                let a = c.area.map { "\($0.x),\($0.y),\($0.w),\($0.h)" } ?? "-"
                return "\(a):\(c.entries):\(c.entriesOver):\(c.earlier):\(c.unjudged):\(c.budget):\(c.spent):\(c.nextCost):"
                    + "\(c.fill)/\(c.fillOf)\(c.voted ? "v" : "")\(c.short ? "s" : "")"
            }
            let groups = rk.filter { $0.kind == .group }, own = rk.filter { $0.kind != .group }
            if !groups.isEmpty {
                LabEventLog.shared.log("rgrp d=\(id) n=\(groups.count) calls=[\(groups.prefix(24).map(detail).joined(separator: ";"))]")
            }
            if !own.isEmpty {
                let each = own.prefix(24).map { "\($0.kind.rawValue):\(detail($0)):\($0.reason?.rawValue ?? "-")" }.joined(separator: ";")
                LabEventLog.shared.log("rown d=\(id) n=\(own.count) calls=[\(each)]")
            }
            // Every held cover, once a second while any is held (and once when the last one goes): where it last stood
            // (global points), its window, kind, clean count and round, seconds since what it hides last changed, and its
            // marks (`DisplayPipeline.HeldState`). Rectangles, counts and marks only.
            let states = p.heldStates(now: ended)
            if labHeldDue(id, now: ended, empty: states.isEmpty) {
                let each = states.map { h in
                    "\(h.rect.map(LabEventLog.rect) ?? "-"):w\(h.window.map(String.init) ?? "-"):\(h.kind.prefix(1)):\(h.clean):\(h.round):\(h.stillFor.map { String(Int($0)) } ?? "-"):\(h.marks)"
                }.joined(separator: ";")
                LabEventLog.shared.log("held d=\(id) n=\(states.count) covers=[\(each)]")
            }
        }
        #endif
        let judgeMs = (ended - start) * 1000, latencyMs = (ended - f.time) * 1000
        DispatchQueue.main.async {
            self.busySince[id] = nil; self.busyAreas[id] = nil
            if wants { self.wantsLook.insert(id) } else { self.wantsLook.remove(id) }
            if leftOver { self.leftOver.insert(id) } else { self.leftOver.remove(id) }
            self.coordinator.deliver(plan, generation: generation)
            self.onJudged?(id, judgeMs, latencyMs, plan, idle, timings)
        }
    }

    // MARK: Main thread

    /// Four times a second: judging that stalls on one frame, or frames left waiting, cover that display whole until
    /// it catches up (step 3 of "slowness covers more"); what is due runs; and the OS's display lists are read again,
    /// so a display change nobody announced is covered too.
    @MainActor private func startTimer() {
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: Register.TICK, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
    }

    @MainActor private func tick() {
        guard running else { return }
        let now = ProcessInfo.processInfo.systemUptime
        var stalled = Set(busySince.filter { now - $0.value > Register.JUDGING_STALL }.keys)
        for (id, waited) in frames.waiting(now: now) where waited > Register.JUDGING_STALL { stalled.insert(id) }
        // Changes left unjudged for `WAITING_FRAME_COVER` (a frame waiting its turn, or one whose judging runs long) are
        // covered until judged; where they cannot be told, the display is covered whole.
        let waiting = frames.waitingChanges(now: now, after: Register.WAITING_FRAME_COVER)
        stalled.formUnion(waiting.whole)
        var unjudged = waiting.areas
        for (id, since) in busySince where now - since >= Register.WAITING_FRAME_COVER {
            if let a = busyAreas[id] ?? nil { unjudged[id, default: []] += a } else { stalled.insert(id) }
        }
        #if SAFESIGHTMAC_LAB
        if !stalled.isEmpty || !unjudged.isEmpty {
            LabEventLog.shared.log("tick stalled=\(stalled.sorted()) unjudged=\(unjudged.mapValues(\.count)) busy=\(busySince.mapValues { Int((now - $0) * 1000) })")
        }
        #endif
        coordinator.tick(stalled: stalled, unjudged: unjudged)
        if !stalled.isEmpty || !unjudged.isEmpty { onWaitingCover?() }
        updateRepairCard(now: now)
        askForLooks(now: now)
    }

    /// A still screen sends no frames, but covers waiting to lift must still be judged again: for each display that has
    /// something left to judge, with no frame waiting or being judged and none for `energy.lookEvery`, a "nothing changed"
    /// frame of its current stream is queued, and judged on the last frame's pixels like any idle frame. It never carries
    /// pixels, so it can never replace a frame waiting to be judged, and a frame from an older stream is never judged.
    /// While a hold is on (asleep, locked, another session, a display change) no look is asked for (`LookPace`).
    @MainActor private func askForLooks(now: TimeInterval) {
        let waiting = Set(frames.waiting(now: now).keys)
        let offers: [(display: DisplayDescriptor, generation: Int)] = seenLock.withLock {
            let due = LookPace.due(now: now, mode: energy, wants: wantsLook, leftOver: leftOver, lastAt: lastFrame.mapValues(\.at),
                                   busy: Set(busySince.keys), waiting: waiting, holding: coordinator.coverage.hold != nil)
            for id in due.touched { lastFrame[id]?.at = now }
            return due.offered.sorted().compactMap { id in lastFrame[id].map { ($0.display, $0.generation) } }
        }
        for last in offers {
            let f = CapturedFrame(display: last.display, status: .idle, image: nil, map: nil, dirty: [], time: now, generation: last.generation)
            if frames.offer(f, now: now) { judgeQueue.async { [weak self] in self?.judgeNext() } }
        }
    }

    @MainActor private func shownChanged() {
        updateRepairCard(now: ProcessInfo.processInfo.systemUptime)
        onChange?()
    }

    /// The repair card: whenever a display has been covered whole for two seconds or more. It sits on a display
    /// that is covered whole, never on one the owner is working on.
    @MainActor private func updateRepairCard(now: TimeInterval) {
        // Only the listed displays: a canvas kept for a display that left never raises the card.
        let causes = coordinator.listedShown.compactMap(\.wholeDisplay)
        if causes.isEmpty { wholeSince = nil } else if wholeSince == nil { wholeSince = now }
        if running, let s = wholeSince, now - s >= 2, let actions = repairActions {
            let covered = coordinator.listedShown.filter { $0.wholeDisplay != nil }.map(\.display.id).sorted()
            repairCard.show(causes: causes.sorted { $0 == .notYetJudged ? false : $1 == .notYetJudged }, actions: actions,
                            on: RepairCard.display(covered: covered, main: CGMainDisplayID()))
        } else {
            repairCard.hide()
        }
    }
}
