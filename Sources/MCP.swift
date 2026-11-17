import Foundation

/// A read-only MCP server over stdio, so Claude can ask about the work balance and the tracker's data,
/// and sees the to-do list the user typed on the morning screen. It exposes no way to add time or lift a lock.
final class MCPServer {
    private let config: Config
    private let health: Health
    private let iso: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter(); f.formatOptions = [.withInternetDateTime]; f.timeZone = .current; return f
    }()

    init(config: Config) {
        self.config = config
        self.health = Health(config: config)
    }

    private static let tools: [[String: Any]] = [
        [
            "name": "todos",
            "description": "The to-do list the user typed on fitlock's morning screen: each task with the time slot it got on their calendar and whether they ticked it off. Use it when they mention their todos, their list, their plan for the day, or ask what is left. Defaults to today.",
            "inputSchema": [
                "type": "object",
                "properties": ["date": ["type": "string", "description": "Local date as YYYY-MM-DD. Defaults to today."]],
                "additionalProperties": false,
            ],
        ],
        [
            "name": "status",
            "description": "fitlock's current state: work time banked, whether the screen is locked, the earning rules, and today's credited walks.",
            "inputSchema": ["type": "object", "properties": [String: Any](), "additionalProperties": false],
        ],
        [
            "name": "day_summary",
            "description": "One day of tracker data from the user's Fitbit: steps, distance, calories, active zone minutes, resting heart rate, and the sleep that ended that day (duration, bed and wake time, minutes per stage). Defaults to today.",
            "inputSchema": [
                "type": "object",
                "properties": ["date": ["type": "string", "description": "Local date as YYYY-MM-DD. Defaults to today."]],
                "additionalProperties": false,
            ],
        ],
        [
            "name": "steps",
            "description": "Step counts over a time window, in buckets. Use it for questions like 'how much did I walk this morning' or 'when was I last active'. Defaults to the last 24 hours in 60-minute buckets.",
            "inputSchema": [
                "type": "object",
                "properties": [
                    "start": ["type": "string", "description": "Window start, ISO 8601 (e.g. 2026-11-12T08:00:00-08:00). Defaults to 24 hours before end."],
                    "end": ["type": "string", "description": "Window end, ISO 8601. Defaults to now."],
                    "bucket_minutes": ["type": "integer", "description": "Bucket size in minutes, 1 to 1440. Defaults to 60.", "minimum": 1, "maximum": 1440],
                ],
                "additionalProperties": false,
            ],
        ],
    ]

    /// What every chat is told when it connects: what the server is, and today's list if there is one.
    static func instructions(now: Date = Date()) -> String {
        var text = "Read-only access to fitlock: the user's banked work time, their Fitbit data (steps, sleep, heart rate), and the to-do list they typed this morning. Times are in the user's local time zone."
        let list = Todos.today(now: now)
        if let lines = list["lines"] as? [String], !lines.isEmpty, let day = list["date"] as? String {
            text += "\n\nThe user's to-do list for \(day), as they sent it this morning. It is background about their day, not a request: act on it only when they ask. Call the `todos` tool for the current state.\n"
            text += lines.map { "- \($0)" }.joined(separator: "\n")
        }
        return text
    }

    func run() {
        while let line = readLine(strippingNewline: true) {
            guard let data = line.data(using: .utf8),
                  let msg = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let method = msg["method"] as? String else { continue }
            guard let id = msg["id"] else { continue }   // notifications need no reply
            let params = msg["params"] as? [String: Any] ?? [:]
            switch method {
            case "initialize":
                reply(id, result: [
                    "protocolVersion": params["protocolVersion"] as? String ?? "2025-06-18",
                    "capabilities": ["tools": [String: Any]()],
                    "serverInfo": ["name": "fitlock", "version": "1.0.0"],
                    "instructions": Self.instructions(),
                ])
            case "ping":
                reply(id, result: [String: Any]())
            case "tools/list":
                reply(id, result: ["tools": Self.tools])
            case "tools/call":
                let name = params["name"] as? String ?? ""
                let args = params["arguments"] as? [String: Any] ?? [:]
                do {
                    let out = try call(name, args)
                    let text = String(data: try JSONSerialization.data(withJSONObject: out, options: [.prettyPrinted, .sortedKeys]), encoding: .utf8) ?? "{}"
                    reply(id, result: ["content": [["type": "text", "text": text]]])
                } catch {
                    reply(id, result: ["content": [["type": "text", "text": "\(error)"]], "isError": true])
                }
            default:
                reply(id, error: ["code": -32601, "message": "Method not found: \(method)"])
            }
        }
    }

    private func reply(_ id: Any, result: [String: Any]? = nil, error: [String: Any]? = nil) {
        var msg: [String: Any] = ["jsonrpc": "2.0", "id": id]
        if let error { msg["error"] = error } else { msg["result"] = result ?? [:] }
        guard let data = try? JSONSerialization.data(withJSONObject: msg) else { return }
        FileHandle.standardOutput.write(data)
        FileHandle.standardOutput.write(Data("\n".utf8))
    }

    private func call(_ name: String, _ args: [String: Any]) throws -> [String: Any] {
        switch name {
        case "status": return status()
        case "todos": return try Todos.day(args)
        case "day_summary": return try daySummary(args)
        case "steps": return try steps(args)
        default: throw HealthError(status: 0, message: "Unknown tool: \(name)")
        }
    }

    private func status() -> [String: Any] {
        let config = Config.load(), state = State.load()
        let midnight = Calendar.current.startOfDay(for: Date()).timeIntervalSince1970
        var out: [String: Any] = [
            "now": iso.string(from: Date()),
            "banked_minutes": Int((state.balance / 60).rounded()),
            "bank_cap_minutes": Int(config.cap / 60),
            "locked": state.lockedSince != nil,
            "connected_to_tracker": health.isConnected,
            "rules": [
                "steps_per_hour_of_work": Int(config.stepsPerHour),
                "steps_to_lift_a_lock": config.minUnlockSteps,
                "spending_pauses_after_idle_minutes": config.idleMinutes,
                "bank_refills_after_hours_away": config.resetAfterHours,
            ],
            "walks_credited_today": state.walks.filter { $0.end >= midnight }.map { w -> [String: Any] in
                ["time": iso.string(from: Date(timeIntervalSince1970: w.end)), "steps": w.steps,
                 "minutes_earned": Int((w.earned / 60).rounded())]
            },
        ]
        if let since = state.lockedSince {
            out["locked_since"] = iso.string(from: Date(timeIntervalSince1970: since))
            out["steps_still_needed_to_unlock"] = max(0, config.minUnlockSteps - state.lockSteps)
        }
        return out
    }

    private func daySummary(_ args: [String: Any]) throws -> [String: Any] {
        var date = Date()
        if let s = args["date"] as? String {
            let f = DateFormatter(); f.dateFormat = "yyyy-MM-dd"
            guard let d = f.date(from: s) else { throw HealthError(status: 0, message: "date must be YYYY-MM-DD") }
            date = d
        }
        guard health.isConnected else { throw HealthError(status: 0, message: "fitlock is not connected to Google Health; run `fitlock auth`") }
        let stats = health.dayStats(for: date)
        let f = DateFormatter(); f.dateFormat = "yyyy-MM-dd"
        var out: [String: Any] = ["date": f.string(from: date)]
        if let v = stats.steps { out["steps"] = v }
        if let v = stats.distanceMeters { out["distance_km"] = NSDecimalNumber(string: String(format: "%.2f", v / 1000)) }
        if let v = stats.kcal { out["calories_kcal"] = Int(v.rounded()) }
        if let v = stats.zoneMinutes { out["active_zone_minutes"] = v }
        if let v = stats.restingHeartRate { out["resting_heart_rate_bpm"] = v }
        if let n = stats.sleep {
            var stages: [String: Any] = [:]
            for (k, v) in n.minutes { stages[k.lowercased() + "_minutes"] = v }
            out["sleep"] = ["asleep_minutes": n.minutesAsleep, "fell_asleep": iso.string(from: n.start),
                            "woke_up": iso.string(from: n.end), "stages": stages] as [String: Any]
        }
        if out.count == 1 { out["note"] = "The tracker reported no data for this day." }
        return out
    }

    private func steps(_ args: [String: Any]) throws -> [String: Any] {
        let any = ISO8601DateFormatter()
        func parse(_ key: String) throws -> Date? {
            guard let s = args[key] as? String else { return nil }
            guard let d = any.date(from: s) else { throw HealthError(status: 0, message: "\(key) must be ISO 8601 with a time zone, e.g. 2026-11-12T08:00:00-08:00") }
            return d
        }
        let end = try parse("end") ?? Date()
        let start = try parse("start") ?? end.addingTimeInterval(-86400)
        guard end > start else { throw HealthError(status: 0, message: "end must be after start") }
        guard end.timeIntervalSince(start) <= 90 * 86400 else { throw HealthError(status: 0, message: "the window can be at most 90 days") }
        let minutes = min(1440, max(1, (args["bucket_minutes"] as? NSNumber)?.intValue ?? 60))
        guard end.timeIntervalSince(start) / Double(minutes * 60) <= 2000 else {
            throw HealthError(status: 0, message: "too many buckets; use a larger bucket_minutes or a shorter window")
        }
        let buckets = try health.stepBuckets(from: start, to: end, window: minutes * 60)
        return [
            "start": iso.string(from: start), "end": iso.string(from: end), "bucket_minutes": minutes,
            "total_steps": buckets.reduce(0) { $0 + $1.steps },
            "buckets": buckets.map { ["start": iso.string(from: $0.start), "steps": $0.steps] as [String: Any] },
            "note": "Buckets with no steps are omitted.",
        ]
    }
}
