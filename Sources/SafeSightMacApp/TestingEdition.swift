// SPDX-License-Identifier: Apache-2.0
// What the Testing edition adds to the app (docs/TESTING-EDITION.md). Compiled only into the Testing edition.
//
// - One copy at a time: a second copy says so and quits.
// - ⌃⌥⌘Q quits at once from anywhere, covers or not (EmergencyQuit). If another app holds the shortcut, every
//   line says to quit from the menu bar icon instead, the menu says whether another copy of the edition holds it,
//   and the app asks for it again every two seconds until it has it.
// - It checks and covers only inside the App Sandbox (Sandbox).
// - If its main thread stops answering while a cover is up (StallWatchdog), it asks for a new copy of itself and keeps
//   its covers up until the new copy's are on screen (Handover), at most three times in ten minutes; then it stays
//   ended. How the last run ended, when it was not quit (it came back, ended itself, stayed closed, or closed some other
//   way), is shown in the menu and the report (StallNote).
// - Quit, ⌃⌥⌘Q, Remove and a terminate signal end it for good; during a stall, ⌃⌥⌘Q is read off the main thread when it
//   can be (QuitKeyWatch), and log out, restart and shut down are read without it (SessionEnd).
// - Its line is on the menu bar item, the menu, the repair card, whole-window and whole-display covers, any cover
//   that hides half a display, and the "How it works" window.
// - "Remove SafeSight Mac Testing" clears its own settings and data (Removal) and says what macOS keeps.
#if SAFESIGHTMAC_TESTING
import AppKit
import Carbon.HIToolbox
import SafeSightMacCore
import SafeSightMacCover
import SafeSightMacTestingEdition
import SafeSightMacWatcher

@MainActor
final class TestingEditionApp {
    let sandboxed = Sandbox.isSandboxed()
    private var emergency: EmergencyQuit?
    private var stallWatchdog: StallWatchdog?
    private weak var watcher: WatcherController?
    private var layoutObserver: NSObjectProtocol?
    private var layoutTimer: Timer?
    /// The Testing report's numbers, from the moment covering starts; in memory only.
    private var stats = TestingStats()
    private let startedAt = ProcessInfo.processInfo.systemUptime
    private let cpuAtStart = TestingFacts.cpuSeconds()
    private var report: TestingReportWindow?
    /// How this run ends and how the last one did (RunEnding): made at launch, told when the owner quits.
    private var ending: RunEnding?
    /// How the last run ended, when its owner did not quit it: read once at launch from the notes it left (StallNote).
    private var lastRun: LastRun? { ending?.lastRun }
    /// This copy's side of a handover from a stuck copy, until it has said its covers are on screen.
    private var newCopy: Handover.NewCopy?
    /// A copy that took over: the stuck copy was still running 15 s after it answered (every display stays covered).
    private var oldCopyLingers = false
    private var quitKeys: QuitKeyWatch?
    private var terminateWatch: TerminateWatch?

    var shortcutWorks: Bool { emergency?.state.works ?? false }
    /// What macOS said about ⌃⌥⌘Q, read now (it changes when a retry succeeds), with whether another copy of the
    /// edition is running when something else holds it.
    var shortcutStatus: ShortcutStatus {
        let state = emergency?.state ?? .notRegistered
        let taken = state == .failed(OSStatus(eventHotKeyExistsErr))
        return ShortcutStatus.from(state, otherCopyRunning: taken && SingleCopy.anotherTestingCopyRunning(),
                                   existsError: Int32(eventHotKeyExistsErr))
    }

