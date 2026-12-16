import Foundation

/// Ephemeral text written only by the manual editor. No source for a Pack task,
/// conversation or clipboard is injected. The sole output is an explicit copy.
struct FreefallManualHandoff {
    static let maximumBytes = 1024

    enum Feedback: Equatable {
        case none
        case inputTooLong
        case copied
        case clipboardWriteFailed
    }

    private(set) var text = ""
    private(set) var feedback: Feedback = .none

    var canCopy: Bool {
        feedback != .inputTooLong &&
        !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    static func fits(_ text: String) -> Bool {
        text.utf8.prefix(maximumBytes + 1).count <= maximumBytes
    }

    mutating func acceptEditorText(_ text: String) {
        guard Self.fits(text) else {
            rejectOversizedEdit()
            return
        }
        self.text = text
        feedback = .none
    }

    /// Keep the previous visible draft, but prevent copying it as if an
    /// oversized replacement had succeeded. A valid edit or Clear resets it.
    mutating func rejectOversizedEdit() {
        feedback = .inputTooLong
    }

    @discardableResult
    mutating func copyAll(to write: (String) -> Bool) -> Bool {
        guard canCopy else { return false }
        let ok = write(text)
        feedback = ok ? .copied : .clipboardWriteFailed
        return ok
    }

    mutating func cancel() {
        text = ""
        feedback = .none
    }
}
