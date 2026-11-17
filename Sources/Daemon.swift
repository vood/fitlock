import AppKit
import SwiftUI

/// Menu-bar agent. Steps on the tracker add work time to a balance, using the laptop spends it,
/// and the LockScreen goes up when the balance runs out.
final class Daemon: NSObject, NSApplicationDelegate {
    private var config = Config.load()
    private var state = State.load()
    private lazy var health = Health(config: config)
    private let lock = LockScreen()
    private var statusItem: NSStatusItem!
    private var menu: NSMenu!
    private let panel = PanelModel()
    private let popover = NSPopover()
    private var tick: Timer?
    private let work = DispatchQueue(label: "fitlock.poll")

    private var lastTickAt = Date()
    private var lastPoll: Date = .distantPast
    private var lastSave = Date()
    private var lastSample: Date = .distantPast
    private var polling = false
    private var lockWhenPolled = false
    private var retryLockAfter: Date = .distantPast
    private var needsReconnect = false
    private var lastError: String?
    private var buckets: [StepBucket] = []
    private var stats = DayStats()
    private var lastStats: Date = .distantPast
    private var fetchingStats = false

    private var morning: MorningModel?
    private let planning = DispatchQueue(label: "fitlock.plan")
    private var planningNow = false
    private var lastPlanTry = Date()

    /// Calendar meetings around now, refreshed every five minutes and once more before any lock.
    private var meetings: [DateInterval] = []
    private var lastMeetingFetch: Date = .distantPast
    private var fetchingMeetings = false
    /// False until the calendar has answered once, so a restart during a meeting does not flash a saved lock.
    private var meetingsKnown = false
    private var liveMeeting: (at: Date, reason: String?) = (.distantPast, nil)
    /// What is being kept off the screen because of a meeting, for one log line per meeting.
    private var waiting: Set<String> = []

    private var canLock: Bool { health.isConnected && !needsReconnect }
    /// A lock that walking lifts is in force. During a meeting it is in force but off the screen.
    private var stepLocked: Bool { state.lockedSince != nil }

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        menu = buildMenu()
        if let button = statusItem.button {
            button.target = self
            button.action = #selector(statusClicked)
            button.sendAction(on: [.leftMouseUp, .rightMouseUp])
        }
        popover.behavior = .transient
        let host = NSHostingController(rootView: PanelView(model: panel))
        host.sizingOptions = [.preferredContentSize]
        popover.contentViewController = host
        panel.onLockNow = { [weak self] in self?.popover.performClose(nil); self?.lockNow() }

        lock.emergencyPhrase = config.emergencyPhrase
        lock.onEmergencyPhrase = { [weak self] in
            guard let self else { return }
            Log.write("emergency unlock used")
            if self.morning != nil { return self.finishMorning(list: nil) }
            self.state.balance = max(self.state.balance, Double(self.config.minUnlockSteps) * self.config.secondsPerStep)
            self.unlock(reason: "emergency unlock")
        }
        state.balance = min(state.balance, config.cap)
        Log.write("fitlock started; \(Int(config.stepsPerHour)) steps/hour, cap \(config.maxBankedHours)h, balance \(formatSpan(state.balance)), connected=\(health.isConnected)")
        // A lock left from before a long break is not raised again; one from just now comes
        // back on the first tick, once the calendar has said whether a meeting is on.
        let away = Date().timeIntervalSince1970 - state.lastActive
        if state.lockedSince != nil && away >= config.resetAfterHours * 3600 {
            freshStart(away: away)
            state.lastActive = Date().timeIntervalSince1970
        }
        refreshMeetings()
        // The ritual begins the morning after it is first installed, not in the middle of today.
        if state.ritualDay == nil { state.ritualDay = Morning.day(Date(), fromHour: config.morningFromHour); state.save() }

