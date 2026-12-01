import AppKit
import ApplicationServices

final class TextWriter {
    private var target: AXUIElement?
    private var targetPID: pid_t = 0
    private var owned: OwnedText?
    private weak var localView: NSTextView?
    private var localWindow: NSWindow?
    private var targetWindow: AXUIElement?
    private var appendOnly = AppendOnlyText()
    private let pasteOwner = UUID()
    private var inputMonitor: Any?
    private var activationObserver: NSObjectProtocol?
    private var interrupted: String?
    private var safariContinuity = false
    private var focusSnapshot: EditableFocusSnapshot?
    private var expectedPasteSnapshot: EditableFocusSnapshot?
    private var expectedPasteExpires: TimeInterval = 0
    private var focusRetry = FocusRetryWindow()
    private var pendingPasteText: String?
    private var pasteBefore: (element: AXUIElement, text: String, selection: NSRange)?
    private var pasteUnchangedSince: TimeInterval?
    private var pasteRetried = false
    private var lastConfirmedText: String?
    private var readbackRetry = FocusRetryWindow()
    private var pasteStartedAt: TimeInterval?
    private enum DirectMethod: Equatable { case selection, value }
    private var directMethod: DirectMethod?
    private var directOriginal: (text: String, selection: NSRange)?
    private var directTranscript = ""
    private var pendingDirect: ReliableInsertion?
    private var directAttempts = 0
    private var nextDirectAttempt: TimeInterval = 0
    private var directConfirmedAt: TimeInterval?
    private var revisionOwned: OwnedText?
    private var revisionQueued = ""
    private var revisionNext: OwnedText?
    private var revisionPlan: InsertionPlan?
    private var revisionBefore: (text: String, selection: NSRange)?
    private var revisionSent = false
    private var revisionConfirmedAt: TimeInterval?
    private var revisionUnchangedSince: TimeInterval?
    private(set) var supportsRevision = false
    private(set) var hasUnverifiedDelivery = false
    var deliveryHint: String? {
        if supportsRevision { return "句尾可修订 · ⌃⌥空格确认并结束" }
        if pasteRetried { return "正在自动补发粘贴 · 继续说话即可" }
        if directAttempts > 1 { return "正在自动补写 · 继续说话即可" }
        if let pasteStartedAt, ProcessInfo.processInfo.systemUptime - pasteStartedAt >= 1.5 {
            return "正在等待输入框接收文字…"
        }
        if directOriginal != nil { return "直接写入 · ⌃⌥空格结束" }
        if hasUnverifiedDelivery { return "兼容粘贴 · 此输入框无法回读" }
        return isCompatibility && pastedCharacters > 0 ? "兼容粘贴 · ⌃⌥空格结束" : nil
    }
    private(set) var isCompatibility = false
    private(set) var pastedCharacters = 0
    var onInterruption: ((String) -> Void)?
    private(set) var destination = ""

    // The development replay must never follow the user into a real editor.
    // Normal dictation still supports any application through begin().
    static func isReplayFixtureFocused() -> Bool {
        guard let app = NSWorkspace.shared.frontmostApplication,
              app.bundleIdentifier == "com.google.Chrome" else { return false }
        let application = AXUIElementCreateApplication(app.processIdentifier)
        guard let window = elementAttribute(application, kAXFocusedWindowAttribute),
              let title = attribute(window, kAXTitleAttribute) as? String,
              title.hasPrefix("声流 · 独立输入测试"),
              let element = focused(in: application, pid: app.processIdentifier),
              attribute(element, kAXRoleAttribute) as? String == "AXTextArea" else { return false }
        let labels = [kAXTitleAttribute, kAXDescriptionAttribute].compactMap { attribute(element, $0) as? String }
        return labels.contains { ["普通测试输入框", "富文本测试输入框"].contains($0) }
    }

