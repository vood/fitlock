import SwiftUI
import AppKit

/// Everything the panel shows. The daemon (or the preview command) fills it in.
final class PanelModel: ObservableObject {
    @Published var now = Date()
    @Published var balance: TimeInterval = 0
    @Published var cap: TimeInterval = 7200
    @Published var stepsPerHour: Double = 1000
    @Published var minUnlockSteps = 250
    @Published var lockSteps = 0
    @Published var locked = false
    @Published var connected = true
    @Published var buckets: [StepBucket] = []
    @Published var walks: [Walk] = []
    @Published var plan: [PlanItem] = []
    var planDay = ""
    @Published var samples: [Sample] = []
    @Published var stats = DayStats()
    var onLockNow: () -> Void = {}

    func apply(config: Config, state: State, buckets: [StepBucket], connected: Bool) {
        now = Date()
        balance = state.balance
        cap = config.cap
        stepsPerHour = config.stepsPerHour
        minUnlockSteps = config.minUnlockSteps
        lockSteps = state.lockSteps
        locked = state.lockedSince != nil
        self.connected = connected
        self.buckets = buckets
        let midnight = Calendar.current.startOfDay(for: now).timeIntervalSince1970
        walks = state.walks.filter { $0.end >= midnight }
        planDay = Morning.day(Date(), fromHour: config.morningFromHour)
        plan = Planner.load(planDay)
        samples = state.samples.filter { $0.t >= midnight }
    }

    var stepsToday: Int { buckets.reduce(0) { $0 + $1.steps } }
}

func formatSpan(_ seconds: TimeInterval) -> String {
    let m = max(0, Int((seconds / 60).rounded()))
    if m < 60 { return "\(m)m" }
    return m % 60 == 0 ? "\(m / 60)h" : "\(m / 60)h \(m % 60)m"
}

struct PanelView: View {
    @ObservedObject var model: PanelModel
    static let accent = Color(red: 0.16, green: 0.64, blue: 0.52)

