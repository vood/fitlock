import Foundation

/// The morning list in the shape a chat reads it: the tasks once Claude has split them and
/// they are on the calendar, or the text as typed while that has not happened yet.
enum Todos {
    static func today(now: Date = Date()) -> [String: Any] {
        read(Morning.day(now, fromHour: Config.load().morningFromHour))
    }

    static func day(_ args: [String: Any]) throws -> [String: Any] {
        guard let s = args["date"] as? String else { return today() }
        guard Daemon.dayDate(s) != nil, s.count == 10 else { throw HealthError(status: 0, message: "date must be YYYY-MM-DD") }
        return read(s)
    }

    static func read(_ day: String) -> [String: Any] {
        let clock = DateFormatter(); clock.dateFormat = "HH:mm"
        let items = Planner.load(day)
        if !items.isEmpty {
            let tasks = items.map { item -> [String: Any] in
                var t: [String: Any] = ["title": item.title, "minutes": item.minutes, "done": item.done ?? false]
                if let start = item.start, let end = item.end {
                    t["from"] = clock.string(from: start); t["to"] = clock.string(from: end)
                }
                return t
            }
            let lines = items.map { item -> String in
                let slot = item.start.map { "\(clock.string(from: $0)) " } ?? ""
                return slot + item.title + (item.done == true ? " (done)" : "")
            }
            return ["date": day, "tasks": tasks, "lines": lines, "on_calendar": true]
        }
        if let text = try? String(contentsOf: Planner.textFile(day), encoding: .utf8),
           !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let lines = text.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
            return ["date": day, "as_typed": text, "lines": lines, "on_calendar": false,
                    "note": "The list is saved but not yet split into tasks on the calendar."]
        }
        return ["date": day, "lines": [String](), "note": "No list was sent on this day."]
    }
}
