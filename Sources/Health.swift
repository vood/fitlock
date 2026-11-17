import Foundation
import CryptoKit
import Network
import AppKit

struct HealthError: Error, CustomStringConvertible {
    let status: Int
    let message: String
    var needsReconnect = false
    var description: String { status == 0 ? message : "Google Health HTTP \(status): \(message)" }
}

/// Reads Fitbit step data through the Google Health API (the successor to the Fitbit Web API).
final class Health {
    /// Read-only: activity (steps, distance, calories), sleep, and health metrics (resting heart rate).
    static let healthScope = ["activity_and_fitness", "sleep", "health_metrics_and_measurements"]
        .map { "https://www.googleapis.com/auth/googlehealth.\($0).readonly" }.joined(separator: " ")
    static let calendarScope = "https://www.googleapis.com/auth/calendar.events"
    /// What the sign-in asks for. The Health API refuses any token that also carries calendar
    /// access, so each service is called with its own token narrowed to its own scope.
    static let scope = healthScope + " " + calendarScope
    static let calendar = "https://www.googleapis.com/calendar/v3/calendars/primary/events"
    static let api = "https://health.googleapis.com/v4/users/me"

    let config: Config
    let client: OAuthClient?
    private var tokens: Tokens?
    private var calendarToken: Tokens?
    private let session = URLSession(configuration: .ephemeral)

    init(config: Config) {
        self.config = config
        self.client = OAuthClient.load()
        self.tokens = Tokens.load()
    }

    var isConnected: Bool { client != nil && tokens != nil }

    // MARK: - OAuth2 (installed app, loopback redirect, PKCE)

    private func base64url(_ data: Data) -> String {
        data.base64EncodedString().replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }

    private func randomBytes(_ n: Int) -> Data {
        var bytes = [UInt8](repeating: 0, count: n)
        _ = SecRandomCopyBytes(kSecRandomDefault, n, &bytes)
        return Data(bytes)
    }

    /// `openBrowser: false` prints the consent URL instead of opening it.
    func authorize(openBrowser: Bool = true) throws {
        guard let client else {
            throw HealthError(status: 0, message: "missing \(Paths.oauthClient.path) (the OAuth client JSON downloaded from Google Cloud)")
        }
        let verifier = base64url(randomBytes(64))
        let challenge = base64url(Data(SHA256.hash(data: Data(verifier.utf8))))
        let stateValue = base64url(randomBytes(16))

        var comps = URLComponents(string: client.authUri)!
        comps.queryItems = [
            .init(name: "client_id", value: client.clientId),
            .init(name: "response_type", value: "code"),
            .init(name: "code_challenge", value: challenge),
            .init(name: "code_challenge_method", value: "S256"),
            .init(name: "scope", value: Self.scope),
            .init(name: "redirect_uri", value: config.redirectUri),
            .init(name: "state", value: stateValue),
            .init(name: "access_type", value: "offline"),
            .init(name: "prompt", value: "consent"),
        ]

        let code = try waitForCallback(expectedState: stateValue) {
            if openBrowser {
                NSWorkspace.shared.open(comps.url!)
                print("Opened Google's consent page in your browser. Waiting for the redirect on \(self.config.redirectUri)...")
            } else {
                print("Open this URL to connect:\n\(comps.url!.absoluteString)")
            }
            fflush(stdout)
        }

        let t = try tokenRequest(form: [
            "grant_type": "authorization_code", "code": code,
            "code_verifier": verifier, "redirect_uri": config.redirectUri,
        ], previousRefresh: nil)
        try t.save()
        tokens = t
        _ = try freshTokens(force: true)
        _ = try get("/identity")
        print("Connected. Google Health account is linked.")
    }