    private var headline: String {
        if !model.connected { return "Reconnect" }
        if model.locked { return "Locked" }
        return formatSpan(model.balance)
    }
    private var subline: String {
        if !model.connected { return "Google sign-in needed" }
        if model.locked { return "walk \(max(0, model.minUnlockSteps - model.lockSteps).formatted()) more steps to unlock" }
        return model.balance >= model.cap - 30 ? "of work banked, the bank is full" : "of work banked"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(headline)
                .font(.system(size: 44, weight: .semibold, design: .rounded))
                .monospacedDigit()
            Text(subline)
                .font(.system(size: 15))
                .foregroundStyle(.secondary)

            DayChart(model: model)
                .frame(height: 170)
                .padding(.top, 22)

            Text("\(Int(model.stepsPerHour).formatted()) steps = 1h of work, up to \(formatSpan(model.cap))")
                .font(.system(size: 13, weight: .semibold))
                .padding(.top, 20)

            VStack(spacing: 7) {
                if model.walks.isEmpty {
                    HStack { Text("No walks yet today").foregroundStyle(.secondary); Spacer() }
                }
                ForEach(model.walks.sorted { $0.end > $1.end }.prefix(3)) { walk in
                    HStack {
                        Text(Date(timeIntervalSince1970: walk.end), format: .dateTime.hour().minute())
                            .foregroundStyle(.secondary)
                            .frame(width: 76, alignment: .leading)
                        Text("\(walk.steps.formatted()) steps")
                        Spacer()
                        if walk.earned >= 30 {
                            Text("+\(formatSpan(walk.earned))").foregroundStyle(Self.accent)
                        } else {
                            Text("bank was full").foregroundStyle(.secondary)
                        }
                    }
                }
            }
            .font(.system(size: 13))
            .monospacedDigit()
            .padding(.top, 10)

            if !model.plan.isEmpty {
                Text("Today")
                    .font(.system(size: 13, weight: .semibold))
                    .padding(.top, 22)
                VStack(spacing: 7) {
                    ForEach(Array(model.plan.enumerated()), id: \.offset) { index, item in
                        let done = item.done ?? false
                        let current = !done && (item.start ?? .distantFuture) <= model.now && model.now < (item.end ?? .distantFuture)
                        Button {
                            model.plan = Planner.toggleDone(model.planDay, index: index)
                        } label: {
                            HStack(alignment: .firstTextBaseline, spacing: 0) {
                                Image(systemName: done ? "checkmark.circle.fill" : "circle")
                                    .font(.system(size: 14))
                                    .foregroundStyle(done ? Self.accent : .secondary)
                                    .frame(width: 22, alignment: .leading)
                                Group {
                                    if let start = item.start { Text(start, format: .dateTime.hour().minute()) }
                                    else { Text("no room") }
                                }
                                .foregroundStyle(.secondary)
                                .frame(width: 70, alignment: .leading)
                                Text(item.title)
                                    .strikethrough(done, color: .secondary)
                                    .foregroundStyle(done ? AnyShapeStyle(.secondary) : current ? AnyShapeStyle(Self.accent) : AnyShapeStyle(.primary))
                                    .lineLimit(2)
                                    .multilineTextAlignment(.leading)
                                Spacer(minLength: 0)
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                }
                .font(.system(size: 13))
                .monospacedDigit()
                .padding(.top, 10)
            }

            if let night = model.stats.sleep {
                SleepSection(night: night).padding(.top, 22)
            }

            TodayStats(model: model).padding(.top, 22)

            HStack {
                Text("\(model.stepsToday.formatted()) steps today")
                    .font(.system(size: 13))
                    .foregroundStyle(.secondary)
                Spacer()
                if !model.locked && model.connected {
                    Button("Lock now") { model.onLockNow() }
                }
            }
            .padding(.top, 20)
        }
        .padding(22)
        .frame(width: 360)
    }
}

/// Last night: how long, when, and the stages along the night.
struct SleepSection: View {
    let night: SleepNight
    static let order = ["DEEP", "REM", "LIGHT", "AWAKE"]
    static func color(_ type: String) -> Color {
        switch type {
        case "DEEP": return Color(red: 0.26, green: 0.28, blue: 0.72)
        case "REM": return Color(red: 0.62, green: 0.42, blue: 0.86)
        case "LIGHT", "ASLEEP": return Color(red: 0.46, green: 0.64, blue: 0.93)
        default: return Color.primary.opacity(0.22)
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline) {
                Text("\(formatSpan(Double(night.minutesAsleep) * 60)) asleep")
                    .font(.system(size: 13, weight: .semibold))
                Spacer()
                Text("\(night.start.formatted(date: .omitted, time: .shortened)) – \(night.end.formatted(date: .omitted, time: .shortened))")
                    .font(.system(size: 13))
                    .foregroundStyle(.secondary)
            }
            Canvas { ctx, size in
                let span = max(1, night.end.timeIntervalSince(night.start))
                ctx.clip(to: Path(roundedRect: CGRect(origin: .zero, size: size), cornerRadius: 4))
                ctx.fill(Path(CGRect(origin: .zero, size: size)), with: .color(Color.primary.opacity(0.08)))
                for st in night.stages {
                    let x0 = CGFloat(st.start.timeIntervalSince(night.start) / span) * size.width
                    let x1 = CGFloat(st.end.timeIntervalSince(night.start) / span) * size.width
                    ctx.fill(Path(CGRect(x: x0, y: 0, width: max(0.5, x1 - x0), height: size.height)), with: .color(Self.color(st.type)))
                }
            }
            .frame(height: 14)
            HStack(spacing: 8) {
                ForEach(Self.order.filter { night.minutes[$0] != nil }, id: \.self) { type in
                    HStack(spacing: 5) {
                        RoundedRectangle(cornerRadius: 2).fill(Self.color(type)).frame(width: 8, height: 8)
                        Text("\(type == "REM" ? "REM" : type.capitalized) \(formatSpan(Double(night.minutes[type] ?? 0) * 60))")
                    }
                }
            }
            .font(.system(size: 11))
            .foregroundStyle(.secondary)
            .lineLimit(1)
            .minimumScaleFactor(0.7)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .monospacedDigit()
    }
}

/// The day's other numbers, in one row. A number the tracker did not report shows a dash.
struct TodayStats: View {
    @ObservedObject var model: PanelModel

    private var distance: String {
        guard let m = model.stats.distanceMeters else { return "–" }
        return Measurement(value: m, unit: UnitLength.meters).formatted(.measurement(width: .abbreviated, usage: .road))
    }

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            stat(model.stats.restingHeartRate.map { "\($0)" } ?? "–", "resting bpm")
            stat(distance, "distance")
            stat(model.stats.kcal.map { Int($0.rounded()).formatted() } ?? "–", "kcal")
            stat("\(model.stats.zoneMinutes ?? 0)", "zone min")
        }
    }

