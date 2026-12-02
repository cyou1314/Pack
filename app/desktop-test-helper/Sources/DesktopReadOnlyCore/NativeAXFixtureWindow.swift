import AppKit
import ApplicationServices
import CoreGraphics
import Foundation

package struct DesktopPermissionSnapshot: Encodable {
    package let accessibility: Bool
    package let screenRecording: Bool

    /// Both calls are preflights. Never call a TCC request or prompt API.
    package static func preflight() -> Self {
        let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: false] as CFDictionary
        return Self(accessibility: AXIsProcessTrustedWithOptions(options),
                    screenRecording: CGPreflightScreenCaptureAccess())
    }
}

/// Minimal result: no AX title, description, value, text or screenshot bytes.
/// Until synthetic window isolation is accepted, only structural metadata
/// can be produced even by this non-exported native reader.
package struct AXFixtureSummary: Equatable {
    package let nodes: Int
    package let maximumDepth: Int
}

/// A platform identity pin. Never resolve a model-provided title, PID alone,
/// focused window or system-wide AX tree. The approved window must expose a
/// unique nonce and remain the same AX element of the original app instance.
/// Not exposed by the executable until the trusted supervisor bridge exists.
@MainActor
package final class NativeAXFixtureWindow {
    private let target: FixtureTarget
    private let application: NSRunningApplication
    private let appElement: AXUIElement
    private let window: AXUIElement
    private let access: BoundedAXRead

    private init(binding: OperationBinding, gate: ReadOnlyOperationGate) throws {
        let target = binding.target
        let access = BoundedAXRead(binding: binding, gate: gate)
        try access.assertCurrent()
        guard DesktopPermissionSnapshot.preflight().accessibility else {
            throw DesktopReadOnlyError.permissionMissing
        }
        guard let app = NSRunningApplication(processIdentifier: target.pid),
              Self.matches(app, target) else { throw DesktopReadOnlyError.targetChanged }
        let element = AXUIElementCreateApplication(target.pid)
        let candidates = try access.windows(element, target)
        guard candidates.count == 1, let pinned = candidates.first else {
            throw DesktopReadOnlyError.targetChanged
        }
        self.target = target
        self.application = app
        self.appElement = element
        self.window = pinned
        self.access = access
    }

    private static func matches(_ app: NSRunningApplication, _ target: FixtureTarget) -> Bool {
        !app.isTerminated && app.bundleIdentifier == target.bundleID &&
            app.processIdentifier == target.pid && app.launchDate == target.launchDate &&
            app.bundleURL?.standardizedFileURL.resolvingSymlinksInPath() == target.bundleURL
    }

    private static func belongs(_ element: AXUIElement, _ target: FixtureTarget) -> Bool {
        var pid: pid_t = 0
        return AXUIElementGetPid(element, &pid) == .success && pid == target.pid
    }

    @MainActor
    private struct BoundedAXRead {
        let binding: OperationBinding
        let gate: ReadOnlyOperationGate

        func assertCurrent() throws { try gate.assertCurrent(binding) }

        private func prepare(_ element: AXUIElement) throws {
            let timeout = try gate.messagingTimeout(for: binding)
            guard AXUIElementSetMessagingTimeout(element, timeout) == .success else {
                throw DesktopReadOnlyError.unavailable
            }
            try assertCurrent()
        }

        func attr(_ element: AXUIElement, _ name: String) throws -> CFTypeRef {
            try prepare(element)
            var value: CFTypeRef?
            let result = AXUIElementCopyAttributeValue(element, name as CFString, &value)
            try assertCurrent()
            guard result == .success, let value else { throw DesktopReadOnlyError.unavailable }
            return value
        }

        func elements(_ element: AXUIElement, _ name: String, limit: Int,
                      missingIsEmpty: Bool = false) throws -> [AXUIElement] {
            try prepare(element)
            var count: CFIndex = 0
            let result = AXUIElementGetAttributeValueCount(element, name as CFString, &count)
            try assertCurrent()
            if missingIsEmpty && (result == .attributeUnsupported || result == .noValue) { return [] }
            guard result == .success, count >= 0 else { throw DesktopReadOnlyError.unavailable }
            guard count <= limit else { throw DesktopReadOnlyError.limitExceeded }
            if count == 0 { return [] }
            try prepare(element)
            var values: CFArray?
            let copied = AXUIElementCopyAttributeValues(element, name as CFString, 0, count, &values)
            try assertCurrent()
            guard copied == .success, let items = values as? [AXUIElement], items.count == count else {
                throw DesktopReadOnlyError.unavailable
            }
            return items
        }

        func windows(_ element: AXUIElement, _ target: FixtureTarget) throws -> [AXUIElement] {
            try elements(element, kAXWindowsAttribute as String, limit: 16).filter {
                guard NativeAXFixtureWindow.belongs($0, target) else {
                    throw DesktopReadOnlyError.targetChanged
                }
                // The synthetic app supplies a bounded identifier on every window.
                // A failed identity lookup cannot prove uniqueness.
                guard let identifier = try attr($0, kAXIdentifierAttribute as String) as? String,
                      identifier.utf8.count <= 64 else { throw DesktopReadOnlyError.unavailable }
                return identifier == target.axIdentifier
            }
        }
    }

    private func assertPinned() throws {
        try access.assertCurrent()
        guard DesktopPermissionSnapshot.preflight().accessibility,
              let current = NSRunningApplication(processIdentifier: target.pid),
              Self.matches(current, target), application.isEqual(current),
              Self.belongs(window, target) else { throw DesktopReadOnlyError.targetChanged }
        let matches = try access.windows(appElement, target)
        guard matches.count == 1, let currentWindow = matches.first,
              CFEqual(currentWindow, window) else { throw DesktopReadOnlyError.targetChanged }
    }

    /// Bound every tree walk to the approved AX window; reject uncertainty.
    /// Reads only roles, identifiers, window membership and bounded children.
    package static func summarize(binding: OperationBinding, gate: ReadOnlyOperationGate) throws -> AXFixtureSummary {
        guard binding.action == .readAX else { throw DesktopReadOnlyError.denied }
        try gate.begin(binding)
        defer { gate.stop() }
        return try NativeAXFixtureWindow(binding: binding, gate: gate).summarize()
    }

    private func summarize() throws -> AXFixtureSummary {
        try assertPinned()
        var seen: [AXUIElement] = []
        var maximumDepth = 0
        func visit(_ element: AXUIElement, depth: Int) throws {
            try access.assertCurrent()
            guard depth <= 8, seen.count < 200 else { throw DesktopReadOnlyError.limitExceeded }
            guard Self.belongs(element, target), !seen.contains(where: { CFEqual($0, element) }) else {
                throw DesktopReadOnlyError.targetChanged
            }
            if depth != 1 {
                let owner = try access.attr(element, kAXWindowAttribute as String)
                guard CFGetTypeID(owner) == AXUIElementGetTypeID(), CFEqual(owner, window) else {
                    throw DesktopReadOnlyError.targetChanged
                }
            }
            guard let role = try access.attr(element, kAXRoleAttribute as String) as? String,
                  role.utf8.count <= 64 else { throw DesktopReadOnlyError.unavailable }
            seen.append(element)
            maximumDepth = max(maximumDepth, depth)
            // Do not traverse secure fields or read values/labels of any node.
            if role == "AXSecureTextField" || role == "AXTextField" || role == "AXTextArea" { return }
            let children = try access.elements(element, kAXChildrenAttribute as String,
                                             limit: 200 - seen.count, missingIsEmpty: true)
            for child in children { try visit(child, depth: depth + 1) }
        }
        try visit(window, depth: 1)
        try assertPinned()
        try access.assertCurrent()
        return AXFixtureSummary(nodes: seen.count, maximumDepth: maximumDepth)
    }
}
