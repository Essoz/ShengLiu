import AppKit

final class HUDLevelView: NSView {
    var doubleValue: Double = 0 { didSet { needsDisplay = true } }
    override var isOpaque: Bool { false }
    override func draw(_ dirtyRect: NSRect) {
        NSColor.labelColor.withAlphaComponent(0.08).setFill()
        NSBezierPath(roundedRect: bounds, xRadius: 2, yRadius: 2).fill()
        guard doubleValue > 0 else { return }
        NSColor.systemTeal.withAlphaComponent(0.85).setFill()
        let fill = NSRect(x: 0, y: 0, width: max(4, bounds.width * min(1, doubleValue)), height: bounds.height)
        NSBezierPath(roundedRect: fill, xRadius: 2, yRadius: 2).fill()
    }
}

private final class HUDDragView: NSView {
    override var isOpaque: Bool { false }
    override var mouseDownCanMoveWindow: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? {
        guard let hit = super.hitTest(point) else { return nil }
        var candidate: NSView? = hit
        while let view = candidate, view !== self {
            if view is NSButton { return hit }
            candidate = view.superview
        }
        return self
    }
    override func mouseDown(with event: NSEvent) { window?.performDrag(with: event) }
}

private final class HUDRootView: NSView {
    override var isOpaque: Bool { false }
}

