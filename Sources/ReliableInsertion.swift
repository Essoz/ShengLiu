import Foundation

// The recording owns only the original selection and its dictated replacement.
// A retry replaces that owned span with a desired value, never blindly appends.
struct ReliableInsertion {
    let original: String
    let selection: NSRange
    let text: String

    init(original: String, selection: NSRange, text: String) throws {
        _ = try OwnedText(original: original, selection: selection)
        self.original = original; self.selection = selection; self.text = text
    }

    var expected: String {
        (original as NSString).replacingCharacters(in: selection, with: text)
    }
    var caret: NSRange { NSRange(location: selection.location + text.utf16.count, length: 0) }

    func replacementRange(in actual: String) throws -> NSRange? {
        let value = Array(actual.utf16)
        if value == Array(expected.utf16) { return nil }
        let originalUnits = Array(original.utf16)
        if value == originalUnits { return selection }
        let prefix = originalUnits.prefix(selection.location)
        let suffix = originalUnits.dropFirst(selection.location + selection.length)
        guard value.count >= prefix.count + suffix.count,
              value.starts(with: prefix), value.suffix(suffix.count).elementsEqual(suffix) else {
            throw VoiceError.message("输入框中原有的内容已改变，已停止自动补写。")
        }
        let inserted = value.dropFirst(prefix.count).prefix(value.count - prefix.count - suffix.count)
        guard Array(text.utf16).starts(with: inserted) else {
            throw VoiceError.message("输入框出现了不属于这次语音的修改，已停止自动补写。")
        }
        return NSRange(location: prefix.count, length: inserted.count)
    }
}