    /// Minimal one-shot HTTP server for the OAuth redirect.
    private func waitForCallback(expectedState: String, afterListening: @escaping () -> Void) throws -> String {
        let params = NWParameters.tcp
        params.requiredLocalEndpoint = NWEndpoint.hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: UInt16(config.redirectPort))!)
        params.allowLocalEndpointReuse = true
        let listener = try NWListener(using: params)
        let sem = DispatchSemaphore(value: 0)
        var result: Result<String, Error>?
        let queue = DispatchQueue(label: "fitlock.oauth")

        listener.newConnectionHandler = { conn in
            conn.start(queue: queue)
            conn.receive(minimumIncompleteLength: 1, maximumLength: 16384) { data, _, _, _ in
                let text = data.flatMap { String(data: $0, encoding: .utf8) } ?? ""
                let line = text.split(separator: "\r\n").first.map(String.init) ?? ""
                let path = line.split(separator: " ").dropFirst().first.map(String.init) ?? "/"
                var body = "Nothing here."
                if let comps = URLComponents(string: "http://127.0.0.1\(path)"), comps.path == "/callback" {
                    let items = comps.queryItems ?? []
                    let code = items.first { $0.name == "code" }?.value
                    let state = items.first { $0.name == "state" }?.value
                    if let code, state == expectedState {
                        body = "fitlock is connected. You can close this tab."
                        result = .success(code)
                    } else {
                        let err = items.first { $0.name == "error" }?.value ?? "missing code or state mismatch"
                        body = "Authorization failed: \(err)"
                        result = .failure(HealthError(status: 0, message: "authorization failed: \(err)"))
                    }
                }
                let resp = "HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\nContent-Length: \(body.utf8.count)\r\nConnection: close\r\n\r\n\(body)"
                conn.send(content: resp.data(using: .utf8), completion: .contentProcessed { _ in
                    conn.cancel()
                    if result != nil { sem.signal() }
                })
            }
        }
        listener.stateUpdateHandler = { st in
            if case .failed(let e) = st { result = .failure(e); sem.signal() }
            if case .ready = st { afterListening() }
        }
        listener.start(queue: queue)
        if sem.wait(timeout: .now() + 600) == .timedOut {
            listener.cancel()
            throw HealthError(status: 0, message: "timed out waiting for the browser redirect")
        }
        listener.cancel()
        return try result!.get()
    }

    private func tokenRequest(form: [String: String], previousRefresh: String?) throws -> Tokens {
        guard let client else { throw HealthError(status: 0, message: "missing OAuth client file") }
        var form = form
        form["client_id"] = client.clientId
        form["client_secret"] = client.clientSecret
        var req = URLRequest(url: URL(string: client.tokenUri)!)
        req.httpMethod = "POST"
        req.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        var cs = CharacterSet.urlQueryAllowed; cs.remove(charactersIn: "+&=")
        req.httpBody = form.map { "\($0.key)=\($0.value.addingPercentEncoding(withAllowedCharacters: cs)!)" }
            .joined(separator: "&").data(using: .utf8)
        let (status, data) = try perform(req)
        let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
        guard status == 200 else {
            if obj["error"] as? String == "invalid_grant" {
                throw HealthError(status: 0, message: "Google sign-in expired; run `fitlock auth` again", needsReconnect: true)
            }
            throw HealthError(status: status, message: String(data: data, encoding: .utf8) ?? "")
        }
        guard let access = obj["access_token"] as? String, let expires = obj["expires_in"] as? Double,
              let refresh = (obj["refresh_token"] as? String) ?? previousRefresh
        else { throw HealthError(status: status, message: "token response had no refresh token") }
        return Tokens(accessToken: access, refreshToken: refresh, expiresAt: Date().timeIntervalSince1970 + expires)
    }

    private func perform(_ req: URLRequest) throws -> (Int, Data) {
        let sem = DispatchSemaphore(value: 0)
        var out: (Int, Data)?
        var err: Error?
        session.dataTask(with: req) { data, resp, e in
            if let e { err = e } else { out = ((resp as? HTTPURLResponse)?.statusCode ?? 0, data ?? Data()) }
            sem.signal()
        }.resume()
        sem.wait()
        if let err { throw err }
        return out!
    }

    private func freshTokens(force: Bool = false) throws -> Tokens {
        guard var t = tokens else { throw HealthError(status: 0, message: "not connected; run `fitlock auth`", needsReconnect: true) }
        if force || t.isExpiringSoon {
            t = try tokenRequest(form: ["grant_type": "refresh_token", "refresh_token": t.refreshToken, "scope": Self.healthScope], previousRefresh: t.refreshToken)
            try t.save()
            tokens = t
        }
        return t
    }

    private func calendarTokens(force: Bool = false) throws -> Tokens {
        if let t = calendarToken, !force, !t.isExpiringSoon { return t }
        guard let refresh = tokens?.refreshToken else { throw HealthError(status: 0, message: "not connected; run `fitlock auth`", needsReconnect: true) }
        let t = try tokenRequest(form: ["grant_type": "refresh_token", "refresh_token": refresh, "scope": Self.calendarScope], previousRefresh: refresh)
        calendarToken = t
        return t
    }

    // MARK: - API

    fileprivate func send(_ path: String, body: [String: Any]? = nil) throws -> [String: Any] {
        let forCalendar = path.hasPrefix("https://")
        var req = URLRequest(url: URL(string: forCalendar ? path : Self.api + path)!)
        if let body {
            req.httpMethod = "POST"
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = try JSONSerialization.data(withJSONObject: body)
        }
        for attempt in 0..<2 {
            let t = forCalendar ? try calendarTokens(force: attempt == 1) : try freshTokens(force: attempt == 1)
            req.setValue("Bearer \(t.accessToken)", forHTTPHeaderField: "Authorization")
            let (status, data) = try perform(req)
            if status == 401 && attempt == 0 { continue }
            // A token from before the scopes were split still carries both; a refresh narrows it.
            if status == 403 && attempt == 0, String(data: data, encoding: .utf8)?.contains("DISALLOWED_OAUTH_SCOPES") == true { continue }
            guard status == 200 else {
                let text = String(data: data, encoding: .utf8) ?? ""
                if text.contains("ACCOUNT_NOT_LINKED") {
                    throw HealthError(status: 0, message: "this Google account is not linked to Google Health; open the Fitbit app on your phone and finish moving your account to Google")
                }
                throw HealthError(status: status, message: String(text.prefix(400)))
            }
            return (try JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:]
        }
        throw HealthError(status: 401, message: "unauthorized")
    }

    private func get(_ path: String) throws -> [String: Any] { try send(path) }

    /// Steps the tracker counted between `start` and now, summed from one-minute windows.
    func stepsSince(_ start: Date) throws -> Int {
        try stepBuckets(from: start, to: Date().addingTimeInterval(60), window: 60).reduce(0) { $0 + $1.steps }
    }

    /// Step counts in fixed windows of `window` seconds, oldest first. Empty windows are omitted.
    func stepBuckets(from start: Date, to end: Date, window: Int) throws -> [StepBucket] {
        let fmt = ISO8601DateFormatter()
        fmt.formatOptions = [.withInternetDateTime]
        let frac = ISO8601DateFormatter()
        frac.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        var body: [String: Any] = [
            "range": ["startTime": fmt.string(from: start), "endTime": fmt.string(from: end)],
            "windowSize": "\(window)s",
        ]
        var out: [StepBucket] = []
        for _ in 0..<50 {
            let obj = try send("/dataTypes/steps/dataPoints:rollUp", body: body)
            for p in obj["rollupDataPoints"] as? [[String: Any]] ?? [] {
                let sum = (p["steps"] as? [String: Any])?["countSum"]
                let n = Int(sum as? String ?? "") ?? (sum as? Int ?? 0)
                guard n > 0, let s = p["startTime"] as? String, let t = fmt.date(from: s) ?? frac.date(from: s) else { continue }
                out.append(StepBucket(start: t, steps: n))
            }
            guard let next = obj["nextPageToken"] as? String, !next.isEmpty else { break }
            body["pageToken"] = next
        }
        return out.sorted { $0.start < $1.start }
    }
}

