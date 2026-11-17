import AppKit

/// A full-screen, always-on-top black overlay on every display. Stays up until `hide()`.
final class LockScreen {
    private var windows: [NSWindow] = []
    private var headlines: [NSTextField] = []
    private var details: [NSTextField] = []
    private var keyBuffer = ""
    private var observer: Any?
    private var keyMonitor: Any?
    /// When set, shown in the middle of the main screen instead of the two text lines.
    private var content: NSView?
    /// Runs for the emergency unlock: the button on the lock screen, or the typed phrase.
    /// Neither needs the network or the sign-in.
    var onEmergencyPhrase: (() -> Void)?
    var emergencyPhrase: String?

    /// Test homes only: FITLOCK_DRY_LOCK records a lock without covering the real screen.
    private static let dry = ProcessInfo.processInfo.environment["FITLOCK_HOME"] != nil
        && ProcessInfo.processInfo.environment["FITLOCK_DRY_LOCK"] != nil
    private var dryShown = false

    var isShowing: Bool { !windows.isEmpty || dryShown }

    private static let kiosk: NSApplication.PresentationOptions = [
        .hideDock, .hideMenuBar, .disableAppleMenu, .disableProcessSwitching,
        .disableForceQuit, .disableSessionTermination, .disableHideApplication,
    ]

    func show(headline: String, detail: String) {
        content = nil
        raise()
        update(headline: headline, detail: detail)
        reassert()
    }

    /// Locks the screen around an interactive view, such as the morning ritual.
    func show(content view: NSView) {
        content = view
        if windows.isEmpty { raise() } else { rebuild() }
        reassert()
    }

    private func raise() {
        if Self.dry { dryShown = true; return }
        guard windows.isEmpty else { return }
        NSApp.presentationOptions = Self.kiosk
        build()
        observer = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main
        ) { [weak self] _ in self?.rebuild() }
        // Watches every key, so the emergency phrase works even while a text field has focus.
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            if let c = event.characters { self?.handleKey(c) }
            return event
        }
    }

    func update(headline: String, detail: String) {
        headlines.forEach { $0.stringValue = headline }
        details.forEach { $0.stringValue = detail }
    }

    /// Call every second while locked: keeps the overlay in front and focused.
    func reassert() {
        guard !windows.isEmpty else { return }
        NSApp.activate(ignoringOtherApps: true)
        for w in windows { w.orderFrontRegardless() }
        windows.first?.makeKey()
    }

    func hide() {
        dryShown = false
        if let observer { NotificationCenter.default.removeObserver(observer) }
        observer = nil
        if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
        keyMonitor = nil
        content?.removeFromSuperview()
        content = nil
        windows.forEach { $0.orderOut(nil) }
        windows = []; headlines = []; details = []; keyBuffer = ""
        NSApp.presentationOptions = []
    }

    private func rebuild() {
        let h = headlines.first?.stringValue ?? "", d = details.first?.stringValue ?? ""
        windows.forEach { $0.orderOut(nil) }
        windows = []; headlines = []; details = []
        build()
        update(headline: h, detail: d)
        reassert()
    }

    private func build() {
        for screen in NSScreen.screens {
            let w = KioskWindow(contentRect: screen.frame, styleMask: .borderless, backing: .buffered, defer: false, screen: screen)
            w.level = NSWindow.Level(rawValue: Int(CGShieldingWindowLevel()) + 1)
            w.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
            w.backgroundColor = .black
            w.isOpaque = true
            w.hidesOnDeactivate = false
            w.isReleasedWhenClosed = false
            w.ignoresMouseEvents = false
            let (view, headline, detail) = makeView(frame: screen.frame)
            w.contentView = view
            if let content, windows.isEmpty {
                headline.isHidden = true; detail.isHidden = true
                content.removeFromSuperview()
                content.translatesAutoresizingMaskIntoConstraints = false
                view.addSubview(content)
                NSLayoutConstraint.activate([
                    content.centerXAnchor.constraint(equalTo: view.centerXAnchor),
                    content.centerYAnchor.constraint(equalTo: view.centerYAnchor),
                ])
            }
            headlines.append(headline); details.append(detail); windows.append(w)
            w.setFrame(screen.frame, display: true)
        }
    }

    /// One screen's lock: the two text lines and, at the bottom, the emergency unlock.
    func makeView(frame: NSRect) -> (LockView, NSTextField, NSTextField) {
        let view = LockView(frame: frame)
        let headline = Self.label(size: 44, weight: .semibold, color: .white)
        let detail = Self.label(size: 20, weight: .regular, color: NSColor(white: 0.7, alpha: 1))
        let emergency = NSButton(title: "", target: self, action: #selector(emergencyClicked))
        emergency.isBordered = false
        emergency.attributedTitle = NSAttributedString(string: "Emergency unlock", attributes: [
            .font: NSFont.systemFont(ofSize: 15), .foregroundColor: NSColor(white: 0.55, alpha: 1),
        ])
        emergency.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(headline); view.addSubview(detail); view.addSubview(emergency)
        NSLayoutConstraint.activate([
            headline.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            headline.centerYAnchor.constraint(equalTo: view.centerYAnchor, constant: -30),
            headline.widthAnchor.constraint(lessThanOrEqualTo: view.widthAnchor, multiplier: 0.8),
            detail.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            detail.topAnchor.constraint(equalTo: headline.bottomAnchor, constant: 24),
            detail.widthAnchor.constraint(lessThanOrEqualTo: view.widthAnchor, multiplier: 0.8),
            emergency.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            emergency.bottomAnchor.constraint(equalTo: view.bottomAnchor, constant: -48),
        ])
        return (view, headline, detail)
    }

    @objc private func emergencyClicked() { onEmergencyPhrase?() }

    private static func label(size: CGFloat, weight: NSFont.Weight, color: NSColor) -> NSTextField {
        let l = NSTextField(wrappingLabelWithString: "")
        l.font = .systemFont(ofSize: size, weight: weight)
        l.textColor = color
        l.alignment = .center
        l.isSelectable = false
        l.translatesAutoresizingMaskIntoConstraints = false
        return l
    }

    private func handleKey(_ chars: String) {
        guard let phrase = emergencyPhrase, !phrase.isEmpty else { return }
        keyBuffer += chars
        if keyBuffer.count > 512 { keyBuffer = String(keyBuffer.suffix(256)) }
        if keyBuffer.hasSuffix(phrase) { keyBuffer = ""; onEmergencyPhrase?() }
    }
}

/// A borderless window refuses the keyboard unless it says it can be key.
final class KioskWindow: NSWindow {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
}

final class LockView: NSView {
    override var acceptsFirstResponder: Bool { true }
    override func keyDown(with event: NSEvent) {}
    override func draw(_ dirtyRect: NSRect) { NSColor.black.setFill(); dirtyRect.fill() }
}