    private func stat(_ value: String, _ label: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(value).font(.system(size: 17, weight: .semibold, design: .rounded)).monospacedDigit()
                .lineLimit(1).minimumScaleFactor(0.7)
            Text(label).font(.system(size: 11)).foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// Today on one time axis: steps as bars on top, the banked work time they feed underneath.
struct DayChart: View {
    @ObservedObject var model: PanelModel
    static let bucket: TimeInterval = 900

    private var range: (Date, Date) {
        let cal = Calendar.current
        let midnight = cal.startOfDay(for: model.now)
        var first = model.now.addingTimeInterval(-3600)
        // A few steps to the kitchen at night should not stretch the axis back to midnight.
        if let b = model.buckets.first(where: { $0.steps >= 100 }) { first = min(first, b.start) }
        // Start where the balance first moved, not at the flat line it held overnight.
        if let base = model.samples.first, let moved = model.samples.first(where: { abs($0.b - base.b) > 30 }) {
            first = min(first, Date(timeIntervalSince1970: moved.t))
        }
        first = max(first, midnight)
        let start = cal.dateInterval(of: .hour, for: first)?.start ?? first
        let last = model.now.addingTimeInterval(model.locked ? 0 : model.balance)
        var end = cal.dateInterval(of: .hour, for: last)?.end ?? last
        if end.timeIntervalSince(start) < 3 * 3600 { end = start.addingTimeInterval(3 * 3600) }
        return (start, end)
    }

    var body: some View {
        Canvas { ctx, size in
            let (t0, t1) = range
            let span = t1.timeIntervalSince(t0)
            func x(_ d: Date) -> CGFloat { CGFloat(d.timeIntervalSince(t0) / span) * size.width }
            func xt(_ t: Double) -> CGFloat { x(Date(timeIntervalSince1970: t)) }

            let barsH: CGFloat = 78
            let bankTop = barsH + 14, bankH: CGFloat = 46
            let bankBottom = bankTop + bankH
            func y(_ balance: Double) -> CGFloat { bankBottom - CGFloat(min(1, max(0, balance / model.cap))) * bankH }

            // Steps, in 15-minute slices.
            let peak = CGFloat(max(model.buckets.map(\.steps).max() ?? 1, 1))
            let barW = max(2, x(t0.addingTimeInterval(Self.bucket)) - 2)
            for b in model.buckets where b.start >= t0 && b.start < t1 {
                let h = max(2, CGFloat(b.steps) / peak * barsH)
                let rect = CGRect(x: x(b.start) + 1, y: barsH - h, width: barW, height: h)
                ctx.fill(Path(roundedRect: rect, cornerRadius: min(2, barW / 2)), with: .color(Color.primary.opacity(0.22)))
            }

            // The bank: its ceiling, its floor, and the balance over the day.
            var ceiling = Path()
            ceiling.move(to: CGPoint(x: 0, y: bankTop)); ceiling.addLine(to: CGPoint(x: size.width, y: bankTop))
            ctx.stroke(ceiling, with: .color(Color.primary.opacity(0.14)), style: StrokeStyle(lineWidth: 1, dash: [2, 3]))
            ctx.fill(Path(CGRect(x: 0, y: bankBottom, width: size.width, height: 1)), with: .color(Color.primary.opacity(0.14)))

            var points = model.samples.filter { $0.t >= t0.timeIntervalSince1970 }
                .map { CGPoint(x: xt($0.t), y: y($0.b)) }
            let nowPoint = CGPoint(x: x(model.now), y: y(model.balance))
            points.append(nowPoint)
            if let first = points.first, points.count > 1 {
                var line = Path()
                line.move(to: first)
                points.dropFirst().forEach { line.addLine(to: $0) }
                var area = line
                area.addLine(to: CGPoint(x: nowPoint.x, y: bankBottom))
                area.addLine(to: CGPoint(x: first.x, y: bankBottom))
                area.closeSubpath()
                ctx.fill(area, with: .color(PanelView.accent.opacity(0.2)))
                ctx.stroke(line, with: .color(PanelView.accent), style: StrokeStyle(lineWidth: 2, lineJoin: .round))
            }

            // Where the balance runs out if you keep working without a walk.
            if !model.locked && model.balance > 0 {
                var ahead = Path()
                ahead.move(to: nowPoint)
                ahead.addLine(to: CGPoint(x: x(model.now.addingTimeInterval(model.balance)), y: bankBottom))
                ctx.stroke(ahead, with: .color(PanelView.accent.opacity(0.7)), style: StrokeStyle(lineWidth: 2, lineCap: .round, dash: [1, 5]))
            }

            // Now.
            ctx.fill(Path(CGRect(x: nowPoint.x - 0.5, y: 0, width: 1, height: bankBottom)), with: .color(Color.primary.opacity(0.35)))
            ctx.fill(Path(ellipseIn: CGRect(x: nowPoint.x - 4, y: nowPoint.y - 4, width: 8, height: 8)), with: .color(PanelView.accent))

            // Scale label for the bank, and hour labels.
            ctx.draw(Text(formatSpan(model.cap)).font(.system(size: 10)).foregroundColor(.secondary),
                     at: CGPoint(x: 0, y: bankTop - 2), anchor: .bottomLeading)
            let hours = Int((span / 3600).rounded())
            let step = max(1, Int((Double(hours) / 5).rounded(.up)))
            let fmt = DateFormatter(); fmt.dateFormat = "h a"
            var h = 0
            while h <= hours {
                let d = t0.addingTimeInterval(Double(h) * 3600)
                let anchor: UnitPoint = h == 0 ? .topLeading : (h == hours ? .topTrailing : .top)
                ctx.draw(Text(fmt.string(from: d).lowercased()).font(.system(size: 10)).foregroundColor(.secondary),
                         at: CGPoint(x: x(d), y: bankBottom + 8), anchor: anchor)
                h += step
            }
        }
    }
}

enum PanelPreview {
    /// Renders the panel to a PNG, for checking the layout without clicking the menu bar.
    @MainActor static func writePNG(model: PanelModel, dark: Bool, to url: URL) throws {
        let view = PanelView(model: model)
            .background(dark ? Color(white: 0.13) : Color(white: 0.96))
            .environment(\.colorScheme, dark ? .dark : .light)
        let renderer = ImageRenderer(content: view)
        renderer.scale = 2
        guard let img = renderer.nsImage, let tiff = img.tiffRepresentation,
              let rep = NSBitmapImageRep(data: tiff), let png = rep.representation(using: .png, properties: [:])
        else { throw HealthError(status: 0, message: "could not render the panel") }
        try png.write(to: url)
    }
}