/// One stretch of a single sleep stage.
struct SleepStage: Identifiable {
    let start: Date
    let end: Date
    let type: String
    var id: Date { start }
}

struct SleepNight {
    let start: Date
    let end: Date
    let minutesAsleep: Int
    /// Minutes per stage type (DEEP, LIGHT, REM, AWAKE), as the tracker summarised them.
    let minutes: [String: Int]
    let stages: [SleepStage]
}

/// The day's numbers beyond steps. Anything the tracker did not report stays nil.
struct DayStats {
    var steps: Int?
    var sleep: SleepNight?
    var restingHeartRate: Int?
    var distanceMeters: Double?
    var kcal: Double?
    var zoneMinutes: Int?
}

extension Health {
    private static func number(_ v: Any?) -> Double? {
        if let s = v as? String { return Double(s) }
        return (v as? NSNumber)?.doubleValue
    }

    private func civil(_ d: Date) -> [String: Any] {
        let c = Calendar.current.dateComponents([.year, .month, .day], from: d)
        return ["date": ["year": c.year!, "month": c.month!, "day": c.day!], "time": ["hours": 0]]
    }

    /// Today's single rolled-up value object for an interval data type, e.g. `distance`.
    private func dailyValue(_ type: String, key: String, day: Date) throws -> [String: Any]? {
        let next = Calendar.current.date(byAdding: .day, value: 1, to: day)!
        let obj = try send("/dataTypes/\(type)/dataPoints:dailyRollUp",
                           body: ["range": ["start": civil(day), "end": civil(next)], "windowSizeDays": 1])
        return (obj["rollupDataPoints"] as? [[String: Any]])?.first?[key] as? [String: Any]
    }

