import AVFoundation
import AppKit
import SwiftUI
import WebKit

enum Morning {
    /// The day a moment belongs to for the ritual. Hours before `fromHour` count as the night before.
    static func day(_ date: Date, fromHour: Int) -> String {
        Daemon.dayString(date.addingTimeInterval(-Double(fromHour) * 3600))
    }
}

final class MorningModel: ObservableObject {
    enum Phase { case ready, meditating, list }

    @Published var phase: Phase
    @Published var remaining: TimeInterval
    @Published var text = ""
    let total: TimeInterval
    let video: String
    var onMeditated: (() -> Void)?
    var onList: ((String) -> Void)?
    private var endsAt = Date()
    private var timer: Timer?

    init(minutes: Double, video: String, meditated: Bool) {
        total = minutes * 60
        remaining = minutes * 60
        self.video = video
        phase = meditated ? .list : .ready
    }

    func begin() {
        endsAt = Date().addingTimeInterval(total)
        phase = .meditating
        let t = Timer(timeInterval: 0.25, repeats: true) { [weak self] _ in self?.step() }
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    private func step() {
        remaining = max(0, endsAt.timeIntervalSinceNow)
        guard remaining <= 0 else { return }
        timer?.invalidate(); timer = nil
        Bell.ring()
        phase = .list
        onMeditated?()
    }

    func stop() { timer?.invalidate(); timer = nil }

    func submit() {
        let list = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if !list.isEmpty { onList?(list) }
    }
}

struct MorningView: View {
    @ObservedObject var model: MorningModel
    @FocusState private var typing: Bool
    private let accent = Color(red: 0.16, green: 0.64, blue: 0.52)

    var body: some View {
        VStack(spacing: 28) {
            switch model.phase {
            case .ready:
                Text("Sit still for \(Int((model.total / 60).rounded())) minutes")
                    .font(.system(size: 44, weight: .semibold))
                button("Begin") { model.begin() }
            case .meditating:
                Text(clock(model.remaining))
                    .font(.system(size: 96, weight: .light, design: .rounded))
                    .monospacedDigit()
                CalmSound(video: model.video)
                    .frame(width: 320, height: 180)
                    .opacity(0.6)
            case .list:
                Text("What are you doing today?")
                    .font(.system(size: 44, weight: .semibold))
                TextEditor(text: $model.text)
                    .font(.system(size: 20))
                    .scrollContentBackground(.hidden)
                    .padding(14)
                    .background(Color(white: 0.12), in: RoundedRectangle(cornerRadius: 10))
                    .frame(height: 260)
                    .focused($typing)
                    .onAppear { DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { typing = true } }
                    .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)) { _ in
                        typing = true
                    }
                button("Start the day") { model.submit() }
                    .disabled(model.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .foregroundStyle(.white)
        .frame(width: 720)
        .padding(40)
        .environment(\.colorScheme, .dark)
    }

    private func button(_ title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title).font(.system(size: 20, weight: .medium)).padding(.horizontal, 28).padding(.vertical, 10)
        }
        .buttonStyle(.borderedProminent)
        .tint(accent)
        .keyboardShortcut(.defaultAction)
    }

    private func clock(_ seconds: TimeInterval) -> String {
        let s = Int(seconds.rounded(.up))
        return "\(s / 60):\(String(format: "%02d", s % 60))"
    }
}

/// Streams a YouTube video for its sound. It plays only while this view is on screen.
struct CalmSound: NSViewRepresentable {
    let video: String

    func makeNSView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.mediaTypesRequiringUserActionForPlayback = []
        let web = WKWebView(frame: .zero, configuration: config)
        web.setValue(false, forKey: "drawsBackground")
        let id = video.filter { $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" }
        let html = """
        <html><body style="margin:0;background:#000">
        <iframe width="100%" height="100%" frameborder="0" allow="autoplay; encrypted-media"
          src="https://www.youtube.com/embed/\(id)?autoplay=1&controls=0&loop=1&playlist=\(id)&rel=0"></iframe>
        </body></html>
        """
        // YouTube refuses embeds that come from no site at all, so the page claims fitlock's own.
        web.loadHTMLString(html, baseURL: URL(string: "https://fitlock-app.vercel.app"))
        return web
    }

    func updateNSView(_ web: WKWebView, context: Context) {}

    static func dismantleNSView(_ web: WKWebView, coordinator: ()) {
        web.loadHTMLString("", baseURL: nil)
    }
}

/// A struck-bell tone made from a few decaying partials, so no sound file ships with fitlock.
enum Bell {
    private static var player: AVAudioPlayer?

    static func ring() {
        let rate = 44100.0, seconds = 7.0
        let partials: [(ratio: Double, gain: Double, decay: Double)] = [
            (1.0, 1.0, 2.2), (2.0, 0.6, 1.6), (2.76, 0.4, 1.1), (5.4, 0.25, 0.7), (8.93, 0.12, 0.4),
        ]
        let base = 440.0
        var pcm = Data(capacity: Int(rate * seconds) * 2)
        for i in 0..<Int(rate * seconds) {
            let t = Double(i) / rate
            var v = 0.0
            for p in partials { v += p.gain * exp(-t / p.decay) * sin(2 * .pi * base * p.ratio * t) }
            let attack = min(1, t / 0.004)
            var sample = Int16(max(-1, min(1, v * 0.32 * attack)) * 32767).littleEndian
            withUnsafeBytes(of: &sample) { pcm.append(contentsOf: $0) }
        }
        var wav = Data()
        func put<T: FixedWidthInteger>(_ value: T) { var v = value.littleEndian; withUnsafeBytes(of: &v) { wav.append(contentsOf: $0) } }
        wav.append(contentsOf: Array("RIFF".utf8)); put(UInt32(36 + pcm.count))
        wav.append(contentsOf: Array("WAVEfmt ".utf8)); put(UInt32(16)); put(UInt16(1)); put(UInt16(1))
        put(UInt32(rate)); put(UInt32(rate * 2)); put(UInt16(2)); put(UInt16(16))
        wav.append(contentsOf: Array("data".utf8)); put(UInt32(pcm.count))
        wav.append(pcm)
        player = try? AVAudioPlayer(data: wav)
        player?.play()
    }
}