        tick = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in self?.onTick() }
        RunLoop.main.add(tick!, forMode: .common)
        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: .main
        ) { [weak self] _ in self?.lastPoll = .distantPast; self?.onTick() }
        onTick()
    }

    func applicationWillTerminate(_ notification: Notification) { state.save() }

    // MARK: - Menu bar

    private func buildMenu() -> NSMenu {
        let m = NSMenu()
        m.addItem(withTitle: "Lock now", action: #selector(lockNow), keyEquivalent: "").target = self
        m.addItem(withTitle: "Reload config", action: #selector(reloadConfig), keyEquivalent: "").target = self
        m.addItem(.separator())
        m.addItem(withTitle: "Quit", action: #selector(quit), keyEquivalent: "").target = self
        return m
    }

    @objc private func statusClicked() {
        if NSApp.currentEvent?.type == .rightMouseUp {
            statusItem.menu = menu
            statusItem.button?.performClick(nil)
            statusItem.menu = nil
        } else if popover.isShown {
            popover.performClose(nil)
        } else {
            showPanel()
        }
    }

    private func showPanel() {
        guard let button = statusItem.button, !lock.isShowing else { return }
        refreshPanel()
        // Size the popover before it opens, or it grows upward past the top of the screen.
        if let view = popover.contentViewController?.view {
            view.layoutSubtreeIfNeeded()
            popover.contentSize = view.fittingSize
        }
        NSApp.activate(ignoringOtherApps: true)
        popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
        lastPoll = .distantPast
    }

    private func refreshPanel() {
        panel.apply(config: config, state: state, buckets: buckets, connected: canLock)
        panel.stats = stats
        // Sleep and the daily numbers change slowly: refetch at most every five minutes, only while shown.
        guard !fetchingStats, health.isConnected, Date().timeIntervalSince(lastStats) >= 300 else { return }
        fetchingStats = true
        let health = self.health
        work.async {
            let fresh = health.dayStats()
            DispatchQueue.main.async {
                self.fetchingStats = false; self.lastStats = Date()
                self.stats = fresh; self.panel.stats = fresh
            }
        }
    }

    @objc private func lockNow() { if !lock.isShowing && !stepLocked { engageLock() } }
    @objc private func quit() { if !lock.isShowing { NSApp.terminate(nil) } }
    @objc private func reloadConfig() {
        config = Config.load(); health = Health(config: config); lock.emergencyPhrase = config.emergencyPhrase
        needsReconnect = false
        state.balance = min(state.balance, config.cap)
        Log.write("config reloaded")
    }

    // MARK: - Loop

    /// True when nobody has touched the keyboard or mouse for a while: the balance is not spent then.
    private var isIdle: Bool {
        guard let anyInput = CGEventType(rawValue: ~0) else { return false }
        return CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: anyInput) > config.idleMinutes * 60
    }

    private func onTick() {
        let now = Date()
        let elapsed = now.timeIntervalSince(lastTickAt)
        lastTickAt = now

        if FileManager.default.fileExists(atPath: Paths.lockTrigger.path) {
            try? FileManager.default.removeItem(at: Paths.lockTrigger)
            lockNow()
        }
        // Test homes only: a file stands in for a click on the lock screen's emergency unlock.
        if ProcessInfo.processInfo.environment["FITLOCK_HOME"] != nil,
           FileManager.default.fileExists(atPath: Paths.stateDir.appendingPathComponent("test-emergency").path) {
            try? FileManager.default.removeItem(at: Paths.stateDir.appendingPathComponent("test-emergency"))
            if lock.isShowing { lock.onEmergencyPhrase?() }
        }
        if FileManager.default.fileExists(atPath: Paths.morningTrigger.path) {
            try? FileManager.default.removeItem(at: Paths.morningTrigger)
            if !lock.isShowing { state.meditatedDay = nil; showMorning() }
        }
        if FileManager.default.fileExists(atPath: Paths.panelTrigger.path) {
            try? FileManager.default.removeItem(at: Paths.panelTrigger)
            showPanel()
        }

        // Back after a long break, typically a night's sleep: yesterday's balance, or a lock
        // left up overnight, does not carry into the new stretch.
        let idle = isIdle
        if !idle {
            let away = now.timeIntervalSince1970 - state.lastActive
            if away >= config.resetAfterHours * 3600 { freshStart(away: away) }
            state.lastActive = now.timeIntervalSince1970
        }

        // Never a lock during a meeting: one that is up steps aside, and comes back after it.
        if now.timeIntervalSince(lastMeetingFetch) >= 300 { refreshMeetings() }
        let meeting = meetingNow(now)
        if let meeting {
            if morning != nil {
                morning?.stop(); morning = nil
                lock.hide(); lastTickAt = now
                wait("morning lock", meeting)
            } else if lock.isShowing {
                lock.hide(); lastTickAt = now
                wait("lock", meeting)
            }
        } else if meetingsKnown {
            if !waiting.isEmpty { waiting = []; Log.write("meeting over") }
            if stepLocked && !lock.isShowing && morning == nil { showLock(); Log.write("lock is up again") }
        }

        if config.morningRitual && !lock.isShowing && !stepLocked && !idle
            && state.ritualDay != Morning.day(now, fromHour: config.morningFromHour) {
            if let meeting { wait("morning lock", meeting) } else if meetingsKnown { showMorning() }
        }

        if morning != nil {
            lock.reassert()
        } else if lock.isShowing {
            lock.reassert()
            if now.timeIntervalSince(lastPoll) >= config.pollSeconds { poll() }
            renderLocked()
        } else {
            // A gap longer than a few seconds means the Mac slept: that time is not charged.
            if elapsed > 0 && elapsed < 5 && canLock && !idle {
                state.balance = max(0, state.balance - elapsed)
            }
            if now.timeIntervalSince(lastPoll) >= config.pollSeconds { poll() }
            if state.balance <= 0 && canLock && !stepLocked && now >= retryLockAfter {
                if let meeting {
                    wait("lock", meeting)
                } else {
                    // Check the tracker one last time before locking: it credits fresh steps and
                    // proves the data is reachable, so the lock can always be walked off.
                    lockWhenPolled = true
                    poll()
                }
            }
            if !health.isConnected || needsReconnect { statusItem.button?.title = "🏃 reconnect needed" }
            else { statusItem.button?.title = "🏃 \(formatSpan(state.balance))" }
        }

        if morning == nil { retryPlan(now) }
        if now.timeIntervalSince(lastSample) >= 60 { sample(now) }
        if now.timeIntervalSince(lastSave) >= 30 { lastSave = now; state.save() }
        if popover.isShown { refreshPanel() }
    }

    private func sample(_ now: Date) {
        lastSample = now
        state.samples.append(Sample(t: now.timeIntervalSince1970, b: state.balance))
        let midnight = Calendar.current.startOfDay(for: now).timeIntervalSince1970
        state.samples.removeAll { $0.t < midnight }
        state.walks.removeAll { $0.end < midnight - 86400 }
    }

    // MARK: - Earning

    private func poll() {
        guard !polling, health.isConnected else { return }
        polling = true; lastPoll = Date()
        let health = self.health
        let cal = Calendar.current
        let now = Date()
        let midnight = cal.startOfDay(for: now)
        let today = Self.dayString(midnight)
        // On the first poll of a new day, look at yesterday once more for steps that synced late.
        let previous: Date? = (state.countDay != nil && state.countDay != today) ? Self.dayDate(state.countDay!) : nil
        // About to lock: ask the calendar again, so a meeting added minutes ago still counts.
        let checkCalendar = lockWhenPolled
        work.async {
            let fresh: [DateInterval]? = checkCalendar ? try? health.meetings(from: now, to: now.addingTimeInterval(12 * 3600)) : nil
            let result = Result { () -> (Int?, [StepBucket]) in
                var previousTotal: Int?
                if let previous, let end = cal.date(byAdding: .day, value: 1, to: previous) {
                    previousTotal = try health.stepBuckets(from: previous, to: end, window: 3600).reduce(0) { $0 + $1.steps }
                }
                let buckets = try health.stepBuckets(from: midnight, to: now.addingTimeInterval(60), window: Int(DayChart.bucket))
                return (previousTotal, buckets)
            }
            DispatchQueue.main.async {
                if let fresh { self.meetings = fresh; self.meetingsKnown = true; self.lastMeetingFetch = Date() }
                self.finishPoll(result, today: today)
            }
        }
    }

    private func finishPoll(_ result: Result<(Int?, [StepBucket]), Error>, today: String) {
        polling = false
        let wantLock = lockWhenPolled
        lockWhenPolled = false
        switch result {
        case .success(let (previousTotal, buckets)):
            lastError = nil
            self.buckets = buckets
            let total = buckets.reduce(0) { $0 + $1.steps }
            // The counter moves before the credit is saved, so a restart can never pay steps twice.
            var owed = 0
            if state.countDay == nil {
                // First run: steps already taken today are not paid out retroactively.
                state.countDay = today; state.counted = total
            } else if state.countDay != today {
                if let previousTotal { owed += max(0, previousTotal - state.counted) }
                state.countDay = today; state.counted = 0
            }
            owed += max(0, total - state.counted)
            state.counted = total
            credit(owed)
            if stepLocked {
                if state.lockSteps >= config.minUnlockSteps { unlock(reason: "\(state.lockSteps) steps") }
            } else if wantLock && state.balance <= 0 {
                if let meeting = meetingNow(Date()) { wait("lock", meeting) } else { engageLock() }
            }
        case .failure(let e):
            lastError = "\(e)"; Log.write("poll failed: \(e)")
            if (e as? HealthError)?.needsReconnect == true {
                // Without a sign-in walking can no longer lift a lock, so none is held or raised.
                needsReconnect = true
                if stepLocked { unlock(reason: "sign-in expired") }
            } else if wantLock {
                retryLockAfter = Date().addingTimeInterval(60)
                Log.write("lock postponed 60s: tracker data unreachable")
            }
        }
        if lock.isShowing && morning == nil { renderLocked() }
        if popover.isShown { refreshPanel() }
    }

    // MARK: - Meetings

    /// Why this moment counts as a meeting, or nil when it does not.
    private func meetingNow(_ now: Date) -> String? {
        if meetings.contains(where: { $0.start <= now && now < $0.end }) { return "calendar event" }
        if now.timeIntervalSince(liveMeeting.at) >= 3 { liveMeeting = (now, Meeting.live()) }
        return liveMeeting.reason
    }

    private func refreshMeetings() {
        guard !fetchingMeetings else { return }
        lastMeetingFetch = Date()
        guard canLock else { meetingsKnown = true; return }
        fetchingMeetings = true
        let health = self.health
        work.async {
            let now = Date()
            let found = Result { try health.meetings(from: now, to: now.addingTimeInterval(12 * 3600)) }
            DispatchQueue.main.async {
                self.fetchingMeetings = false; self.meetingsKnown = true
                switch found {
                case .success(let list): self.meetings = list
                case .failure(let error): Log.write("calendar not read, last known meetings kept: \(error)")
                }
            }
        }
    }

    private func wait(_ what: String, _ reason: String) {
        guard waiting.insert(what).inserted else { return }
        Log.write("\(what) waits: in a meeting (\(reason))")
    }

    /// Adds the work time `steps` buy to the balance, up to the cap.
    private func credit(_ steps: Int) {
        guard steps > 0 else { return }
        let now = Date().timeIntervalSince1970
        let before = state.balance
        state.balance = min(config.cap, before + Double(steps) * config.secondsPerStep)
        let earned = state.balance - before
        state.samples.append(Sample(t: now, b: before))
        state.samples.append(Sample(t: now, b: state.balance))
        if stepLocked { state.lockSteps += steps }
        if var last = state.walks.last, now - last.end < 600 {
            last.end = now; last.steps += steps; last.earned += earned
            state.walks[state.walks.count - 1] = last
        } else {
            state.walks.append(Walk(start: now, end: now, steps: steps, earned: earned))
        }
        Log.write("credited \(steps) steps: +\(formatSpan(earned)), balance \(formatSpan(state.balance))")
        state.save()
    }

    private func freshStart(away: TimeInterval) {
        let now = Date().timeIntervalSince1970
        state.samples.append(Sample(t: now, b: state.balance))
        state.balance = config.freshStart
        state.samples.append(Sample(t: now, b: state.balance))
        Log.write("fresh start after \(formatSpan(away)) away; balance \(formatSpan(state.balance))")
        if stepLocked && state.balance > 0 { unlock(reason: "fresh start") } else { state.save() }
    }

    // MARK: - Morning

    private func showMorning() {
        let day = Morning.day(Date(), fromHour: config.morningFromHour)
        let model = MorningModel(minutes: config.meditationMinutes, video: config.meditationVideo,
                                 meditated: state.meditatedDay == day)
        model.onMeditated = { [weak self] in
            self?.state.meditatedDay = day; self?.state.save()
            Log.write("morning: meditation done")
        }
        model.onList = { [weak self] text in self?.finishMorning(list: text) }
        morning = model
        popover.performClose(nil)
        lock.show(content: NSHostingView(rootView: MorningView(model: model)))
        statusItem.button?.title = "🌅"
        Log.write("morning: locked until meditation and the day's list")
    }

    private func finishMorning(list: String?) {
        let day = Morning.day(Date(), fromHour: config.morningFromHour)
        morning = nil
        lock.hide()
        state.ritualDay = day
        lastTickAt = Date()
        state.save()
        guard let list else { return Log.write("morning: skipped") }
        Planner.save(list, day: day)
        Log.write("morning: list saved, unlocked")
        plan(day, firstTry: true)
    }

    /// Puts the saved list on the calendar in the background. A failure is retried from the
    /// tick loop until it works, so a dropped connection never needs a hand.
    private func plan(_ day: String, firstTry: Bool) {
        guard !planningNow else { return }
        planningNow = true; lastPlanTry = Date()
        let config = self.config, health = self.health
        planning.async {
            let result = Result { try Planner.run(day: day, config: config, health: health) }
            DispatchQueue.main.async {
                self.planningNow = false
                switch result {
                case .success(let summary):
                    Log.write("morning: \(summary)"); Planner.notify(summary)
                case .failure(let error):
                    Log.write("morning: planning failed: \(error)")
                    if firstTry { Planner.notify("Your list is saved. The calendar will be tried again every 10 minutes.") }
                }
            }
        }
    }

    private func retryPlan(_ now: Date) {
        guard !planningNow, now.timeIntervalSince(lastPlanTry) >= 600 else { return }
        lastPlanTry = now
        let day = Morning.day(now, fromHour: config.morningFromHour)
        let fm = FileManager.default
        if fm.fileExists(atPath: Planner.textFile(day).path) && !fm.fileExists(atPath: Planner.planFile(day).path) {
            plan(day, firstTry: false)
        }
    }

    // MARK: - Lock

    private func engageLock() {
        state.lockedSince = Date().timeIntervalSince1970
        state.lockSteps = 0
        sample(Date())
        state.save()
        Log.write("locked; need \(config.minUnlockSteps) steps")
        showLock()
        lastPoll = Date()
    }

    private func showLock() {
        popover.performClose(nil)
        lastError = nil
        lock.show(headline: "Walk \(config.minUnlockSteps) steps to unlock", detail: "Checking your tracker…")
        renderLocked()
    }

    private func unlock(reason: String) {
        lock.hide()
        state.lockedSince = nil
        state.lockSteps = 0
        state.unlockCount += 1
        lastTickAt = Date()
        sample(Date())
        state.save()
        Log.write("unlocked (\(reason)); balance \(formatSpan(state.balance))")
    }

    private func renderLocked() {
        let remaining = max(0, config.minUnlockSteps - state.lockSteps)
        let headline = remaining == 0 ? "Unlocking…" : "Walk \(remaining.formatted()) more steps to unlock"
        var parts = ["\(Int(config.stepsPerHour).formatted()) steps buy 1 hour of work, up to \(formatSpan(config.cap))"]
        if state.lockSteps > 0 { parts.append("\(state.lockSteps.formatted()) steps counted, \(formatSpan(state.balance)) banked") }
        if let e = lastError { parts.append("Problem: \(e)") }
        parts.append("Sync your wristband with the Fitbit app on your phone.")
        lock.update(headline: headline, detail: parts.joined(separator: "\n"))
        statusItem.button?.title = "🔒 \(state.lockSteps)/\(config.minUnlockSteps)"
    }

    static func dayString(_ d: Date) -> String {
        let f = DateFormatter(); f.dateFormat = "yyyy-MM-dd"; return f.string(from: d)
    }
    static func dayDate(_ s: String) -> Date? {
        let f = DateFormatter(); f.dateFormat = "yyyy-MM-dd"; return f.date(from: s)
    }
}
