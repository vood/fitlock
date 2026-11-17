import Foundation

enum Paths {
    /// FITLOCK_HOME points a test run at its own config and state.
    static let home = ProcessInfo.processInfo.environment["FITLOCK_HOME"].map { URL(fileURLWithPath: $0) }
        ?? FileManager.default.homeDirectoryForCurrentUser
    static let configDir = home.appendingPathComponent(".config/fitlock")
    static let stateDir = home.appendingPathComponent(".local/state/fitlock")
    static let config = configDir.appendingPathComponent("config.json")
    static let tokens = configDir.appendingPathComponent("tokens.json")
    static let oauthClient = configDir.appendingPathComponent("client_secret.json")
    static let state = stateDir.appendingPathComponent("state.json")
    static let log = stateDir.appendingPathComponent("fitlock.log")
    static let lockTrigger = stateDir.appendingPathComponent("lock-now")
    static let panelTrigger = stateDir.appendingPathComponent("show-panel")
    /// An Anthropic API key, so planning never depends on a signed-in Claude CLI.
    static let anthropicKey = configDir.appendingPathComponent("anthropic_key")
    static let morningTrigger = stateDir.appendingPathComponent("morning-now")
    static let todoDir = stateDir.appendingPathComponent("todo")
    static let binary = home.appendingPathComponent(".local/bin/fitlock")
    static let launchAgent = home.appendingPathComponent("Library/LaunchAgents/io.fitlock.agent.plist")
    static let launchLabel = "io.fitlock.agent"

    static func ensureDirs() {
        for dir in [configDir, stateDir, binary.deletingLastPathComponent()] {
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }
    }
}

struct Config: Codable {
    var stepsPerHour: Double = 1000
    var maxBankedHours: Double = 2
    var minUnlockSteps: Int = 250
    var idleMinutes: Double = 5
    /// After this long away from the laptop (a night's sleep), the bank starts fresh.
    var resetAfterHours: Double = 4
    /// What the bank holds after such a break. Nil means full.
    var freshStartHours: Double? = nil
    var pollSeconds: Double = 60
    var emergencyPhrase: String? = nil
    var redirectPort: Int = 8787
    /// Each morning the screen stays locked until a meditation and the day's list are done.
    var morningRitual = true
    /// The morning starts at this hour; before it, late-night use belongs to the day before.
    var morningFromHour = 4
    var meditationMinutes: Double = 5
    /// YouTube video id streamed as the calm sound during the meditation.
    var meditationVideo = "JUv0W0H949w"
    var claudePath = "/opt/homebrew/bin/claude"
    /// Tasks from the morning list are placed on the calendar before this hour.
    var dayEndHour = 19

    enum CodingKeys: String, CodingKey {
        case stepsPerHour = "steps_per_hour", maxBankedHours = "max_banked_hours"
        case minUnlockSteps = "min_unlock_steps", idleMinutes = "idle_minutes", pollSeconds = "poll_seconds"
        case resetAfterHours = "reset_after_hours", freshStartHours = "fresh_start_hours"
        case emergencyPhrase = "emergency_phrase", redirectPort = "redirect_port"
        case morningRitual = "morning_ritual", morningFromHour = "morning_from_hour"
        case meditationMinutes = "meditation_minutes", meditationVideo = "meditation_video"
        case claudePath = "claude_path", dayEndHour = "day_end_hour"
    }

    init() {}

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        stepsPerHour = max(1, try c.decodeIfPresent(Double.self, forKey: .stepsPerHour) ?? 1000)
        maxBankedHours = max(0.1, try c.decodeIfPresent(Double.self, forKey: .maxBankedHours) ?? 2)
        minUnlockSteps = max(1, try c.decodeIfPresent(Int.self, forKey: .minUnlockSteps) ?? 250)
        idleMinutes = try c.decodeIfPresent(Double.self, forKey: .idleMinutes) ?? 5
        resetAfterHours = max(0.5, try c.decodeIfPresent(Double.self, forKey: .resetAfterHours) ?? 4)
        freshStartHours = try c.decodeIfPresent(Double.self, forKey: .freshStartHours)
        pollSeconds = max(15, try c.decodeIfPresent(Double.self, forKey: .pollSeconds) ?? 60)
        emergencyPhrase = try c.decodeIfPresent(String.self, forKey: .emergencyPhrase)
        redirectPort = try c.decodeIfPresent(Int.self, forKey: .redirectPort) ?? 8787
        morningRitual = try c.decodeIfPresent(Bool.self, forKey: .morningRitual) ?? true
        morningFromHour = try c.decodeIfPresent(Int.self, forKey: .morningFromHour) ?? 4
        meditationMinutes = max(0.05, try c.decodeIfPresent(Double.self, forKey: .meditationMinutes) ?? 5)
        meditationVideo = try c.decodeIfPresent(String.self, forKey: .meditationVideo) ?? "JUv0W0H949w"
        claudePath = try c.decodeIfPresent(String.self, forKey: .claudePath) ?? "/opt/homebrew/bin/claude"
        dayEndHour = try c.decodeIfPresent(Int.self, forKey: .dayEndHour) ?? 19
    }

    /// Seconds of work one step buys.
    var secondsPerStep: Double { 3600 / stepsPerHour }
    /// The most work time that can be banked.
    var cap: TimeInterval { maxBankedHours * 3600 }
    var freshStart: TimeInterval { min(cap, max(0, (freshStartHours ?? maxBankedHours) * 3600)) }
    var redirectUri: String { "http://127.0.0.1:\(redirectPort)/callback" }

    static func load() -> Config {
        guard let data = try? Data(contentsOf: Paths.config) else { return Config() }
        do { return try JSONDecoder().decode(Config.self, from: data) }
        catch { Log.write("config.json is invalid: \(error)"); return Config() }
    }

    func save() throws {
        Paths.ensureDirs()
        try JSON.write(self, to: Paths.config)
    }
}

