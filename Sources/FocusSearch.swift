import Foundation

// A focused container is not an editable field. Descend only through explicit
// focus evidence; never pick the first text box in a window.
struct FocusSearch<Node> {
    var same: (Node, Node) -> Bool
    var belongsToTarget: (Node) -> Bool
    var role: (Node) -> String
    var focusedChild: (Node) -> Node?
    var isFocused: (Node) -> Bool
    var children: (Node) -> [Node]
    var shouldContinue: () -> Bool = { true }
    var nodeLimit = 160

    func resolve(candidates: [Node], window: Node?) -> Node? {
        let containers = ["AXApplication", "AXWindow", "AXGroup", "AXWebArea", "AXScrollArea", "AXSplitGroup"]
        var visited: [Node] = []
        var remaining = nodeLimit
        func inspect(_ node: Node, authoritative: Bool, depth: Int) -> Node? {
            guard remaining > 0, depth <= 18, shouldContinue(), belongsToTarget(node),
                  !visited.contains(where: { same($0, node) }) else { return nil }
            visited.append(node); remaining -= 1
            if authoritative || isFocused(node) {
                // A focused button or password field must be returned too, so
                // the caller rejects it instead of finding an unrelated editor.
                if !containers.contains(role(node)) { return node }
                if let child = focusedChild(node), let found = inspect(child, authoritative: true, depth: depth + 1) { return found }
            }
            for child in children(node) {
                if let found = inspect(child, authoritative: false, depth: depth + 1) { return found }
            }
            return nil
        }
        for candidate in candidates {
            visited.removeAll()
            if let found = inspect(candidate, authoritative: true, depth: 0) { return found }
        }
        if let window { visited.removeAll(); return inspect(window, authoritative: false, depth: 0) }
        return nil
    }
}