final class DictationHUD: NSPanel {
    let titleField = NSTextField(labelWithString: "正在聆听")
    let textField = NSTextField(wrappingLabelWithString: "")
    let hintField = NSTextField(labelWithString: "⌃⌥空格结束 · 拖动可移动")
    let meter = HUDLevelView()
    private let defaults: UserDefaults
    private var placed = false
    private var movingObserver: NSObjectProtocol?
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    init(defaults: UserDefaults, target: AnyObject, closeAction: Selector, finishAction: Selector) {
        self.defaults = defaults
        super.init(contentRect: NSRect(x: 0, y: 0, width: 452, height: 166),
                   styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        title = "声流 · 语音输入"
        self.level = .floating
        isFloatingPanel = true; becomesKeyOnlyIfNeeded = true
        setAccessibilitySubrole(.floatingWindow)
        hidesOnDeactivate = false; isOpaque = false; backgroundColor = .clear
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        isReleasedWhenClosed = false; isMovableByWindowBackground = true
        // A rectangular window shadow defeats the rounded transparent surface.
        // Render a rounded shadow inside a clear margin instead.
        hasShadow = false
        let root = HUDRootView(frame: NSRect(origin: .zero, size: frame.size))
        root.wantsLayer = true; root.layer?.backgroundColor = NSColor.clear.cgColor
        contentView = root
        let surfaceFrame = root.bounds.insetBy(dx: 16, dy: 16)
        let shadow = NSView(frame: surfaceFrame); shadow.wantsLayer = true
        shadow.layer?.backgroundColor = NSColor.clear.cgColor
        shadow.layer?.shadowColor = NSColor.black.cgColor
        shadow.layer?.shadowOpacity = 0.16; shadow.layer?.shadowRadius = 10
        shadow.layer?.shadowOffset = CGSize(width: 0, height: -3)
        shadow.layer?.shadowPath = CGPath(roundedRect: shadow.bounds, cornerWidth: 23, cornerHeight: 23, transform: nil)
        root.addSubview(shadow)

        let content = HUDDragView(frame: NSRect(origin: .zero, size: surfaceFrame.size))
        if #available(macOS 26.0, *) {
            // This panel never becomes key. A behind-window backdrop keeps the
            // desktop blur active even while the editor retains keyboard focus.
            let backdrop = NSVisualEffectView(frame: surfaceFrame)
            backdrop.material = .underWindowBackground
            backdrop.blendingMode = .behindWindow; backdrop.state = .active
            backdrop.wantsLayer = true; backdrop.layer?.cornerRadius = 23
            backdrop.layer?.masksToBounds = true; backdrop.alphaValue = 0.7
            root.addSubview(backdrop)
            let glass = NSGlassEffectView(frame: surfaceFrame)
            glass.cornerRadius = 23
            // The installed 26.0 SDK predates this public property. Clear = 1
            // in NSGlassEffectViewStyle; keep regular on runtimes without it.
            if glass.responds(to: NSSelectorFromString("setStyle:")) { glass.setValue(1, forKey: "style") }
            glass.contentView = content
            root.addSubview(glass)
        } else {
            let blur = NSVisualEffectView(frame: surfaceFrame)
            blur.material = .hudWindow; blur.blendingMode = .behindWindow; blur.state = .active
            blur.wantsLayer = true; blur.layer?.cornerRadius = 23; blur.layer?.masksToBounds = true
            blur.addSubview(content); root.addSubview(blur)
        }
        let symbol = NSImageView(image: NSImage(systemSymbolName: "waveform", accessibilityDescription: nil)!)
        symbol.contentTintColor = .systemTeal
        titleField.font = .systemFont(ofSize: 12, weight: .semibold)
        titleField.lineBreakMode = .byTruncatingTail
        textField.font = .systemFont(ofSize: 15, weight: .medium)
        textField.maximumNumberOfLines = 2; textField.lineBreakMode = .byWordWrapping
        textField.preferredMaxLayoutWidth = surfaceFrame.width - 36
        hintField.font = .systemFont(ofSize: 11); hintField.textColor = .secondaryLabelColor
        hintField.lineBreakMode = .byTruncatingTail
        for field in [titleField, textField, hintField] { field.isSelectable = false }
        let close = button("xmark", description: "结束输入并关闭浮窗", target: target, action: closeAction)
        let finish = button("stop.fill", description: "完成输入，补全句尾", target: target, action: finishAction)
        for view in [symbol, titleField, textField, hintField, meter, finish, close] {
            content.addSubview(view); view.translatesAutoresizingMaskIntoConstraints = false
        }
        NSLayoutConstraint.activate([
            symbol.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 18),
            symbol.topAnchor.constraint(equalTo: content.topAnchor, constant: 17),
            symbol.widthAnchor.constraint(equalToConstant: 16), symbol.heightAnchor.constraint(equalToConstant: 16),
            titleField.leadingAnchor.constraint(equalTo: symbol.trailingAnchor, constant: 8),
            titleField.centerYAnchor.constraint(equalTo: symbol.centerYAnchor),
            titleField.trailingAnchor.constraint(lessThanOrEqualTo: finish.leadingAnchor, constant: -8),
            close.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -10),
            close.centerYAnchor.constraint(equalTo: symbol.centerYAnchor),
            close.widthAnchor.constraint(equalToConstant: 28), close.heightAnchor.constraint(equalToConstant: 28),
            finish.trailingAnchor.constraint(equalTo: close.leadingAnchor, constant: -2),
            finish.centerYAnchor.constraint(equalTo: close.centerYAnchor),
            finish.widthAnchor.constraint(equalToConstant: 28), finish.heightAnchor.constraint(equalToConstant: 28),
            textField.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 18),
            textField.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -18),
            textField.topAnchor.constraint(equalTo: symbol.bottomAnchor, constant: 12),
            textField.heightAnchor.constraint(equalToConstant: 42),
            hintField.leadingAnchor.constraint(equalTo: textField.leadingAnchor),
            hintField.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -17),
            hintField.trailingAnchor.constraint(lessThanOrEqualTo: content.trailingAnchor, constant: -18),
            meter.leadingAnchor.constraint(equalTo: textField.leadingAnchor),
            meter.trailingAnchor.constraint(equalTo: textField.trailingAnchor),
            meter.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -8),
            meter.heightAnchor.constraint(equalToConstant: 3)
        ])
        movingObserver = NotificationCenter.default.addObserver(forName: NSWindow.didMoveNotification,
            object: self, queue: .main) { [weak self] _ in
                guard let self, self.placed else { return }
                self.defaults.set(NSStringFromPoint(self.frame.origin), forKey: "hudPosition")
            }
    }
    func setPreview(_ text: String) {
        let characters = Array(text.suffix(170))
        let width = contentView!.bounds.width - 68
        let attributes: [NSAttributedString.Key: Any] = [.font: textField.font!]
        var low = 0, high = characters.count
        while low < high {
            let count = (low + high + 1) / 2
            let candidate = (count < text.count ? "…" : "") + String(characters.suffix(count))
            let size = (candidate as NSString).boundingRect(with: NSSize(width: width, height: .greatestFiniteMagnitude),
                options: [.usesLineFragmentOrigin, .usesFontLeading], attributes: attributes).size
            if size.height <= 40 { low = count } else { high = count - 1 }
        }
        textField.stringValue = (low < text.count ? "…" : "") + String(characters.suffix(low))
    }
    private func button(_ symbol: String, description: String, target: AnyObject, action: Selector) -> NSButton {
        let button = NSButton(image: NSImage(systemSymbolName: symbol, accessibilityDescription: description)!, target: target, action: action)
        button.isBordered = false; button.imageScaling = .scaleProportionallyDown
        button.contentTintColor = .secondaryLabelColor
        button.toolTip = description; button.setAccessibilityLabel(description)
        return button
    }
    func present() {
        if !placed {
            if let saved = defaults.string(forKey: "hudPosition") { setFrameOrigin(NSPointFromString(saved)) }
            else {
                let screen = NSScreen.screens.first { NSMouseInRect(NSEvent.mouseLocation, $0.frame, false) } ?? NSScreen.main
                if let area = screen?.visibleFrame { setFrameOrigin(NSPoint(x: area.midX - frame.width / 2, y: area.minY + 44)) }
            }
        }
        let screens = NSScreen.screens.map(\.visibleFrame)
        if !screens.contains(where: { $0.contains(frame.insetBy(dx: 16, dy: 16)) }),
           let area = screens.max(by: { $0.intersection(frame).area < $1.intersection(frame).area }) {
            setFrameOrigin(NSPoint(x: min(max(frame.minX, area.minX), area.maxX - frame.width),
                                   y: min(max(frame.minY, area.minY), area.maxY - frame.height)))
        }
        placed = true
        orderFrontRegardless()
    }
    deinit { if let movingObserver { NotificationCenter.default.removeObserver(movingObserver) } }
}

private extension NSRect {
    var area: CGFloat { isNull ? 0 : width * height }
}
