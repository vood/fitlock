import AppKit
import SwiftUI

let usage = """
fitlock — steps on your Fitbit buy work time; the screen locks when it runs out.

  fitlock run         start the menu-bar agent (what launchd runs)
  fitlock auth        connect your Google Health (Fitbit) account (opens the browser)
  fitlock status      show config, connection and timer state
  fitlock steps [N]   print steps in the last N minutes (default 60) as a connection test
  fitlock lock-now    ask the running agent to lock immediately
  fitlock show        open the menu-bar panel of the running agent
  fitlock mcp         serve fitlock's data to Claude over MCP (stdio)
  fitlock meeting     say whether fitlock sees a meeting right now, and how many are on the calendar
  fitlock plan        put today's saved morning list on the calendar again (--dry only prints it)
  fitlock morning-now run the real morning lock right away, meditation and list included
  fitlock morning     preview the morning screen (closes itself; set FITLOCK_HOME to try settings)
  fitlock demo [S]    show the lock screen for S seconds (default 8), no connection needed
  fitlock install     install the binary and a launchd agent that keeps it running
  fitlock uninstall   remove the launchd agent

Config: \(Paths.config.path)
"""

func runCLI() -> Int32 {
    let args = CommandLine.arguments.dropFirst()
    let cmd = args.first ?? "run"
    let config = Config.load()
    switch cmd {
    case "run":
        let app = NSApplication.shared
        let d = Daemon(); app.delegate = d
        app.run()
        return 0
    case "auth":
        do { try Health(config: config).authorize(openBrowser: !args.contains("--print-url")); return 0 }
        catch { print("auth failed: \(error)"); return 1 }
    case "status":
        let state = State.load()
        print("config: \(Paths.config.path)")
        print("  \(Int(config.stepsPerHour)) steps buy 1h, bank holds up to \(formatSpan(config.cap)), \(config.minUnlockSteps) steps lift a lock, OAuth client file \(OAuthClient.load() == nil ? "(missing)" : "present")")
        print("google health: \(Tokens.load() == nil ? "not connected (run `fitlock auth`)" : "connected")")
        if let s = state.lockedSince {
            print("locked since \(Date(timeIntervalSince1970: s)), \(state.lockSteps) of \(config.minUnlockSteps) steps")
        } else {
            print("banked: \(formatSpan(state.balance))")
        }
        print("unlocks so far: \(state.unlockCount)")
        print("launchd agent: \(launchctl(["print", "gui/\(getuid())/\(Paths.launchLabel)"]) == 0 ? "loaded" : "not loaded")")
        return 0
    case "steps":
        let minutes = Double(args.dropFirst().first ?? "60") ?? 60
        let health = Health(config: config)
        do {
            let n = try health.stepsSince(Date().addingTimeInterval(-minutes * 60))
            print("\(n) steps in the last \(Int(minutes)) minutes")
            return 0
        } catch { print("failed: \(error)"); return 1 }
    case "lock-now":
        Paths.ensureDirs()
        FileManager.default.createFile(atPath: Paths.lockTrigger.path, contents: nil)
        print("lock requested")
        return 0
    case "mcp":
        MCPServer(config: config).run()
        return 0
    case "show":
        Paths.ensureDirs()
        FileManager.default.createFile(atPath: Paths.panelTrigger.path, contents: nil)
        return 0
    case "panel-png":
        // fitlock panel-png <light|dark> <path>: render the panel with live data, for layout checks.
        let rest = Array(args.dropFirst())
        guard rest.count == 2 else { print("usage: fitlock panel-png <light|dark> <path>"); return 2 }
        let health = Health(config: config)
        let model = PanelModel()
        let midnight = Calendar.current.startOfDay(for: Date())
        let buckets = (try? health.stepBuckets(from: midnight, to: Date().addingTimeInterval(60), window: Int(DayChart.bucket))) ?? []
        model.apply(config: config, state: State.load(), buckets: buckets, connected: health.isConnected)
        model.stats = health.dayStats()
        do {
            try MainActor.assumeIsolated { try PanelPreview.writePNG(model: model, dark: rest[0] == "dark", to: URL(fileURLWithPath: rest[1])) }
            return 0
        } catch { print("failed: \(error)"); return 1 }
    case "demo":
        let seconds = Double(args.dropFirst().first ?? "8") ?? 8
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        let lock = LockScreen()
        lock.emergencyPhrase = config.emergencyPhrase
        lock.onEmergencyPhrase = { lock.hide(); app.terminate(nil) }
        lock.show(headline: "Walk \(config.minUnlockSteps) steps to unlock", detail: "Demo: this closes by itself in \(Int(seconds))s.")
        Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { _ in lock.reassert() }
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds) { lock.hide(); app.terminate(nil) }
        app.run()
        return 0
    case "morning-now":
        Paths.ensureDirs()
        FileManager.default.createFile(atPath: Paths.morningTrigger.path, contents: nil)
        print("morning lock requested")
        return 0
    case "meeting":
        print("call on this Mac: \(Meeting.live() ?? "none")")
        let now = Date()
        do {
            let list = try Health(config: config).meetings(from: now, to: now.addingTimeInterval(12 * 3600))
            let on = list.contains { $0.start <= now && now < $0.end }
            print("calendar: \(on ? "a meeting is on now" : "no meeting now"), \(list.count) in the next 12 hours")
            return 0
        } catch { print("calendar: could not be read: \(error)"); return 1 }
    case "plan":
        let day = Morning.day(Date(), fromHour: config.morningFromHour)
        do { print(try Planner.run(day: day, config: config, health: Health(config: config), dry: args.contains("--dry"))); return 0 }
        catch { print("failed: \(error)"); return 1 }
    case "morning":
        // Preview only: nothing is saved or planned, and it closes after the list or 10 minutes.
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        let lock = LockScreen()
        let model = MorningModel(minutes: config.meditationMinutes, video: config.meditationVideo,
                                 meditated: args.contains("--list"))
        let close = { lock.hide(); app.terminate(nil) }
        lock.emergencyPhrase = config.emergencyPhrase
        lock.onEmergencyPhrase = close
        model.onList = { text in print(text); close() }
        lock.show(content: NSHostingView(rootView: MorningView(model: model)))
        if args.contains("--begin") { model.begin() }
        if args.contains("--probe") {
            // Reports whether the locked screen really holds the keyboard, then types into it.
            DispatchQueue.main.asyncAfter(deadline: .now() + (args.contains("--begin") ? 8.5 : 2.5)) {
                let w = NSApp.keyWindow
                print("active=\(NSApp.isActive) key=\(w.map { String(describing: type(of: $0)) } ?? "none") responder=\(w?.firstResponder.map { String(describing: type(of: $0)) } ?? "none")")
                (w?.firstResponder as? NSTextView)?.insertText("probe", replacementRange: NSRange(location: NSNotFound, length: 0))
                print("text=\(model.text)")
            }
        }
        Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { _ in lock.reassert() }
        let seconds = Double(args.dropFirst().first { Double($0) != nil } ?? "600") ?? 600
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds, execute: close)
        app.run()
        return 0
    case "install":
        return install()
    case "uninstall":
        _ = launchctl(["bootout", "gui/\(getuid())/\(Paths.launchLabel)"])
        try? FileManager.default.removeItem(at: Paths.launchAgent)
        print("launchd agent removed")
        return 0
    default:
        print(usage)
        return cmd == "help" || cmd == "--help" ? 0 : 2
    }
}

