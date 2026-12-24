// MenuRows.swift — the custom rows at the top of the menu: the on/off switch and the output device.

import AppKit

/// A title over a line of detail, laid out like the menu's own items.
class MenuRow: NSView {
    private let title = NSTextField(labelWithString: "")
    private let detail = NSTextField(labelWithString: "")

    init(titleWeight: NSFont.Weight, leading: NSView? = nil, trailing: NSView? = nil) {
        super.init(frame: NSRect(x: 0, y: 0, width: 280, height: 44))
        autoresizingMask = .width  // the menu can be wider than this
        title.font = .systemFont(ofSize: NSFont.systemFontSize, weight: titleWeight)
        detail.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        detail.textColor = .secondaryLabelColor
        for label in [title, detail] {
            label.lineBreakMode = .byTruncatingTail
            label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        }
        let text = NSStackView(views: [title, detail])
        text.orientation = .vertical
        text.alignment = .leading
        text.spacing = 1
        let row = NSStackView(views: [leading, text, trailing].compactMap { $0 })
        row.spacing = 10
        row.distribution = .fill
        text.setContentHuggingPriority(.init(1), for: .horizontal)
        [leading, trailing].forEach { $0?.setContentHuggingPriority(.required, for: .horizontal) }
        row.translatesAutoresizingMaskIntoConstraints = false
        addSubview(row)
        NSLayoutConstraint.activate([
            row.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 16),
            row.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -16),
            row.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
    }

    required init?(coder: NSCoder) { fatalError("not used from a nib") }

    func show(_ titleText: String, _ detailText: String) {
        title.stringValue = titleText
        detail.stringValue = detailText
        detail.toolTip = detailText
        detail.isHidden = detailText.isEmpty
    }
}

final class SwitchRow: MenuRow {
    private final class MenuSwitch: NSSwitch {
        // The menu's window isn't key, so the first click would only focus it.
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    }

    private let toggle = MenuSwitch()
    private let onToggle: () -> Void

    init(onToggle: @escaping () -> Void) {
        self.onToggle = onToggle
        super.init(titleWeight: .semibold, trailing: toggle)
        toggle.target = self
        toggle.action = #selector(toggled)
        toggle.setAccessibilityLabel("Spatialize")
    }

    required init?(coder: NSCoder) { fatalError("not used from a nib") }

    var isOn: Bool {
        get { toggle.state == .on }
        set { if isOn != newValue { toggle.state = newValue ? .on : .off } }
    }

    // A switch in a window that isn't key draws gray even when it's on.
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        window?.becomeKey()
    }

    @objc private func toggled() { onToggle() }
}

final class DeviceRow: MenuRow {
    private final class Icon: NSView {
        let image = NSImageView()
        var active = false {
            didSet {
                image.contentTintColor = active ? .white : .labelColor
                needsDisplay = true
            }
        }

        init() {
            super.init(frame: .zero)
            image.symbolConfiguration = .init(pointSize: 14, weight: .medium)
            image.translatesAutoresizingMaskIntoConstraints = false
            addSubview(image)
            NSLayoutConstraint.activate([
                widthAnchor.constraint(equalToConstant: 30),
                heightAnchor.constraint(equalToConstant: 30),
                image.centerXAnchor.constraint(equalTo: centerXAnchor),
                image.centerYAnchor.constraint(equalTo: centerYAnchor),
            ])
        }

        required init?(coder: NSCoder) { fatalError("not used from a nib") }

        override func draw(_ dirtyRect: NSRect) {
            (active ? NSColor.controlAccentColor : .secondarySystemFill).setFill()
            NSBezierPath(ovalIn: bounds).fill()
        }
    }

    private let icon = Icon()

    init() { super.init(titleWeight: .medium, leading: icon) }

    required init?(coder: NSCoder) { fatalError("not used from a nib") }

    func show(_ name: String, _ detail: String, symbol: String, active: Bool) {
        show(name, detail)
        icon.image.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
            ?? NSImage(systemSymbolName: "headphones", accessibilityDescription: nil)
        icon.active = active
    }
}
