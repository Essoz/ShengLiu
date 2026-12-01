import AppKit

@main
struct ClipboardTests {
    static func main() throws {
        var checks = 0
        func expect(_ value: @autoclosure () -> Bool, _ message: String) {
            precondition(value(), message); checks += 1
        }
        // A private named board: tests never read or modify the user's clipboard.
        let board = NSPasteboard(name: NSPasteboard.Name("local.shengliu.tests.\(UUID())"))
        defer { board.releaseGlobally() }
        let rich = Data("{\\rtf1\\ansi original}".utf8)
        let picture = Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVQIHWP4z8DwHwAFgAI/ScLbtAAAAABJRU5ErkJggg==")!
        func original() {
            board.clearContents()
            let a = NSPasteboardItem(); a.setString("original", forType: .string)
            a.setData(rich, forType: .rtf)
            let b = NSPasteboardItem(); b.setData(picture, forType: .png)
            precondition(board.writeObjects([a, b]))
        }
        original()
        let lease = try PasteboardLease(board: board, text: "新的 API🙂")
        expect(board.string(forType: .string) == "新的 API🙂", "Paste payload unavailable")
        lease.restore()
        expect(board.pasteboardItems?.count == 2, "Clipboard lost an item")
        expect(board.pasteboardItems?.first?.string(forType: .string) == "original", "Clipboard text not restored")
        expect(board.pasteboardItems?.first?.data(forType: .rtf) == rich, "Rich text representation lost")
        expect(board.pasteboardItems?.last?.data(forType: .png) == picture, "Image representation lost")
        let concurrent = try PasteboardLease(board: board, text: "temporary")
        board.clearContents(); board.setString("new user copy", forType: .string)
        concurrent.restore(); concurrent.restore()
        expect(board.string(forType: .string) == "new user copy", "Overwrote a newer user copy")
        board.clearContents()
        let empty = try PasteboardLease(board: board, text: "temporary")
        empty.restore()
        expect(board.pasteboardItems?.isEmpty != false, "Originally empty clipboard gained content")

        original()
        var scheduled: [(TimeInterval, () -> Void)] = []
        var holdingModifiers = false
        let queue = ClipboardPasteQueue(board: board, schedule: { scheduled.append(($0, $1)) }, modifiersDown: { holdingModifiers })
        func nextTick() { let action = scheduled.removeFirst().1; action() }
        let owner = UUID(); let secondOwner = UUID()
        var seen: [String] = []; var complete = 0; var drained = false
        func enqueue(_ owner: UUID, _ text: String, valid: @escaping () throws -> Void = {}) {
            queue.enqueue(owner: owner, text: text, validate: valid,
                          post: { payload in
                              precondition(payload == board.string(forType: .string))
                              seen.append(payload)
                          }, result: { if case .success = $0 { complete += 1 } })
        }
        enqueue(owner, "第一句"); enqueue(owner, "second")
        queue.whenDrained(owner: owner) { drained = true }
        expect(seen == ["第一句"], "Pastes overlapped")
        expect(!drained && complete == 0, "Finish fired before target could consume clipboard")
        expect(scheduled.first?.0 == 1.5, "Rich editor grace interval missing")
        nextTick()
        expect(seen == ["第一句", "second"] && complete == 1, "Queued phrase not sent in order")
        expect(!drained, "Finish fired with outstanding paste")
        nextTick()
        expect(drained && complete == 2, "Finish did not drain all pastes")
        expect(board.string(forType: .string) == "original", "Queue left temporary clipboard behind")

        // Close while one paste is in flight, then start a fresh recording.
        enqueue(owner, "in flight"); enqueue(owner, "must not paste")
        queue.cancel(owner: owner)
        enqueue(secondOwner, "new recording")
        nextTick(); nextTick()
        expect(!seen.contains("must not paste"), "Cancelled recording typed later")
        expect(seen.last == "new recording", "New recording did not resume")
        expect(board.string(forType: .string) == "original", "New session snapshotted old temporary clipboard")

        // Reject a queued job at delivery time if the user switched fields.
        var valid = true; var rejected = false
        enqueue(owner, "valid first")
        queue.enqueue(owner: owner, text: "invalid second", validate: {
            if !valid { throw VoiceError.message("focus changed") }
        }, post: { _ in preconditionFailure("Typed after focus changed") }, result: { if case .failure = $0 { rejected = true } })
        valid = false; nextTick()
        expect(rejected, "Missing validation at actual delivery time")
        expect(board.string(forType: .string) == "original", "Rejected delivery modified clipboard")

        enqueue(owner, "start"); enqueue(owner, " API"); enqueue(owner, " 中英"); enqueue(owner, "🙂")
        nextTick()
        expect(seen.last == " API 中英🙂", "Rapid streaming updates were not combined in order")
        nextTick()
        expect(board.string(forType: .string) == "original", "Combined updates left temporary clipboard content")

        var refreshingFocus = true
        let beforeRefresh = seen.count
        var refreshDrained = false
        func refreshedValidation() throws { if refreshingFocus { throw FocusValidationPending() } }
        enqueue(owner, "tail", valid: refreshedValidation)
        enqueue(owner, " words", valid: refreshedValidation)
        queue.whenDrained(owner: owner) { refreshDrained = true }
        expect(seen.count == beforeRefresh, "A paste escaped while Safari focus was unverified")
        expect(board.string(forType: .string) == "original", "Focus refresh overwrote the clipboard")
        expect(!refreshDrained, "Finishing discarded a tail waiting for focus recovery")
        refreshingFocus = false; nextTick()
        expect(seen.last == "tail words" && seen.count == beforeRefresh + 1, "Focus recovery lost, reordered or duplicated text")
        nextTick()
        expect(refreshDrained && board.string(forType: .string) == "original", "Recovered paste did not drain and restore")

        refreshingFocus = true
        enqueue(owner, "cancelled refresh", valid: refreshedValidation)
        queue.cancel(owner: owner)
        refreshingFocus = false; nextTick()
        expect(!seen.contains("cancelled refresh"), "Cancelled focus retry typed into a later target")

        var validationCalls = 0
        enqueue(owner, "lease retry", valid: {
            validationCalls += 1
            if validationCalls == 2 { throw FocusValidationPending() }
        })
        expect(board.string(forType: .string) == "original" && seen.last != "lease retry",
               "Focus loss after lease creation did not restore the clipboard")
        nextTick(); nextTick()
        expect(seen.last == "lease retry", "Focus retry after lease creation lost its text")

        holdingModifiers = true
        let previousCount = seen.count
        enqueue(owner, "after release")
        expect(seen.count == previousCount, "Pasted while hotkey modifiers were held")
        holdingModifiers = false; nextTick(); nextTick()
        expect(seen.last == "after release", "Modifier release did not resume paste")
        enqueue(owner, "quitting"); queue.restoreBeforeTermination()
        expect(board.string(forType: .string) == "original", "App exit left a temporary clipboard")
        nextTick()

        let userKey = CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: true)!
        userKey.flags = []
        expect(CompatibilityInputPolicy.shouldStop(NSEvent(cgEvent: userKey)!), "Manual typing did not stop output")
        let hotkey = CGEvent(keyboardEventSource: nil, virtualKey: 49, keyDown: true)!
        hotkey.flags = [.maskControl, .maskAlternate]
        expect(!CompatibilityInputPolicy.shouldStop(NSEvent(cgEvent: hotkey)!), "Dictation hotkey cancelled pending final output")
        let ownPaste = CGEvent(keyboardEventSource: nil, virtualKey: 9, keyDown: true)!
        ownPaste.flags = .maskCommand; ownPaste.setIntegerValueField(.eventSourceUserData, value: ClipboardPasteQueue.eventTag)
        expect(!CompatibilityInputPolicy.shouldStop(NSEvent(cgEvent: ownPaste)!), "Own paste interrupted recording")
        let click = CGEvent(mouseEventSource: nil, mouseType: .leftMouseDown, mouseCursorPosition: .zero, mouseButton: .left)!
        expect(CompatibilityInputPolicy.shouldStop(NSEvent(cgEvent: click)!), "Mouse interaction did not stop output")
        print("PASS: \(checks) clipboard, ordered paste, cancellation, modifier and interaction checks")
    }
}