struct Tokens: Codable {
    var accessToken: String
    var refreshToken: String
    var expiresAt: Double

    enum CodingKeys: String, CodingKey {
        case accessToken = "access_token", refreshToken = "refresh_token", expiresAt = "expires_at"
    }

    var isExpiringSoon: Bool { Date().timeIntervalSince1970 > expiresAt - 120 }

    static func load() -> Tokens? {
        guard let data = try? Data(contentsOf: Paths.tokens) else { return nil }
        return try? JSONDecoder().decode(Tokens.self, from: data)
    }

    func save() throws {
        Paths.ensureDirs()
        try JSON.write(self, to: Paths.tokens)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: Paths.tokens.path)
    }
}

/// A stretch of walking that was credited to the balance.
struct Walk: Codable, Identifiable {
    var start: Double
    var end: Double
    var steps: Int
    var earned: Double
    var id: Double { start }
}

/// The balance at a moment in time, for the day chart.
struct Sample: Codable {
    var t: Double
    var b: Double
}

struct State: Codable {
    /// Seconds of work time in the bank.
    var balance: Double = 3600
    var lockedSince: Double? = nil
    /// Steps credited since the current lock went up.
    var lockSteps: Int = 0
    /// The local day `counted` refers to, and how many of that day's steps are already credited.
    var countDay: String? = nil
    var counted: Int = 0
    var walks: [Walk] = []
    var samples: [Sample] = []
    var unlockCount: Int = 0
    /// Last moment the laptop was in use. A long gap after it means a fresh start.
    var lastActive: Double = Date().timeIntervalSince1970
    /// The morning (see `Morning.day`) whose meditation, and whose whole ritual, is done.
    var meditatedDay: String? = nil
    var ritualDay: String? = nil

    enum CodingKeys: String, CodingKey {
        case lastActive = "last_active"
        case balance, lockedSince = "locked_since", lockSteps = "lock_steps", countDay = "count_day"
        case counted, walks, samples, unlockCount = "unlock_count"
        case legacyLastUnlock = "last_unlock"
        case meditatedDay = "meditated_day", ritualDay = "ritual_day"
    }

    init() {}

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let now = Date().timeIntervalSince1970
        if let b = try c.decodeIfPresent(Double.self, forKey: .balance) {
            balance = b
        } else if let last = try c.decodeIfPresent(Double.self, forKey: .legacyLastUnlock) {
            // Carry over what was left of the old fixed two-hour block.
            balance = min(7200, max(0, last + 7200 - now))
            samples = [Sample(t: last, b: 7200), Sample(t: now, b: balance)]
        }
        lockedSince = try c.decodeIfPresent(Double.self, forKey: .lockedSince)
        lockSteps = try c.decodeIfPresent(Int.self, forKey: .lockSteps) ?? 0
        countDay = try c.decodeIfPresent(String.self, forKey: .countDay)
        counted = try c.decodeIfPresent(Int.self, forKey: .counted) ?? 0
        walks = try c.decodeIfPresent([Walk].self, forKey: .walks) ?? []
        if let s = try c.decodeIfPresent([Sample].self, forKey: .samples) { samples = s }
        unlockCount = try c.decodeIfPresent(Int.self, forKey: .unlockCount) ?? 0
        lastActive = try c.decodeIfPresent(Double.self, forKey: .lastActive) ?? now
        meditatedDay = try c.decodeIfPresent(String.self, forKey: .meditatedDay)
        ritualDay = try c.decodeIfPresent(String.self, forKey: .ritualDay)
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(balance, forKey: .balance)
        try c.encodeIfPresent(lockedSince, forKey: .lockedSince)
        try c.encode(lockSteps, forKey: .lockSteps)
        try c.encodeIfPresent(countDay, forKey: .countDay)
        try c.encode(counted, forKey: .counted)
        try c.encode(walks, forKey: .walks)
        try c.encode(samples, forKey: .samples)
        try c.encode(unlockCount, forKey: .unlockCount)
        try c.encode(lastActive, forKey: .lastActive)
        try c.encodeIfPresent(meditatedDay, forKey: .meditatedDay)
        try c.encodeIfPresent(ritualDay, forKey: .ritualDay)
    }

    static func load() -> State {
        guard let data = try? Data(contentsOf: Paths.state),
              let s = try? JSONDecoder().decode(State.self, from: data) else { return State() }
        return s
    }

    func save() {
        Paths.ensureDirs()
        try? JSON.write(self, to: Paths.state)
    }
}

enum JSON {
    static func write<T: Encodable>(_ value: T, to url: URL) throws {
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        try enc.encode(value).write(to: url, options: .atomic)
    }
}

enum Log {
    private static let fmt: DateFormatter = {
        let f = DateFormatter(); f.dateFormat = "yyyy-MM-dd HH:mm:ss"; return f
    }()
    static func write(_ msg: String) {
        let line = "\(fmt.string(from: Date())) \(msg)\n"
        FileHandle.standardError.write(line.data(using: .utf8)!)
        Paths.ensureDirs()
        if let h = try? FileHandle(forWritingTo: Paths.log) {
            h.seekToEndOfFile(); h.write(line.data(using: .utf8)!); try? h.close()
        } else {
            try? line.write(to: Paths.log, atomically: true, encoding: .utf8)
        }
    }
}

func formatDuration(_ seconds: TimeInterval) -> String {
    let s = max(0, Int(seconds))
    let h = s / 3600, m = (s % 3600) / 60
    if h > 0 { return "\(h)h \(String(format: "%02d", m))m" }
    return "\(m)m \(String(format: "%02d", s % 60))s"
}
