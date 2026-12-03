import AppKit
import DesktopReadOnlyCore

@main
@MainActor
struct FixtureApp {
    static func main() {
        guard Bundle.main.bundleIdentifier == FixtureTarget.allowedBundle else { return }
        let app = NSApplication.shared
        let fixture = FixtureWindows()
        app.delegate = fixture
        app.setActivationPolicy(.regular)
        withExtendedLifetime(fixture) { app.run() }
    }
}

@MainActor
private final class FixtureWindows: NSObject, NSApplicationDelegate, NSWindowDelegate {
    private enum Sample: String, CaseIterable {
        case blue, orange

        var color: NSColor { self == .blue ? .systemBlue : .systemOrange }
        var origin: NSPoint { NSPoint(x: self == .blue ? 80 : 480, y: 160) }
    }

    private var windows: [Sample: NSWindow] = [:]

    func applicationDidFinishLaunching(_ notification: Notification) {
        let menu = NSMenu()
        let appItem = NSMenuItem()
        let commands = NSMenu()
        let show = NSMenuItem(title: "Show Test Windows", action: #selector(showWindows), keyEquivalent: "n")
        show.target = self
        commands.addItem(show)
        commands.addItem(NSMenuItem(title: "Close Window", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w"))
        commands.addItem(NSMenuItem(title: "Quit", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))
        menu.addItem(appItem)
        menu.setSubmenu(commands, for: appItem)
        NSApp.mainMenu = menu
        showWindows()
    }

    @objc private func showWindows() {
        for sample in Sample.allCases {
            if let window = windows[sample] {
                window.orderFront(nil)
            } else {
                open(sample)
            }
        }
    }

    private func open(_ sample: Sample) {
        let window = NSWindow(contentRect: NSRect(origin: sample.origin, size: NSSize(width: 360, height: 230)),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable],
                              backing: .buffered, defer: false)
        window.title = "Pack Desktop Test"
        window.identifier = NSUserInterfaceItemIdentifier(sample.rawValue)
        window.setAccessibilityIdentifier(FixtureTarget.accessibilityIdentifier(for: UUID()))
        window.isReleasedWhenClosed = false
        window.isRestorable = false
        window.delegate = self
        let body = NSStackView()
        body.orientation = .vertical
        body.spacing = 12
        body.alignment = .centerX
        body.translatesAutoresizingMaskIntoConstraints = false
        let label = NSTextField(labelWithString: "Synthetic window · \(sample.rawValue.capitalized)")
        label.textColor = sample.color
        label.font = .systemFont(ofSize: 20, weight: .semibold)
        body.addArrangedSubview(label)
        body.addArrangedSubview(NSTextField(labelWithString: "Close and use ⌘N to reopen."))
        if sample == .orange {
            body.addArrangedSubview(NSTextField(labelWithString: "Extra element for the AX isolation test."))
        }
        let content = NSView()
        content.addSubview(body)
        NSLayoutConstraint.activate([
            body.centerXAnchor.constraint(equalTo: content.centerXAnchor),
            body.centerYAnchor.constraint(equalTo: content.centerYAnchor)
        ])
        window.contentView = content
        windows[sample] = window
        window.makeKeyAndOrderFront(nil)
    }

    func windowWillClose(_ notification: Notification) {
        guard let window = notification.object as? NSWindow,
              let id = window.identifier, let sample = Sample(rawValue: id.rawValue),
              windows[sample] === window else { return }
        windows.removeValue(forKey: sample)
    }
}
