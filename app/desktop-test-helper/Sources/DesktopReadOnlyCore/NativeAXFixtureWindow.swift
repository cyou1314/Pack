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

    package init(target: FixtureTarget) throws {
        guard DesktopPermissionSnapshot.preflight().accessibility else {
            throw DesktopReadOnlyError.permissionMissing
        }
        guard let app = NSRunningApplication(processIdentifier: target.pid),
              Self.matches(app, target) else { throw DesktopReadOnlyError.targetChanged }
        let element = AXUIElementCreateApplication(target.pid)
        guard AXUIElementSetMessagingTimeout(element, 0.25) == .success else {
            throw DesktopReadOnlyError.unavailable
        }
        let candidates = try Self.windows(element, target)
        guard candidates.count == 1, let pinned = candidates.first else {
            throw DesktopReadOnlyError.targetChanged
        }
        self.target = target
        self.application = app
        self.appElement = element
        self.window = pinned
        try assertPinned()
    }

    private static func matches(_ app: NSRunningApplication, _ target: FixtureTarget) -> Bool {
        !app.isTerminated && app.bundleIdentifier == target.bundleID &&
            app.processIdentifier == target.pid && app.launchDate == target.launchDate &&
            app.bundleURL?.standardizedFileURL.resolvingSymlinksInPath() == target.bundleURL
    }

    private static func attr(_ element: AXUIElement, _ name: String) throws -> CFTypeRef {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success,
              let value else { throw DesktopReadOnlyError.unavailable }
        return value
    }

    private static func belongs(_ element: AXUIElement, _ target: FixtureTarget) -> Bool {
        var pid: pid_t = 0
        return AXUIElementGetPid(element, &pid) == .success && pid == target.pid
    }

    private static func elements(_ element: AXUIElement, _ name: String,
                                 limit: Int, missingIsEmpty: Bool = false) throws -> [AXUIElement] {
        var count: CFIndex = 0
        let result = AXUIElementGetAttributeValueCount(element, name as CFString, &count)
        if missingIsEmpty && (result == .attributeUnsupported || result == .noValue) { return [] }
        guard result == .success, count >= 0 else { throw DesktopReadOnlyError.unavailable }
        guard count <= limit else { throw DesktopReadOnlyError.limitExceeded }
        if count == 0 { return [] }
        var values: CFArray?
        guard AXUIElementCopyAttributeValues(element, name as CFString, 0, count, &values) == .success,
              let items = values as? [AXUIElement], items.count == count else {
            throw DesktopReadOnlyError.unavailable
        }
        return items
    }

    private static func windows(_ element: AXUIElement, _ target: FixtureTarget) throws -> [AXUIElement] {
        try elements(element, kAXWindowsAttribute as String, limit: 16).filter {
            guard belongs($0, target) else { throw DesktopReadOnlyError.targetChanged }
            // Only identifiers of the controlled synthetic app are inspected.
            // Missing identifiers are not eligible; no title fallback.
            return (try? attr($0, kAXIdentifierAttribute as String) as? String) == target.axIdentifier
        }
    }

    private func assertPinned() throws {
        guard DesktopPermissionSnapshot.preflight().accessibility,
              let current = NSRunningApplication(processIdentifier: target.pid),
              Self.matches(current, target), application.isEqual(current),
              Self.belongs(window, target) else { throw DesktopReadOnlyError.targetChanged }
        let matches = try Self.windows(appElement, target)
        guard matches.count == 1, let currentWindow = matches.first,
              CFEqual(currentWindow, window) else { throw DesktopReadOnlyError.targetChanged }
    }

    /// Bound every tree walk to the approved AX window; reject uncertainty.
    /// Reads only roles, identifiers, window membership and bounded children.
    package func summarize(binding: OperationBinding, gate: ReadOnlyOperationGate) throws -> AXFixtureSummary {
        guard binding.action == .readAX, binding.target == target else { throw DesktopReadOnlyError.denied }
        try gate.begin(binding)
        defer { gate.stop() }
        try assertPinned()
        var seen: [AXUIElement] = []
        var maximumDepth = 0
        func visit(_ element: AXUIElement, depth: Int) throws {
            try gate.assertCurrent(binding)
            guard depth <= 8, seen.count < 200 else { throw DesktopReadOnlyError.limitExceeded }
            guard Self.belongs(element, target), !seen.contains(where: { CFEqual($0, element) }) else {
                throw DesktopReadOnlyError.targetChanged
            }
            if depth != 1 {
                let owner = try Self.attr(element, kAXWindowAttribute as String)
                guard CFGetTypeID(owner) == AXUIElementGetTypeID(), CFEqual(owner, window) else {
                    throw DesktopReadOnlyError.targetChanged
                }
            }
            guard let role = try Self.attr(element, kAXRoleAttribute as String) as? String,
                  role.utf8.count <= 64 else { throw DesktopReadOnlyError.unavailable }
            seen.append(element)
            maximumDepth = max(maximumDepth, depth)
            // Do not traverse secure fields or read values/labels of any node.
            if role == "AXSecureTextField" || role == "AXTextField" || role == "AXTextArea" { return }
            let children = try Self.elements(element, kAXChildrenAttribute as String,
                                             limit: 200 - seen.count, missingIsEmpty: true)
            for child in children { try visit(child, depth: depth + 1) }
        }
        try visit(window, depth: 1)
        try assertPinned()
        try gate.assertCurrent(binding)
        return AXFixtureSummary(nodes: seen.count, maximumDepth: maximumDepth)
    }
}
