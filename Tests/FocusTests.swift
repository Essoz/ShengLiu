import Foundation
import CoreGraphics

@main
struct FocusTests {
    final class Node {
        var role: String
        var focused = false
        var pid = 100
        var focusChild: Node?
        var children: [Node] = []
        init(_ role: String) { self.role = role }
    }
    static func main() {
        var checks = 0
        func check(_ value: Bool, _ message: String) { precondition(value, message); checks += 1 }
        let resolver = FocusSearch<Node>(same: { $0 === $1 }, belongsToTarget: { $0.pid == 100 },
            role: { $0.role }, focusedChild: { $0.focusChild }, isFocused: { $0.focused }, children: { $0.children })
        let window = Node("AXWindow"), web = Node("AXWebArea"), editor = Node("AXTextArea")
        let unrelated = Node("AXTextField")
        window.children = [unrelated, web]; web.children = [editor]
        check(resolver.resolve(candidates: [editor], window: window) === editor, "System focus must work without app focus")
        check(resolver.resolve(candidates: [], window: window) == nil, "Must not pick an arbitrary editable field")
        editor.focused = true
        check(resolver.resolve(candidates: [web], window: window) === editor, "Focused descendant inside web container was missed")
        check(resolver.resolve(candidates: [], window: window) === editor, "Focused window fallback was missed")
        editor.focused = false; web.focusChild = editor
        check(resolver.resolve(candidates: [web], window: window) === editor, "Explicit nested focus pointer was ignored")
        let secure = Node("AXTextField")
        check(resolver.resolve(candidates: [secure], window: window) === secure, "Do not fall back away from a secure field; caller rejects it")
        let button = Node("AXButton")
        check(resolver.resolve(candidates: [button], window: window) === button, "Button focus must not target a background editor")
        let foreign = Node("AXTextArea"); foreign.pid = 200
        check(resolver.resolve(candidates: [foreign], window: nil) == nil, "Cross-process focus leaked")
        web.focusChild = nil
        check(resolver.resolve(candidates: [web, editor], window: nil) === editor, "Authoritative later candidate was hidden by earlier traversal")
        web.children = [web]
        check(resolver.resolve(candidates: [web], window: nil) == nil, "AX cycle was not bounded")
        var limited = resolver; limited.nodeLimit = 1
        web.children = [editor]; editor.focused = true
        check(limited.resolve(candidates: [web], window: nil) == nil, "Node limit was ignored")
        var expired = resolver; expired.shouldContinue = { false }
        check(expired.resolve(candidates: [editor], window: nil) == nil, "Time budget was ignored")

        let original = EditableFocusSnapshot(role: "AXTextArea", identifier: "composer", label: "Message",
            document: "https://example.test/conversation/one", frame: CGRect(x: 80, y: 300, width: 600, height: 100),
            text: "Hello API🙂", selection: NSRange(location: 11, length: 0))
        check(original.matchesEditor(original), "Replacement AX identity with the same editor evidence should survive")
        var changed = original; changed.document = "https://example.test/conversation/two"
        check(!original.matchesEditor(changed), "A different page reused the editor identity")
        changed = original; changed.frame?.origin.x += 30
        check(!original.matchesEditor(changed), "Another field at a different position was adopted")
        changed = original; changed.frame?.origin.x += 1
        check(original.matchesEditor(changed), "Subpixel geometry changes should not break continuity")
        changed = original; changed.text = "Different text"
        check(!original.matchesEditor(changed), "Different text was adopted as a redraw")
        changed = original; changed.selection = NSRange(location: 0, length: 0)
        check(!original.matchesEditor(changed), "A moved caret was adopted as a redraw")
        changed = original; changed.identifier = "other-composer"
        check(!original.matchesEditor(changed), "Conflicting editor identifiers were ignored")
        changed = original; changed.label = "Search"
        check(!original.matchesEditor(changed), "Conflicting labels were ignored")
        changed = original; changed.role = "AXSecureTextField"
        check(!original.matchesEditor(changed), "A password control was adopted")
        changed = original; changed.document = nil
        check(!original.matchesEditor(changed), "Missing page identity was treated as a match")
        changed = original; changed.selection = nil
        check(!original.matchesEditor(changed), "An opaque caret was treated as a match")
        changed = original; changed.text = nil
        check(!original.matchesEditor(changed), "Missing text was treated as a match")
        changed = original; changed.frame = .zero
        check(!original.matchesEditor(changed), "Missing editor geometry was treated as a match")
        let pasted = original.inserting(" works.")!
        check(pasted.text == "Hello API🙂 works." && pasted.selection?.location == 18,
              "Expected paste did not preserve UTF-16 caret accounting")
        check(pasted.matchesEditor(pasted) && !pasted.matchesEditor(original), "Pre-paste and post-paste snapshots were conflated")
        changed = original; changed.selection = NSRange(location: NSNotFound, length: 0)
        check(changed.inserting("x") == nil, "Invalid selection became a post-paste expectation")
        check(!changed.matchesEditor(changed), "Matching invalid caret sentinels were treated as evidence")
        changed = original; changed.selection = NSRange(location: 500, length: 0)
        check(!changed.matchesEditor(changed), "Out-of-bounds carets were treated as evidence")
        var retry = FocusRetryWindow()
        check(retry.shouldWait(at: 10), "First transient focus refresh did not get a grace interval")
        check(retry.shouldWait(at: 10.9), "Transient focus refresh failed too early")
        check(!retry.shouldWait(at: 11.01), "Unverified focus could defer indefinitely")
        retry.reset()
        check(retry.shouldWait(at: 12), "Verified recovery did not reset the grace interval")
        print("PASS: \(checks) focus discovery, continuity, timeout and target-isolation checks")
    }
}