    private func query(_ path: String, filter: String) throws -> [[String: Any]] {
        var cs = CharacterSet.urlQueryAllowed; cs.remove(charactersIn: "+&=")
        let obj = try send("\(path)?filter=\(filter.addingPercentEncoding(withAllowedCharacters: cs)!)")
        return obj["dataPoints"] as? [[String: Any]] ?? []
    }

    /// Each number is fetched on its own, so one missing permission or data type does not blank the rest.
    func dayStats(for date: Date = Date()) -> DayStats {
        let cal = Calendar.current
        let today = cal.startOfDay(for: date)
        let tomorrow = cal.date(byAdding: .day, value: 1, to: today)!
        let day = DateFormatter(); day.dateFormat = "yyyy-MM-dd"
        let iso = ISO8601DateFormatter(); iso.formatOptions = [.withInternetDateTime]
        let isoFrac = ISO8601DateFormatter(); isoFrac.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        func when(_ v: Any?) -> Date? { (v as? String).flatMap { iso.date(from: $0) ?? isoFrac.date(from: $0) } }
        var stats = DayStats()

        // The sleep that ended today; the main sleep if there were naps too.
        let ended = "sleep.interval.civil_end_time >= \"\(day.string(from: today))\" AND sleep.interval.civil_end_time < \"\(day.string(from: tomorrow))\""
        if let points = try? query("/dataTypes/sleep/dataPoints:reconcile", filter: ended) {
            let nights = points.compactMap { p -> (SleepNight, Bool)? in
                guard let s = p["sleep"] as? [String: Any], let interval = s["interval"] as? [String: Any],
                      let start = when(interval["startTime"]), let end = when(interval["endTime"]) else { return nil }
                let summary = s["summary"] as? [String: Any] ?? [:]
                var minutes: [String: Int] = [:]
                for st in summary["stagesSummary"] as? [[String: Any]] ?? [] {
                    if let t = st["type"] as? String, let m = Self.number(st["minutes"]) { minutes[t] = Int(m) }
                }
                let stages = (s["stages"] as? [[String: Any]] ?? []).compactMap { st -> SleepStage? in
                    guard let a = when(st["startTime"]), let b = when(st["endTime"]), let t = st["type"] as? String else { return nil }
                    return SleepStage(start: a, end: b, type: t)
                }
                let asleep = Self.number(summary["minutesAsleep"]).map(Int.init) ?? Int(end.timeIntervalSince(start) / 60)
                let main = (s["metadata"] as? [String: Any])?["mainSleep"] as? Bool ?? false
                return (SleepNight(start: start, end: end, minutesAsleep: asleep, minutes: minutes, stages: stages), main)
            }
            stats.sleep = (nights.first { $0.1 } ?? nights.max { $0.0.minutesAsleep < $1.0.minutesAsleep })?.0
        }

        let recent = "daily_resting_heart_rate.date >= \"\(day.string(from: cal.date(byAdding: .day, value: -1, to: today)!))\""
        if let points = try? query("/dataTypes/daily-resting-heart-rate/dataPoints", filter: recent) {
            // Newest reading available: today's appears only after the night's sleep has synced.
            let readings = points.compactMap { p -> (String, Int)? in
                guard let r = p["dailyRestingHeartRate"] as? [String: Any], let d = r["date"] as? [String: Any],
                      let bpm = Self.number(r["beatsPerMinute"]) else { return nil }
                let key = String(format: "%04d-%02d-%02d", d["year"] as? Int ?? 0, d["month"] as? Int ?? 0, d["day"] as? Int ?? 0)
                return (key, Int(bpm))
            }
            stats.restingHeartRate = readings.filter { $0.0 <= day.string(from: today) }.max { $0.0 < $1.0 }?.1
        }

        if let v = try? dailyValue("steps", key: "steps", day: today) {
            stats.steps = Self.number(v["countSum"]).map(Int.init)
        }
        if let v = try? dailyValue("distance", key: "distance", day: today) {
            stats.distanceMeters = Self.number(v["millimetersSum"]).map { $0 / 1000 }
        }
        if let v = try? dailyValue("total-calories", key: "totalCalories", day: today) {
            stats.kcal = Self.number(v["kcalSum"])
        }
        if let v = try? dailyValue("active-zone-minutes", key: "activeZoneMinutes", day: today) {
            stats.zoneMinutes = ["sumInFatBurnHeartZone", "sumInCardioHeartZone", "sumInPeakHeartZone"]
                .reduce(0) { $0 + Int(Self.number(v[$1]) ?? 0) }
        }
        return stats
    }
}

