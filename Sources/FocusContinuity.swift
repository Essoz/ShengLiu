import Foundation
import CoreGraphics

// Defers a queued paste without consuming its text or changing the clipboard.
struct FocusValidationPending: Error {}

struct FocusRetryWindow {
    private var began: TimeInterval?
    var timeout: TimeInterval = 1
    mutating func shouldWait(at time: TimeInterval) -> Bool {
        if began == nil { began = time }
        return time - began! < timeout
    }
    mutating func reset() { began = nil }
}

// Safari can replace an AX object while keeping the same web editor focused.
// An object replacement is accepted only with independently matching document,
// geometry, complete text and selection. Missing evidence is never a match.
// These snapshots stay in memory for this recording only.
struct EditableFocusSnapshot {
    var role: String
    var identifier: String?
    var label: String?
    var document: String?
    var frame: CGRect?
    var text: String?
    var selection: NSRange?

    func matchesEditor(_ other: Self) -> Bool {
        guard ["AXTextField", "AXTextArea", "AXComboBox"].contains(role), role == other.role,
              let document, !document.isEmpty, document == other.document,
              let text, text == other.text,
              let selection, selection == other.selection,
              selection.location != NSNotFound, selection.location >= 0, selection.length >= 0,
              selection.location <= (text as NSString).length,
              selection.length <= (text as NSString).length - selection.location,
              let frame, let otherFrame = other.frame,
              frame.width > 0, frame.height > 0, otherFrame.width > 0, otherFrame.height > 0 else { return false }
        for pair in [(identifier, other.identifier), (label, other.label)] {
            if let a = pair.0, !a.isEmpty, let b = pair.1, !b.isEmpty, a != b { return false }
        }
        return zip([frame.minX, frame.minY, frame.width, frame.height],
                   [otherFrame.minX, otherFrame.minY, otherFrame.width, otherFrame.height])
            .allSatisfy { abs($0 - $1) <= 2 }
    }

    func inserting(_ value: String) -> Self? {
        guard let text, let selection, selection.location != NSNotFound,
              selection.location >= 0, selection.length >= 0,
              selection.location <= (text as NSString).length,
              selection.length <= (text as NSString).length - selection.location else { return nil }
        var result = self
        result.text = (text as NSString).replacingCharacters(in: selection, with: value)
        result.selection = NSRange(location: selection.location + (value as NSString).length, length: 0)
        return result
    }
}