func launchctl(_ args: [String]) -> Int32 {
    let p = Process(); p.executableURL = URL(fileURLWithPath: "/bin/launchctl"); p.arguments = args
    p.standardOutput = FileHandle.nullDevice; p.standardError = FileHandle.nullDevice
    try? p.run(); p.waitUntilExit(); return p.terminationStatus
}

func install() -> Int32 {
    Paths.ensureDirs()
    let me = URL(fileURLWithPath: CommandLine.arguments[0]).resolvingSymlinksInPath()
    if me != Paths.binary.resolvingSymlinksInPath() {
        try? FileManager.default.removeItem(at: Paths.binary)
        do { try FileManager.default.copyItem(at: me, to: Paths.binary) }
        catch { print("could not copy binary to \(Paths.binary.path): \(error)"); return 1 }
    }
    if !FileManager.default.fileExists(atPath: Paths.config.path) {
        try? Config().save()
        print("wrote default config to \(Paths.config.path)")
    }
    let plist = """
    <?xml version="1.0" encoding="UTF-8"?>
    <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
    <plist version="1.0"><dict>
      <key>Label</key><string>\(Paths.launchLabel)</string>
      <key>ProgramArguments</key><array><string>\(Paths.binary.path)</string><string>run</string></array>
      <key>RunAtLoad</key><true/>
      <key>KeepAlive</key><true/>
      <key>ProcessType</key><string>Interactive</string>
      <key>StandardOutPath</key><string>\(Paths.stateDir.path)/launchd.out.log</string>
      <key>StandardErrorPath</key><string>\(Paths.stateDir.path)/launchd.err.log</string>
    </dict></plist>
    """
    do { try plist.write(to: Paths.launchAgent, atomically: true, encoding: .utf8) }
    catch { print("could not write \(Paths.launchAgent.path): \(error)"); return 1 }
    _ = launchctl(["bootout", "gui/\(getuid())/\(Paths.launchLabel)"])
    let rc = launchctl(["bootstrap", "gui/\(getuid())", Paths.launchAgent.path])
    guard rc == 0 else { print("launchctl bootstrap failed (\(rc))"); return 1 }
    print("installed: \(Paths.binary.path) runs as launchd agent \(Paths.launchLabel)")
    return 0
}

exit(runCLI())