struct StepBucket: Identifiable {
    let start: Date
    let steps: Int
    var id: Date { start }
}

/// The "installed" OAuth client JSON downloaded from Google Cloud Console.
struct OAuthClient {
    let clientId: String, clientSecret: String, authUri: String, tokenUri: String

    static func load() -> OAuthClient? {
        guard let data = try? Data(contentsOf: Paths.oauthClient),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let c = (root["installed"] ?? root["web"]) as? [String: Any],
              let id = c["client_id"] as? String, let secret = c["client_secret"] as? String
        else { return nil }
        return OAuthClient(
            clientId: id, clientSecret: secret,
            authUri: c["auth_uri"] as? String ?? "https://accounts.google.com/o/oauth2/v2/auth",
            tokenUri: c["token_uri"] as? String ?? "https://oauth2.googleapis.com/token")
    }
}

// MARK: - Calendar

extension Health {
    /// Timed events on the primary calendar between two moments. All-day events are left out.
    func busy(from start: Date, to end: Date) throws -> [DateInterval] {
        let fmt = ISO8601DateFormatter()
        var comps = URLComponents(string: Self.calendar)!
        comps.queryItems = [
            .init(name: "timeMin", value: fmt.string(from: start)),
            .init(name: "timeMax", value: fmt.string(from: end)),
            .init(name: "singleEvents", value: "true"),
            .init(name: "orderBy", value: "startTime"),
            .init(name: "maxResults", value: "100"),
        ]
        // URLComponents leaves "+" alone, and Google would read it as a space.
        comps.percentEncodedQuery = comps.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        let items = try send(comps.url!.absoluteString)["items"] as? [[String: Any]] ?? []
        return items.compactMap { item in
            guard (item["transparency"] as? String) != "transparent",
                  let s = (item["start"] as? [String: Any])?["dateTime"] as? String,
                  let e = (item["end"] as? [String: Any])?["dateTime"] as? String,
                  let from = fmt.date(from: s), let to = fmt.date(from: e), to > from else { return nil }
            return DateInterval(start: from, end: to)
        }
    }

    /// Meetings on the primary calendar between two moments: timed events that have other
    /// people on them or a video link, and that the owner has not declined. A block with
    /// neither, such as the tasks fitlock itself puts on the calendar, is not a meeting.
    /// Titles and names are never requested.
    func meetings(from start: Date, to end: Date) throws -> [DateInterval] {
        let fmt = ISO8601DateFormatter()
        var comps = URLComponents(string: Self.calendar)!
        comps.queryItems = [
            .init(name: "timeMin", value: fmt.string(from: start)),
            .init(name: "timeMax", value: fmt.string(from: end)),
            .init(name: "singleEvents", value: "true"),
            .init(name: "orderBy", value: "startTime"),
            .init(name: "maxResults", value: "100"),
            .init(name: "fields", value: "items(status,start/dateTime,end/dateTime,hangoutLink,conferenceData(conferenceId,entryPoints/entryPointType),attendees(self,responseStatus))"),
        ]
        comps.percentEncodedQuery = comps.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        let items = try send(comps.url!.absoluteString)["items"] as? [[String: Any]] ?? []
        return items.compactMap { Self.meeting($0, fmt) }
    }

    static func meeting(_ item: [String: Any], _ fmt: ISO8601DateFormatter = ISO8601DateFormatter()) -> DateInterval? {
        guard (item["status"] as? String) != "cancelled",
              let s = (item["start"] as? [String: Any])?["dateTime"] as? String,
              let e = (item["end"] as? [String: Any])?["dateTime"] as? String,
              let from = fmt.date(from: s), let to = fmt.date(from: e), to > from else { return nil }
        let attendees = item["attendees"] as? [[String: Any]] ?? []
        if attendees.contains(where: { ($0["self"] as? Bool) == true && ($0["responseStatus"] as? String) == "declined" }) { return nil }
        let others = attendees.contains { ($0["self"] as? Bool) != true }
        let video = item["hangoutLink"] != nil || item["conferenceData"] != nil
        return others || video ? DateInterval(start: from, end: to) : nil
    }

    func addEvent(title: String, at slot: DateInterval) throws {
        let fmt = ISO8601DateFormatter()
        _ = try send(Self.calendar, body: [
            "summary": title,
            "start": ["dateTime": fmt.string(from: slot.start)],
            "end": ["dateTime": fmt.string(from: slot.end)],
        ])
    }
}