    func begin(local: NSTextView? = nil, expectedPID: pid_t? = nil,
               preferCompatibility: Bool = true, allowFallback: Bool = true) throws {
        if let view = local {
            localView = view; localWindow = view.window
            owned = try OwnedText(original: view.string, selection: view.selectedRange())
            destination = "练习本"; return
        }
        guard AXIsProcessTrusted() else { throw VoiceError.message("请先在系统设置中允许声流使用辅助功能，才能写入其他应用。") }
        guard let app = NSWorkspace.shared.frontmostApplication,
              app.processIdentifier != ProcessInfo.processInfo.processIdentifier,
              expectedPID == nil || app.processIdentifier == expectedPID else {
            throw VoiceError.message("先点击要输入的文本框，再按 ⌃⌥空格。也可以打开练习本测试。")
        }
        targetPID = app.processIdentifier
        safariContinuity = app.bundleIdentifier == "com.apple.Safari"
        let application = AXUIElementCreateApplication(targetPID)
        let element = Self.focused(in: application, pid: targetPID)
        try Self.rejectKnownNonTextFocus(element)
        destination = app.localizedName ?? "当前应用"
        if preferCompatibility {
            try beginCompatibility(application: application, element: element); return
        }
        var rangeSettable = DarwinBoolean(false)
        guard let element,
              ["AXTextField", "AXTextArea", "AXComboBox"].contains(Self.attribute(element, kAXRoleAttribute) as? String ?? ""),
              AXUIElementIsAttributeSettable(element, kAXSelectedTextRangeAttribute as CFString, &rangeSettable) == .success,
              rangeSettable.boolValue, let text = Self.attribute(element, kAXValueAttribute) as? String,
              let range = Self.selectedRange(element) else {
            if allowFallback { try beginCompatibility(application: application, element: element); return }
            throw VoiceError.message("正在等待输入光标…")
        }
        target = element; owned = try OwnedText(original: text, selection: range)
    }
    private static func rejectKnownNonTextFocus(_ element: AXUIElement?) throws {
        guard let element else { return }
        let role = attribute(element, kAXRoleAttribute) as? String ?? ""
        let subrole = attribute(element, kAXSubroleAttribute) as? String ?? ""
        if subrole == "AXSecureTextField" || role == "AXSecureTextField" ||
            ["AXButton", "AXCheckBox", "AXRadioButton", "AXMenuItem", "AXPopUpButton", "AXSlider", "AXLink"].contains(role) ||
            (attribute(element, "AXEditable") as? Bool) == false {
            throw VoiceError.message("请点击普通文本输入框后再开始；密码框或按钮不接受语音输入。")
        }
    }
    private func beginCompatibility(application: AXUIElement, element: AXUIElement?) throws {
        isCompatibility = true; target = element
        if safariContinuity, let element { focusSnapshot = Self.snapshot(element) }
        targetWindow = Self.elementAttribute(application, kAXFocusedWindowAttribute)
        // Scrolling lets the user read while dictating; validateCompatibility()
        // still checks the input target before each paste.
        inputMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.keyDown, .leftMouseDown, .rightMouseDown, .otherMouseDown]) { [weak self] event in
            guard CompatibilityInputPolicy.shouldStop(event) else { return }
            let action = event.type == .keyDown ? "键盘操作" : "鼠标点击"
            self?.interrupt("检测到\(action)，已停止写入。可从菜单复制完整结果。")
        }
        guard inputMonitor != nil else { throw VoiceError.message("无法检测焦点操作，请重新开启声流的辅助功能权限。") }
        activationObserver = NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main) { [weak self] _ in
            guard let self, NSWorkspace.shared.frontmostApplication?.processIdentifier != self.targetPID else { return }
            self.interrupt("已切换应用，已停止写入。可从菜单复制完整结果。")
        }
    }
    private func interrupt(_ message: String) {
        guard interrupted == nil else { return }
        interrupted = message
        stopWriting()
        onInterruption?(message)
    }
    // Called before the first transcript. Opaque editors receive only completed
    // passages, while readable editors can replace this recording's owned tail.
    func enableRevisions() {
        if !isCompatibility { supportsRevision = true; return }
        guard let target, Self.settable(target, kAXSelectedTextRangeAttribute),
              let text = Self.attribute(target, kAXValueAttribute) as? String,
              let range = Self.selectedRange(target),
              let owned = try? OwnedText(original: text, selection: range) else { return }
        revisionOwned = owned; supportsRevision = true
    }

    private func updateRevision(_ text: String) throws {
        guard text != revisionQueued else { return }
        if let interrupted { throw VoiceError.message(interrupted) }
        revisionQueued = text
        ClipboardPasteQueue.shared.enqueue(owner: pasteOwner, text: text, validate: { [weak self] in
            guard let self else { throw VoiceError.message("输入已取消。") }
            try self.validateCompatibility()
        }, replacesPending: true, clipboardText: { [weak self] in
            self?.revisionPlan?.replacement ?? ""
        }, prepare: { [weak self] desired in
            guard let self, var owned = self.revisionOwned, let target = self.target,
                  let actual = Self.attribute(target, kAXValueAttribute) as? String,
                  let caret = Self.selectedRange(target) else {
                throw VoiceError.message("暂时无法回读输入框，已停止修订。")
            }
            self.revisionPlan = try owned.plan(text: desired, actual: actual, caret: caret)
            self.revisionBefore = (actual, caret)
            owned.commit(desired); self.revisionNext = owned
            self.revisionSent = false; self.revisionConfirmedAt = nil
            self.revisionUnchangedSince = nil
            return self.revisionPlan != nil
        }, post: { [weak self] _ in
            guard let self else { throw VoiceError.message("输入已取消。") }
            try self.postRevision()
        }, receipt: { [weak self] in
            guard let self else { throw VoiceError.message("输入已取消。") }
            return try self.revisionReceived()
        }, canRetry: { [weak self] in
            guard let self, let target = self.target,
                  let before = self.revisionBefore, let plan = self.revisionPlan,
                  Self.attribute(target, kAXValueAttribute) as? String == before.text,
                  Self.selectedRange(target) == plan.range else { return false }
            let now = ProcessInfo.processInfo.systemUptime
            guard let since = self.revisionUnchangedSince else {
                self.revisionUnchangedSince = now; return false
            }
            return now - since >= 0.3
        }, result: { [weak self] result in
            guard let self else { return }
            if case .success = result { self.revisionOwned = self.revisionNext }
            self.revisionNext = nil; self.revisionPlan = nil; self.revisionBefore = nil
            if case .failure(let error) = result { self.interrupt(error.localizedDescription) }
        })
    }

    private func setRevisionRange(_ range: NSRange, on target: AXUIElement) throws {
        var selected = CFRange(location: range.location, length: range.length)
        guard let value = AXValueCreate(.cfRange, &selected),
              AXUIElementSetAttributeValue(target, kAXSelectedTextRangeAttribute as CFString, value) == .success,
              Self.selectedRange(target) == range else {
            throw VoiceError.message("输入框未接受句尾选区，已停止修订。")
        }
    }

    private func postRevision() throws {
        guard let plan = revisionPlan else { return }
        guard let target, let before = revisionBefore,
              Self.attribute(target, kAXValueAttribute) as? String == before.text,
              Self.selectedRange(target) == (revisionSent ? plan.range : before.selection) else {
            throw VoiceError.message("输入内容或光标已改变，已停止修订。")
        }
        try setRevisionRange(plan.range, on: target)
        guard Self.attribute(target, kAXValueAttribute) as? String == before.text else {
            throw VoiceError.message("输入内容已改变，已停止修订。")
        }
        if safariContinuity { focusSnapshot = Self.snapshot(target) }
        expectedPasteSnapshot = focusSnapshot
        expectedPasteSnapshot?.text = revisionNext?.expected
        expectedPasteSnapshot?.selection = revisionNext?.expectedSelection
        expectedPasteExpires = ProcessInfo.processInfo.systemUptime + 8
        try ClipboardPasteQueue.postPaste(to: targetPID, deleting: plan.replacement.isEmpty)
        revisionSent = true
    }

    private func revisionReceived() throws -> Bool? {
        guard let next = revisionNext else { return false }
        try validateCompatibility()
        guard let target, let actual = Self.attribute(target, kAXValueAttribute) as? String else { return false }
        if actual != next.expected {
            revisionConfirmedAt = nil
            return false
        }
        let now = ProcessInfo.processInfo.systemUptime
        if revisionConfirmedAt == nil {
            try setRevisionRange(next.expectedSelection, on: target)
            revisionConfirmedAt = now
            return false
        }
        guard Self.selectedRange(target) == next.expectedSelection else {
            throw VoiceError.message("光标已改变，已停止修订。")
        }
        return now - revisionConfirmedAt! >= 0.35
    }
    private func removeGuards() {
        if let inputMonitor { NSEvent.removeMonitor(inputMonitor); self.inputMonitor = nil }
        if let activationObserver { NSWorkspace.shared.notificationCenter.removeObserver(activationObserver); self.activationObserver = nil }
    }
    func stopWriting() {
        ClipboardPasteQueue.shared.cancel(owner: pasteOwner)
        removeGuards()
    }
    func drain(_ completion: @escaping () -> Void) {
        if !isCompatibility { completion(); return }
        ClipboardPasteQueue.shared.whenDrained(owner: pasteOwner) { [weak self] in
            self?.removeGuards(); completion()
        }
    }
    deinit { removeGuards() }
    private func validateCompatibility() throws {
        if let interrupted { throw VoiceError.message(interrupted) }
        guard NSWorkspace.shared.frontmostApplication?.processIdentifier == targetPID else {
            throw VoiceError.message("焦点已切换，已停止写入。可从菜单复制完整结果。")
        }
        let app = AXUIElementCreateApplication(targetPID)
        AXUIElementSetMessagingTimeout(app, 0.2)
        if let targetWindow, let window = Self.elementAttribute(app, kAXFocusedWindowAttribute), !CFEqual(window, targetWindow) {
            throw VoiceError.message("目标窗口已切换，已停止写入。")
        }
        let focused = Self.focused(in: app, pid: targetPID)
        try Self.rejectKnownNonTextFocus(focused)
        let now = ProcessInfo.processInfo.systemUptime
        if now > expectedPasteExpires { expectedPasteSnapshot = nil }
        if let previous = target {
            if let focused, CFEqual(previous, focused) {
                focusRetry.reset()
                if safariContinuity { focusSnapshot = Self.snapshot(focused) }
                return
            }
            if safariContinuity, let focused {
                let fresh = Self.snapshot(focused)
                if focusSnapshot.map({ fresh.matchesEditor($0) }) == true ||
                    expectedPasteSnapshot.map({ fresh.matchesEditor($0) }) == true {
                    target = focused; focusSnapshot = fresh; focusRetry.reset()
                    return
                }
            }
            // A brief WebKit AX refresh must not discard the queued sentence.
            // Hold every paste until the original editor can be verified again.
            if focusRetry.shouldWait(at: now) { throw FocusValidationPending() }
            throw VoiceError.message("暂时无法确认原输入框，已停止写入。请重新点击输入框后开始。")
        }
        // Opaque editors still use the original app/window and input monitors.
        if let focused { target = focused; if safariContinuity { focusSnapshot = Self.snapshot(focused) } }
        focusRetry.reset()
    }
    static func prepareAccessibility(for pid: pid_t) {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.2)
        // Electron builds its AX tree asynchronously after this request.
        AXUIElementSetAttributeValue(app, "AXManualAccessibility" as CFString, kCFBooleanTrue)
    }
    func matchesExpectedTextForTesting() -> Bool {
        guard let owned, let (text, caret) = try? current() else { return false }
        return text == owned.expected && caret == owned.expectedSelection
    }
    func validate() throws {
        if isCompatibility {
            do { try validateCompatibility() }
            catch is FocusValidationPending { return } // The paste queue waits; the microphone may continue.
            return
        }
        guard let owned = owned else { throw VoiceError.message("没有输入目标。") }
        let (text, caret) = try current()
        _ = try owned.plan(text: owned.inserted, actual: text, caret: caret)
    }
    func update(_ text: String) throws {
        if supportsRevision && isCompatibility { try updateRevision(text); return }
        if isCompatibility {
            if text == appendOnly.queued { return }
            if let interrupted { throw VoiceError.message(interrupted) }
            let suffix = try appendOnly.append(text)
            let pid = targetPID
            ClipboardPasteQueue.shared.enqueue(owner: pasteOwner, text: suffix, validate: { [weak self] in
                guard let self else { throw VoiceError.message("输入已取消。") }
                try self.validateCompatibility()
            }, prepare: { [weak self] payload in
                guard let self else { throw VoiceError.message("输入已取消。") }
                return try self.prepareDelivery(payload)
            }, post: { [weak self] payload in
                guard let self else { throw VoiceError.message("输入已取消。") }
                if let plan = self.pendingDirect {
                    self.expectedPasteSnapshot = self.focusSnapshot
                    self.expectedPasteSnapshot?.text = plan.expected
                    self.expectedPasteSnapshot?.selection = plan.caret
                    try self.writeDirect()
                } else {
                    self.expectedPasteSnapshot = self.focusSnapshot?.inserting(payload)
                    if self.pasteStartedAt != nil { self.pasteRetried = true }
                    try ClipboardPasteQueue.postPaste(to: pid)
                }
                self.expectedPasteExpires = ProcessInfo.processInfo.systemUptime + 8
                if self.pasteStartedAt == nil { self.pastedCharacters += payload.count }
                self.pasteStartedAt = ProcessInfo.processInfo.systemUptime
            }, receipt: { [weak self] in
                guard let self else { throw VoiceError.message("输入已取消。") }
                return try self.pasteWasReceived()
            }, canRetry: { [weak self] in
                guard let self else { return false }
                return self.pasteStillUnchanged()
            }, result: { [weak self] result in
                self?.pendingPasteText = nil; self?.pasteStartedAt = nil
                self?.pasteBefore = nil; self?.pasteUnchangedSince = nil; self?.pasteRetried = false
                self?.pendingDirect = nil; self?.directAttempts = 0; self?.directConfirmedAt = nil
                switch result {
                case .success: break
                case .failure(let error): self?.interrupt(error.localizedDescription)
                }
            })
            return
        }
        guard var owned = owned else { throw VoiceError.message("没有输入目标。") }
        let (actual, caret) = try current()
        guard let plan = try owned.plan(text: text, actual: actual, caret: caret) else { return }
        if let view = localView {
            guard view.shouldChangeText(in: plan.range, replacementString: plan.replacement) else { throw VoiceError.message("练习本拒绝了输入。") }
            view.textStorage?.replaceCharacters(in: plan.range, with: plan.replacement)
            view.didChangeText(); view.setSelectedRange(NSRange(location: plan.nextCaret, length: 0))
            view.scrollRangeToVisible(view.selectedRange())
        } else if let target = target {
            var range = CFRange(location: plan.range.location, length: plan.range.length)
            guard let value = AXValueCreate(.cfRange, &range),
                  AXUIElementSetAttributeValue(target, kAXSelectedTextRangeAttribute as CFString, value) == .success else {
                throw VoiceError.message("无法更新光标位置，已停止写入。")
            }
            let result = AXUIElementSetAttributeValue(target, kAXSelectedTextAttribute as CFString, plan.replacement as CFString)
            if result != .success {
                // Send directly to the original process. No clipboard overwrite or Return key.
                if plan.replacement.isEmpty { postKey(51) }
                else { postUnicode(plan.replacement) }
            } else {
                var end = CFRange(location: plan.nextCaret, length: 0)
                if let endValue = AXValueCreate(.cfRange, &end) {
                    AXUIElementSetAttributeValue(target, kAXSelectedTextRangeAttribute as CFString, endValue)
                }
            }
        }
        owned.commit(text); self.owned = owned
    }
    private static func comparableText(_ text: String) -> String {
        text.replacingOccurrences(of: "\r\n", with: "\n").precomposedStringWithCanonicalMapping
    }
    private static func settable(_ element: AXUIElement, _ attribute: String) -> Bool {
        var value = DarwinBoolean(false)
        return AXUIElementIsAttributeSettable(element, attribute as CFString, &value) == .success && value.boolValue
    }
    private func prepareDelivery(_ payload: String) throws -> Bool {
        pendingDirect = nil; directAttempts = 0; directConfirmedAt = nil
        pasteBefore = nil; pasteUnchangedSince = nil; pasteRetried = false
        if let target, ["AXTextField", "AXTextArea"].contains(Self.attribute(target, kAXRoleAttribute) as? String ?? ""),
           let actual = Self.attribute(target, kAXValueAttribute) as? String,
           let selection = Self.selectedRange(target) {
            let method: DirectMethod? = Self.settable(target, kAXSelectedTextRangeAttribute) && Self.settable(target, kAXSelectedTextAttribute)
                ? .selection : (Self.settable(target, kAXValueAttribute) ? .value : nil)
            // Choose direct delivery before sending any paste events. Once chosen,
            // never mix uncertain clipboard events with an automatic repair.
            if let method, directOriginal != nil || appendOnly.queued == payload {
                let base: (text: String, selection: NSRange) = directOriginal ?? (text: actual, selection: selection)
                let plan = try ReliableInsertion(original: base.text, selection: base.selection, text: directTranscript + payload)
                _ = try plan.replacementRange(in: actual)
                directOriginal = base; directMethod = method; pendingDirect = plan
                readbackRetry.reset()
                pendingPasteText = Self.comparableText(plan.expected)
                return false
            }
        }
        if directOriginal != nil {
            if readbackRetry.shouldWait(at: ProcessInfo.processInfo.systemUptime) { throw FocusValidationPending() }
            throw VoiceError.message("输入框暂时无法直接写入，已保留完整识别结果。")
        }
        try preparePasteReceipt(payload)
        return true
    }
    private func writeDirect() throws {
        guard let target, let plan = pendingDirect, var method = directMethod,
              let actual = Self.attribute(target, kAXValueAttribute) as? String else { return }
        guard let range = try plan.replacementRange(in: actual) else { return }
        directAttempts += 1; directConfirmedAt = nil
        nextDirectAttempt = ProcessInfo.processInfo.systemUptime + 0.6 * Double(directAttempts)
        // Some browser controls advertise selected-text writes but reject them.
        // Try the other synchronous AX setter before giving up on this batch.
        if directAttempts >= 2, method == .selection, Self.settable(target, kAXValueAttribute) {
            method = .value; directMethod = .value
        }
        if method == .selection {
            var selected = CFRange(location: range.location, length: range.length)
            guard let value = AXValueCreate(.cfRange, &selected),
                  AXUIElementSetAttributeValue(target, kAXSelectedTextRangeAttribute as CFString, value) == .success else { return }
            // The range request may have yielded to the browser. Recheck before
            // editing; never replace a range computed for different contents.
            guard let fresh = Self.attribute(target, kAXValueAttribute) as? String,
                  Array(fresh.utf16) == Array(actual.utf16), Self.selectedRange(target) == range else { return }
            _ = AXUIElementSetAttributeValue(target, kAXSelectedTextAttribute as CFString, plan.text as CFString)
        } else {
            // Reapplying the same complete value is idempotent. Surrounding user
            // text was checked by replacementRange and is preserved verbatim.
            _ = AXUIElementSetAttributeValue(target, kAXValueAttribute as CFString, plan.expected as CFString)
        }
        placeDirectCaretIfReceived()
    }
    private func placeDirectCaretIfReceived() {
        guard let target, let plan = pendingDirect,
              let actual = Self.attribute(target, kAXValueAttribute) as? String,
              Array(actual.utf16) == Array(plan.expected.utf16),
              Self.settable(target, kAXSelectedTextRangeAttribute) else { return }
        var end = CFRange(location: plan.caret.location, length: 0)
        if let value = AXValueCreate(.cfRange, &end) {
            _ = AXUIElementSetAttributeValue(target, kAXSelectedTextRangeAttribute as CFString, value)
        }
    }
    private func preparePasteReceipt(_ payload: String) throws {
        pendingPasteText = nil
        guard let target, let text = Self.attribute(target, kAXValueAttribute) as? String,
              let selection = Self.selectedRange(target), selection.location != NSNotFound,
              selection.location >= 0, selection.length >= 0,
              selection.location <= (text as NSString).length,
              selection.length <= (text as NSString).length - selection.location else {
            // Once readback has worked, losing it must not silently disable it.
            if lastConfirmedText != nil {
                if readbackRetry.shouldWait(at: ProcessInfo.processInfo.systemUptime) { throw FocusValidationPending() }
                throw VoiceError.message("暂时无法回读输入框，已暂停写入。可从菜单复制完整结果。")
            }
            hasUnverifiedDelivery = true
            return
        }
        readbackRetry.reset()
        if let lastConfirmedText, Self.comparableText(text) != lastConfirmedText {
            throw VoiceError.message("输入框里的文字被改写或回退，已暂停后续写入。可从菜单复制完整结果。")
        }
        pendingPasteText = Self.comparableText((text as NSString).replacingCharacters(in: selection, with: payload))
        pasteBefore = (target, text, selection)
    }
    private func pasteStillUnchanged() -> Bool {
        guard pendingDirect == nil, !pasteRetried, let before = pasteBefore, let target,
              CFEqual(target, before.element),
              let text = Self.attribute(target, kAXValueAttribute) as? String,
              Array(text.utf16) == Array(before.text.utf16),
              Self.selectedRange(target) == before.selection else {
            pasteUnchangedSince = nil
            return false
        }
        let now = ProcessInfo.processInfo.systemUptime
        // Require unchanged readback over multiple polls, in addition to the
        // initial 1.5-second grace period. This is still not a browser ACK:
        // an arbitrarily delayed paste cannot be ruled out by AX snapshots.
        guard let since = pasteUnchangedSince else { pasteUnchangedSince = now; return false }
        return now - since >= 0.3
    }
    private func pasteWasReceived() throws -> Bool? {
        guard let expected = pendingPasteText else { return nil }
        try validateCompatibility()
        guard let target, let text = Self.attribute(target, kAXValueAttribute) as? String else { return false }
        if let plan = pendingDirect {
            let now = ProcessInfo.processInfo.systemUptime
            if Array(text.utf16) != Array(plan.expected.utf16) {
                directConfirmedAt = nil
                if directAttempts < 4, now >= nextDirectAttempt { try writeDirect() }
                return false
            }
            // Wait for the page's input handler/render cycle to settle before
            // advancing. If it rolls back to a known prefix, the next poll repairs it.
            if directConfirmedAt == nil { directConfirmedAt = now; placeDirectCaretIfReceived(); return false }
            guard now - directConfirmedAt! >= 0.35 else { return false }
            directTranscript = plan.text
        } else if Self.comparableText(text) != expected { return false }
        lastConfirmedText = expected
        return true
    }
    private func current() throws -> (String, NSRange) {
        if let view = localView {
            guard NSApp.isActive, localWindow?.isKeyWindow == true,
                  localWindow?.firstResponder === view else {
                throw VoiceError.message("焦点已离开练习本，已停止写入。")
            }
            return (view.string, view.selectedRange())
        }
        guard let target = target,
              NSWorkspace.shared.frontmostApplication?.processIdentifier == targetPID,
              let focused = Self.focused(in: AXUIElementCreateApplication(targetPID), pid: targetPID), CFEqual(focused, target),
              let text = Self.attribute(target, kAXValueAttribute) as? String,
              let range = Self.selectedRange(target) else {
            throw VoiceError.message("焦点已切换，已停止写入。可从菜单复制完整识别结果。")
        }
        return (text, range)
    }
    private func postUnicode(_ text: String) {
        // Chunk on Character boundaries so surrogate pairs are never split.
        var chunk = ""
        for char in text {
            if chunk.utf16.count + String(char).utf16.count > 20 { postChunk(chunk); chunk = "" }
            chunk.append(char)
        }
        if !chunk.isEmpty { postChunk(chunk) }
    }
    private func postChunk(_ string: String) {
        let units = Array(string.utf16)
        guard let down = CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: true),
              let up = CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: false) else { return }
        down.flags = []; up.flags = []
        down.keyboardSetUnicodeString(stringLength: units.count, unicodeString: units)
        up.keyboardSetUnicodeString(stringLength: units.count, unicodeString: units)
        down.postToPid(targetPID); up.postToPid(targetPID)
    }
    private func postKey(_ key: CGKeyCode) {
        for isDown in [true, false] {
            let event = CGEvent(keyboardEventSource: nil, virtualKey: key, keyDown: isDown)
            event?.flags = []; event?.postToPid(targetPID)
        }
    }
    static func attribute(_ element: AXUIElement, _ name: String) -> CFTypeRef? {
        var value: CFTypeRef?
        return AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success ? value : nil
    }
    static func elementAttribute(_ element: AXUIElement, _ name: String) -> AXUIElement? {
        guard let value = attribute(element, name), CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        return (value as! AXUIElement)
    }
    static func focused(in application: AXUIElement, pid: pid_t) -> AXUIElement? {
        AXUIElementSetMessagingTimeout(application, 0.2)
        let system = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(system, 0.2)
        let deadline = Date().addingTimeInterval(0.25)
        let search = FocusSearch<AXUIElement>(same: { CFEqual($0, $1) }, belongsToTarget: { node in
            var owner: pid_t = 0
            return AXUIElementGetPid(node, &owner) == .success && owner == pid
        }, role: { attribute($0, kAXRoleAttribute) as? String ?? "" },
        focusedChild: { elementAttribute($0, kAXFocusedUIElementAttribute) },
        isFocused: { (attribute($0, kAXFocusedAttribute) as? Bool) == true },
        children: { attribute($0, kAXChildrenAttribute) as? [AXUIElement] ?? [] },
        shouldContinue: { Date() < deadline })
        if let focused = elementAttribute(system, kAXFocusedUIElementAttribute) {
            var owner: pid_t = 0
            guard AXUIElementGetPid(focused, &owner) == .success, owner == pid else { return nil }
            if let found = search.resolve(candidates: [focused], window: nil) { return found }
        }
        if let focused = elementAttribute(application, kAXFocusedUIElementAttribute),
           let found = search.resolve(candidates: [focused], window: nil) { return found }
        let window = elementAttribute(application, kAXFocusedWindowAttribute)
        let candidate = window.flatMap { elementAttribute($0, kAXFocusedUIElementAttribute) }
        return search.resolve(candidates: candidate.map { [$0] } ?? [], window: window)
    }
    static func selectedRange(_ element: AXUIElement) -> NSRange? {
        guard let value = attribute(element, kAXSelectedTextRangeAttribute), CFGetTypeID(value) == AXValueGetTypeID() else { return nil }
        var range = CFRange()
        guard AXValueGetValue(value as! AXValue, .cfRange, &range) else { return nil }
        return NSRange(location: range.location, length: range.length)
    }

    private static func snapshot(_ element: AXUIElement) -> EditableFocusSnapshot {
        var frame: CGRect?
        if let position = attribute(element, kAXPositionAttribute), CFGetTypeID(position) == AXValueGetTypeID(),
           let size = attribute(element, kAXSizeAttribute), CFGetTypeID(size) == AXValueGetTypeID() {
            var point = CGPoint.zero; var dimensions = CGSize.zero
            if AXValueGetValue(position as! AXValue, .cgPoint, &point),
               AXValueGetValue(size as! AXValue, .cgSize, &dimensions) { frame = CGRect(origin: point, size: dimensions) }
        }
        var document: String?
        var node: AXUIElement? = element
        let deadline = Date().addingTimeInterval(0.2)
        for _ in 0..<12 {
            guard Date() < deadline, let current = node else { break }
            AXUIElementSetMessagingTimeout(current, 0.03)
            if attribute(current, kAXRoleAttribute) as? String == "AXWebArea" {
                let url = attribute(current, kAXURLAttribute)
                document = (url as? URL)?.absoluteString ?? (url as? String)
                break
            }
            node = elementAttribute(current, kAXParentAttribute)
        }
        return EditableFocusSnapshot(role: attribute(element, kAXRoleAttribute) as? String ?? "",
            identifier: attribute(element, kAXIdentifierAttribute) as? String,
            label: attribute(element, kAXDescriptionAttribute) as? String,
            document: document, frame: frame, text: attribute(element, kAXValueAttribute) as? String,
            selection: selectedRange(element))
    }
}