    /// At launch. False only when another copy is already running: this one has then said so and is ending.
    func launch(watcher: WatcherController) -> Bool {
        // Another copy running: this one goes on only if it takes over from a copy that is stuck at its end, which
        // answers the claim (Handover); otherwise it is a second copy, and says so.
        let others = SingleCopy.otherCopies()
        var claimed: Handover.Claim?
        if !others.isEmpty {
            if let c = Handover.Claim.take(in: StallNote.folder(), running: others) {
                switch c.awaitGo() {
                case .go?: claimed = c
                case .quit?:                         // its owner quit during the stall: nothing more to say, or do
                    StallNote.clearRunning()
                    exit(0)
                default: break
                }
            }
            guard claimed != nil else {
                showAlreadyRunning(ending: Handover.otherCopyIsEnding(Handover.leftover(in: StallNote.folder()), running: others))
                return false
            }
        }
        self.watcher = watcher
        // Taking over: the stuck copy's covers are on screen until it ends, and capture leaves out only this copy's own
        // windows. Nothing is judged, and every display stays covered whole, until it has ended (`takeOver`).
        if claimed != nil { watcher.waitForOtherCopy() }
        // The way out that needs nothing else: registered first, before anything can be covered.
        let e = EmergencyQuit { [weak self] in MainActor.assumeIsolated { self?.quitNow() } }
        e.register()
        emergency = e
        #if SAFESIGHTMAC_LAB
        // After the shortcut is registered, and reading it afresh each time: started before, it logged "not registered"
        // for the whole run.
        logReportEvery30s()
        LabEventLog.shared.log("shortcut " + shortcutStatus.reportText)
        #endif
        // The Q key moves with the keyboard layout (AZERTY, Dvorak): register again when the layout changes. macOS
        // holds back distributed notifications from an app that is not in front, and this one almost never is, so a
        // timer also looks every two seconds (a cheap comparison of the layout's name).
        layoutObserver = DistributedNotificationCenter.default().addObserver(
            forName: NSNotification.Name(kTISNotifySelectedKeyboardInputSourceChanged as String), object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.followLayout() }
        }
        let t = Timer(timeInterval: 2, repeats: true) { [weak self] _ in MainActor.assumeIsolated { self?.followLayout() } }
        RunLoop.main.add(t, forMode: .common)
        layoutTimer = t
        // How the last run ended, read before anything is written again: said in the menu and the report for this run.
        // Then this run's notes: the stall note opened, so the end needs only one plain write, and the running note
        // written, so the next launch can tell an end nobody chose. The backstop thread is made now and waits: the end
        // only wakes it, leaves the time for the next launch and ends the app, even if the note hangs. Covers go with
        // the app.
        let session = SessionEnd()
        let ending = RunEnding(claimed: claimed?.times ?? 0, sessionEnding: { session.isEnding() })
        self.ending = ending
        // A terminate signal stands a stall's handover down before the app ends (it ended at once before, too).
        terminateWatch = TerminateWatch { ending.terminated() }
        if let c = claimed { takeOver(c) }
        #if SAFESIGHTMAC_LAB
        LabEventLog.shared.log(String(format: "lastrun uptime=%.3f ", ProcessInfo.processInfo.systemUptime) + (lastRun?.reportText ?? "-"))
        if let c = claimed { LabEventLog.shared.log(String(format: "handover claimed from pid %d uptime=%.3f", c.stuckPID, ProcessInfo.processInfo.systemUptime)) }
        labStallOnRequest()
        #endif
        let keys = QuitKeyWatch { ending.quitKey() }
        keys.qKey.store(UInt16(truncatingIfNeeded: e.keyCode), ordering: .relaxed)
        quitKeys = keys
        let dog = StallWatchdog { ending.stalled() }
        dog.onSilence = { [weak keys] silent in keys?.mainThreadSilent(silent) }
        dog.start()
        stallWatchdog = dog
        watcher.onCoversShown = { [weak dog] shown in dog?.setCoverShown(shown) }
        watcher.notice = .testing(shortcut: shortcutWorks)
        watcher.onJudged = { [weak self] id, judgeMs, latencyMs, _, idle, t in
            self?.stats.record(display: id, judgeMs: judgeMs, latencyMs: latencyMs,
                               pass: .init(idle: idle, blurAtOnce: t.blurAtOnceFirings > 0, coveredFirst: t.coveredFirst,
                                           leftForLater: t.leftForLater, unjudged: t.overloaded, rechecks: t.rechecks))
        }
        // What was actually drawn, early plans included: the report counts what was on screen.
        watcher.onDrawn = { [weak self] plans in
            self?.stats.recordDrawn(plans.map { .init(display: $0.display.id, whole: $0.wholeDisplay?.rawValue, covers: $0.plainCount, blurs: $0.blurCount) })
            self?.newCopy?.drawn(whole: plans.filter { $0.wholeDisplay != nil }.map(\.display.id))
        }
        watcher.onWaitingCover = { [weak self] in self?.stats.recordWaitingCover() }
        return true
    }

    /// The Mac and this build, read once (hashing the app takes a moment); whether ⌃⌥⌘Q is this copy's, read now.
    private var factsOnce: TestingFacts?
    func currentFacts() -> TestingFacts {
        var f = factsOnce ?? TestingReportWindow.facts(shortcut: shortcutStatus)
        factsOnce = f
        f.shortcut = shortcutStatus
        f.lastRun = lastRun
        return f
    }

    /// Told when whether ⌃⌥⌘Q is this copy's changed (the menu bar item's words change with it).
    var onShortcutChanged: (() -> Void)?

    /// Registers ⌃⌥⌘Q again if the keyboard layout changed, or if it is not this copy's yet (something held it when
    /// this copy asked: an older copy still ending after an update, say), and keeps the covers' line truthful. Runs every
    /// two seconds and whenever the menu opens. The menu's Quit works whatever happens here.
    func followLayout() {
        guard let e = emergency else { return }
        let before = e.state.works
        let moved = e.followLayout()
        let retried = e.retryIfNeeded()
        if moved || retried { quitKeys?.qKey.store(UInt16(truncatingIfNeeded: e.keyCode), ordering: .relaxed) }
        guard moved || retried || e.state.works != before else { return }
        #if SAFESIGHTMAC_LAB
        LabEventLog.shared.log("shortcut " + shortcutStatus.reportText)
        #endif
        watcher?.notice = .testing(shortcut: shortcutWorks)
        onShortcutChanged?()
    }

    /// A copy that took over (`Handover.NewCopy`): once a drawing has covered every display macOS lists whole, it is
    /// pushed to the screen, and the window server's own list is read until it shows this copy's canvases on screen over
    /// every listed display; a few frames later the stuck copy is told it may end. Until then both copies' covers are
    /// up. If the list never shows them, nothing is said, and the stuck copy ends by its own wait. If its owner quit
    /// during the stall, this copy ends instead. Right after `ready`, ⌃⌥⌘Q is registered again (the stuck copy held it).
    private func takeOver(_ claim: Handover.Claim) {
        let stuck = claim.stuckPID
        // When the stuck copy started, read now: a pid taken by another process later starts at another time.
        let stuckStarted = Self.startTime(stuck)
        let ownID = Bundle.main.bundleIdentifier
        let n = Handover.NewCopy(
            claim: claim,
            listed: { Self.listedDisplays() },
            shown: {
                let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]] ?? []
                return Handover.canvasesShown(list, pid: getpid(), level: CoverLevel.canvas,
                                              displays: Self.listedDisplays().map { CGDisplayBounds($0) })
            },
            flush: { CATransaction.flush() },
            after: { delay, block in DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: block) },
            now: { ProcessInfo.processInfo.systemUptime },
            stuckAlive: { Handover.stuckCopyStillThere(stuck, Self.look(stuck), ownBundleID: ownID, startedAt: stuckStarted) },
            quit: { [weak self] in
                self?.quitting()
                exit(0)
            },
            onReady: { [weak self] late, reads in
                if late { self?.ending?.cameBackLate() }
                #if SAFESIGHTMAC_LAB
                LabEventLog.shared.log(String(format: "handover ready late=%d reads=%d uptime=%.3f", late ? 1 : 0, reads,
                                              ProcessInfo.processInfo.systemUptime))
                #endif
            },
            shortcut: { [weak self] in
                guard let self else { return true }
                self.followLayout()
                return self.shortcutWorks
            },
            onStuckGone: { [weak self] in
                #if SAFESIGHTMAC_LAB
                LabEventLog.shared.log(String(format: "handover stuck copy gone uptime=%.3f", ProcessInfo.processInfo.systemUptime))
                #endif
                self?.oldCopyLingers = false
                self?.watcher?.otherCopyGone()
            },
            onStuckLingers: { [weak self] in
                #if SAFESIGHTMAC_LAB
                LabEventLog.shared.log("handover stuck copy still running after 15 s: every display stays covered")
                #endif
                self?.oldCopyLingers = true
                self?.onShortcutChanged?()
            },
            onGaveUp: { [weak self] in self?.ending?.cameBackLate() })
        newCopy = n
        n.start()
    }

    /// One look at the stuck copy (Handover.stuckCopyStillThere decides): whether the kernel still knows its pid
    /// (`getpgid` fails with ESRCH once it is gone; getpgid(2) lists no other error), what Launch Services says of it,
    /// when it started, and which pids own windows on screen.
    private static func look(_ pid: pid_t) -> Handover.StuckLook {
        let known = getpgid(pid) != -1
        let gone = !known && errno == ESRCH
        let app = NSRunningApplication(processIdentifier: pid)
        let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]]
        return Handover.StuckLook(kernel: known ? .known : gone ? .gone : .unsure,
                                  listed: app.map { !$0.isTerminated } ?? false, bundleID: app?.bundleIdentifier,
                                  startTime: startTime(pid),
                                  windowOwners: list?.compactMap { ($0[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value })
    }

    /// When the process with this pid started, in microseconds since 1970 (`sysctl` KERN_PROC_PID), or nil.
    private static func startTime(_ pid: pid_t) -> Int64? {
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        guard sysctl(&mib, 4, &info, &size, nil, 0) == 0, size >= MemoryLayout<kinfo_proc>.stride,
              info.kp_proc.p_pid == pid else { return nil }
        let t = info.kp_proc.p_un.__p_starttime
        return Int64(t.tv_sec) * 1_000_000 + Int64(t.tv_usec)
    }

    /// The displays macOS lists as active now.
    private static func listedDisplays() -> [UInt32] {
        var ids = [CGDirectDisplayID](repeating: 0, count: 16)
        var n: UInt32 = 0
        guard CGGetActiveDisplayList(16, &ids, &n) == .success else { return [] }
        return Array(ids.prefix(Int(n)))
    }

    /// ⌃⌥⌘Q: covers off, and the app ends at once. It does not wait for anything that could be stuck; macOS removes
    /// every window of an ended app, covers included.
    func quitNow() {
        quitting()
        watcher?.hideEverything()
        _exit(0)
    }

    /// The owner is quitting (the menu, the repair card, ⌃⌥⌘Q, Remove, or macOS at log out): the running note is
    /// emptied, so the next launch says nothing about this run. First thing on every way to quit.
    func quitting() { ending?.quitting() }

    #if SAFESIGHTMAC_LAB
    /// LAB ONLY (never in a release or Testing build): holds the main thread for 30 s when the lab's test script asks
    /// (a distributed notification), so a live run can time how the app hands over after a stall. Logged first.
    private var labStallObserver: NSObjectProtocol?
    private static let labStallRequest = "safesightmac.lab.stall-main-thread"
    private func labStallOnRequest() {
        labStallObserver = DistributedNotificationCenter.default().addObserver(
            forName: NSNotification.Name(Self.labStallRequest), object: nil, queue: .main) { _ in
            LabEventLog.shared.log(String(format: "lab stall main thread 30 s uptime=%.3f", ProcessInfo.processInfo.systemUptime))
            Thread.sleep(forTimeInterval: 30)
            LabEventLog.shared.log("lab stall over")
        }
    }
    #endif

    /// The menu bar item: the icon, the word "Testing", and the edition's line as its tooltip and spoken label.
    func label(_ button: NSStatusBarButton, status: String) {
        let line = AppText.testingLine(shortcut: shortcutWorks)
        button.title = AppText.testingBadge
        button.imagePosition = .imageLeading
        button.toolTip = line
        button.setAccessibilityLabel(AppText.testingName + ". " + line + " " + status)
    }

    /// The top of the menu: the edition's line, what the edition is, and a note when ⌃⌥⌘Q is not this copy's.
    func menuHeader() -> [NSMenuItem] {
        let d = NSApp.delegate as? AppDelegate
        var items: [NSMenuItem] = []
        if let d {
            items.append(d.label(AppText.testingLine(shortcut: shortcutWorks), bold: true))
            items.append(d.note(AppText.testingDetail))
            if !shortcutWorks {
                items.append(d.note(shortcutStatus == .takenByAnotherCopy ? AppText.testingShortcutOtherCopy : AppText.testingShortcutTaken))
            }
            if let last = lastRun {
                items.append(d.note(last.menuText { DateFormatter.localizedString(from: $0, dateStyle: .medium, timeStyle: .short) }))
            }
            if oldCopyLingers { items.append(d.note(AppText.testingWaitingForOldCopy)) }
        }
        return items
    }

    #if SAFESIGHTMAC_LAB
    /// Lab only: the Testing report's text, as the window would show it, in the lab event log every 30 s (numbers only), so
    /// a test can compare it with what was drawn without reading the screen.
    private var reportLogTimer: Timer?
    func logReportEvery30s() {
        let t = Timer(timeInterval: 30, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                if let w = self.watcher { self.stats.setCaptured(w.capturedCounts()) }
                let facts = self.currentFacts()
                let text = TestingReport.text(facts: facts, stats: self.stats, running: ProcessInfo.processInfo.systemUptime - self.startedAt,
                                              cpu: TestingFacts.cpuSeconds() - self.cpuAtStart, note: "", power: TestingFacts.power())
                LabEventLog.shared.log("report " + text.replacingOccurrences(of: "\n", with: " // "))
            }
        }
        RunLoop.main.add(t, forMode: .common)
        reportLogTimer = t
    }
    #endif

    /// The Testing report window: numbers to copy by hand, and the helper's note.
    func showReport() {
        let w = report ?? TestingReportWindow { [weak self] note in
            guard let self else { return "" }
            if let w = self.watcher { self.stats.setCaptured(w.capturedCounts()) }
            // Read each time the text is made: whether ⌃⌥⌘Q is this copy's can change while the window is open.
            let facts = self.currentFacts()
            return TestingReport.text(facts: facts, stats: self.stats, running: ProcessInfo.processInfo.systemUptime - self.startedAt,
                                      cpu: TestingFacts.cpuSeconds() - self.cpuAtStart, note: note,
                                      power: TestingFacts.power())
        }
        report = w
        w.show()
    }

    /// Shows ⌃⌥⌘Q beside Quit, when the shortcut is this copy's.
    func showShortcut(on item: NSMenuItem) {
        guard shortcutWorks else { return }
        item.keyEquivalent = "q"
        item.keyEquivalentModifierMask = [.control, .option, .command]
    }

    /// "Remove SafeSight Mac Testing". Stops covering, waits briefly for judging to finish, removes the app's own
    /// settings and data, says what macOS keeps and how to remove it, and quits.
    func removeEverything(watcher: WatcherController) {
        quitting()
        watcher.stop()
        _ = watcher.waitForJudging(timeout: 3)
        stallWatchdog?.stop()
        layoutTimer?.invalidate()
        let id = Bundle.main.bundleIdentifier ?? ""
        if !id.isEmpty { Removal.run(bundleID: id) }
        let a = NSAlert()
        a.messageText = AppText.testingRemovedTitle
        a.informativeText = AppText.testingRemovedDetail
        a.addButton(withTitle: AppText.testingRemovedOpenSettings)
        a.addButton(withTitle: AppText.testingRemovedShowApp)
        a.addButton(withTitle: AppText.testingRemovedDone)
        switch Self.showAboveCovers(a) {
        case .alertFirstButtonReturn: AppDelegate.openScreenRecordingSettings()
        case .alertSecondButtonReturn: NSWorkspace.shared.activateFileViewerSelecting([Bundle.main.bundleURL])
        default: break
        }
        // Once more, for anything written while the message was up (judging that had not finished, AppKit's own
        // settings), then end without AppKit's quitting steps, so nothing is written after it.
        if !id.isEmpty { Removal.run(bundleID: id) }
        exit(0)
    }

    /// The second copy's message, in a panel of its own at the level above covers (the first copy's covers may be
    /// up). Not an NSAlert: running one modally may set its own window level, below the covers. This copy ends when
    /// the button is clicked, or after 30 seconds on its own.
    private var alreadyRunning: NSPanel?
    private func showAlreadyRunning(ending: Bool) {
        let p = NSPanel(contentRect: CGRect(x: 0, y: 0, width: 420, height: 120), styleMask: [.titled], backing: .buffered, defer: false)
        p.title = AppText.testingName
        p.isRestorable = false
        p.level = CoverLevels.appAbove
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        let text = NSTextField(wrappingLabelWithString: ending ? AppText.testingOtherCopyEnding : AppText.testingAlreadyRunning)
        text.frame = CGRect(x: 20, y: 56, width: 380, height: 44)
        let button = NSButton(title: AppText.testingRemovedDone, target: nil, action: nil)
        button.frame = CGRect(x: 310, y: 14, width: 90, height: 32)
        button.bezelStyle = .push
        button.keyEquivalent = "\r"
        button.target = QuitTarget.shared
        button.action = #selector(QuitTarget.quit)
        p.contentView?.addSubview(text)
        p.contentView?.addSubview(button)
        p.center()
        NSApp.activate()
        p.orderFrontRegardless()
        p.makeKey()
        alreadyRunning = p
        Timer.scheduledTimer(withTimeInterval: 30, repeats: false) { _ in exit(0) }
    }

    /// Shows an alert in front, above every cover (covers sit at the screen-saver level, above ordinary alerts).
    @discardableResult
    static func showAboveCovers(_ a: NSAlert) -> NSApplication.ModalResponse {
        NSApp.activate()
        a.layout()
        a.window.level = CoverLevels.appAbove
        return a.runModal()
    }
}
/// Ends the second copy when its message is dismissed.
final class QuitTarget: NSObject {
    static let shared = QuitTarget()
    @objc func quit() { exit(0) }
}
#endif
