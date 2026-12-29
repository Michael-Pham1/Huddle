import AppKit

// MARK: - New Group / Edit Group window

final class GroupEditor: NSObject, NSWindowDelegate, NSTextFieldDelegate {
    private static var current: GroupEditor?

    private let window: NSWindow
    private weak var group: TabGroup?
    private let isNew: Bool
    private let previousApp: NSRunningApplication?
    private let preselect: CGWindowID?
    private let nameField = NSTextField()
    private let iconPopup = NSPopUpButton()
    private let list = NSStackView()
    private let saveButton: NSButton
    private var rows: [(window: WindowChoice, check: NSButton)] = []
    private var returnFocus = true

    static func show(editing g: TabGroup?, preselect: CGWindowID? = nil) {
        current?.window.close()
        let e = GroupEditor(group: g, preselect: preselect)
        current = e
        NSApp.activate()
        e.window.center()
        e.window.makeKeyAndOrderFront(nil)
        e.window.makeFirstResponder(e.nameField)
    }

    init(group: TabGroup?, preselect: CGWindowID?) {
        self.group = group
        self.preselect = preselect
        isNew = group == nil
        previousApp = NSWorkspace.shared.frontmostApplication
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 420, height: 500),
                          styleMask: [.titled, .closable], backing: .buffered, defer: false)
        saveButton = NSButton(title: group == nil ? "Create Group" : "Save", target: nil, action: nil)
        super.init()
        window.title = isNew ? "New Group" : "Edit Group"
        window.isReleasedWhenClosed = false
        window.delegate = self

        let nameLabel = NSTextField(labelWithString: "Name")
        nameLabel.font = .systemFont(ofSize: 13, weight: .semibold)
        nameField.placeholderString = "e.g. Messaging"
        nameField.stringValue = group?.title ?? ""
        nameField.delegate = self

        // The group's icon in the switcher: its name's first letter (default) or a symbol.
        iconPopup.toolTip = "The group's icon in the group switcher"
        iconPopup.addItem(withTitle: "Letter")
        iconPopup.menu?.addItem(.separator())
        for c in GroupIcon.choices {
            iconPopup.addItem(withTitle: c.label)
            iconPopup.lastItem?.image = GroupIcon.image(symbol: c.symbol, letter: "")
            iconPopup.lastItem?.representedObject = c.symbol
        }
        if let sym = group?.symbol, let i = iconPopup.itemArray.firstIndex(where: { $0.representedObject as? String == sym }) {
            iconPopup.selectItem(at: i)
        }
        let nameRow = NSStackView(views: [nameField, iconPopup])
        nameRow.orientation = .horizontal
        nameRow.spacing = 8

        let windowsLabel = NSTextField(labelWithString: "Windows")
        windowsLabel.font = .systemFont(ofSize: 13, weight: .semibold)

        list.orientation = .vertical
        list.alignment = .leading
        list.spacing = 6
        list.translatesAutoresizingMaskIntoConstraints = false
        let doc = FlippedView()
        doc.translatesAutoresizingMaskIntoConstraints = false
        doc.addSubview(list)
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.borderType = .bezelBorder
        scroll.documentView = doc
        scroll.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            list.leadingAnchor.constraint(equalTo: doc.leadingAnchor, constant: 10),
            list.trailingAnchor.constraint(equalTo: doc.trailingAnchor, constant: -10),
            list.topAnchor.constraint(equalTo: doc.topAnchor, constant: 8),
            list.bottomAnchor.constraint(equalTo: doc.bottomAnchor, constant: -8),
            doc.leadingAnchor.constraint(equalTo: scroll.contentView.leadingAnchor),
            doc.topAnchor.constraint(equalTo: scroll.contentView.topAnchor),
            doc.widthAnchor.constraint(equalTo: scroll.contentView.widthAnchor),
        ])

        let cancel = NSButton(title: "Cancel", target: self, action: #selector(cancel))
        cancel.keyEquivalent = "\u{1b}"
        saveButton.target = self
        saveButton.action = #selector(save)
        saveButton.keyEquivalent = "\r"
        let spacer = NSView()
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        let buttons = NSStackView(views: [spacer, cancel, saveButton])
        buttons.orientation = .horizontal

        let content = NSStackView(views: [nameLabel, nameRow, windowsLabel, scroll, buttons])
        content.orientation = .vertical
        content.alignment = .leading
        content.spacing = 8
        content.setCustomSpacing(16, after: nameRow)
        content.setCustomSpacing(12, after: scroll)
        content.edgeInsets = NSEdgeInsets(top: 20, left: 20, bottom: 20, right: 20)
        content.translatesAutoresizingMaskIntoConstraints = false
        let root = NSView()
        root.addSubview(content)
        window.contentView = root
        NSLayoutConstraint.activate([
            content.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            content.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            content.topAnchor.constraint(equalTo: root.topAnchor),
            content.bottomAnchor.constraint(equalTo: root.bottomAnchor),
            root.widthAnchor.constraint(equalToConstant: 420),
            nameRow.widthAnchor.constraint(equalTo: content.widthAnchor, constant: -40),
            scroll.widthAnchor.constraint(equalTo: content.widthAnchor, constant: -40),
            scroll.heightAnchor.constraint(equalToConstant: 260),
            buttons.widthAnchor.constraint(equalTo: content.widthAnchor, constant: -40),
        ])

        let scan = WindowChoice.scan()
        for section in scan.sections {
            addHeading(section.name, icon: section.icon)
            for choice in section.windows { addRow(choice, preselect: preselect) }
        }
        // Their tabs aren't listed, so saving leaves the ones in this group alone.
        for app in scan.unresponsive { addHeading("\(app.name) isn’t responding", icon: app.icon, color: .secondaryLabelColor) }
        updateLetterIcon()
        updateSave()
    }

    private func addHeading(_ text: String, icon: NSImage?, color: NSColor = .labelColor) {
        let header = NSTextField(labelWithString: text)
        header.font = .systemFont(ofSize: 13, weight: .semibold)
        header.textColor = color
        let image = NSImageView(image: icon ?? NSImage())
        image.widthAnchor.constraint(equalToConstant: 16).isActive = true
        image.heightAnchor.constraint(equalToConstant: 16).isActive = true
        list.addArrangedSubview(NSStackView(views: [image, header]))
    }

    private func addRow(_ choice: WindowChoice, preselect: CGWindowID?) {
        let owner = Huddle.shared.tab(for: choice.wid)?.group
        let check = NSButton(checkboxWithTitle: choice.title, target: self, action: #selector(toggled))
        check.lineBreakMode = .byTruncatingTail
        check.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        check.toolTip = choice.title
        check.state = (owner != nil && owner === group) || choice.wid == preselect ? .on : .off

        var columns: [NSView] = [check]
        if let owner, owner !== group {
            let note = NSTextField(labelWithString: "in \(owner.name)")
            note.font = .systemFont(ofSize: 11)
            note.textColor = .secondaryLabelColor
            columns.append(note)
        }
        let row = NSStackView(views: columns)
        row.spacing = 8
        list.addArrangedSubview(row)
        row.widthAnchor.constraint(lessThanOrEqualTo: list.widthAnchor).isActive = true
        rows.append((choice, check))
    }

    private var checked: [WindowChoice] { rows.filter { $0.check.state == .on }.map(\.window) }

    private func updateSave() {
        saveButton.isEnabled = !checked.isEmpty || !nameField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    @objc private func toggled() { updateLetterIcon(); updateSave() }

    /// The Letter choice shows the letter the name starts with (or the first app's, with no name).
    private func updateLetterIcon() {
        let t = nameField.stringValue.trimmingCharacters(in: .whitespaces)
        let source = t.isEmpty ? (checked.first.map { Apps.name($0.bid) } ?? "") : t
        let letter = source.first.map { String($0).uppercased() } ?? "?"
        iconPopup.item(at: 0)?.image = GroupIcon.image(symbol: nil, letter: letter)
    }
    func controlTextDidChange(_ obj: Notification) { updateLetterIcon(); updateSave() }

    @objc private func save() {
        let t = nameField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        let selected = checked
        guard !selected.isEmpty || !t.isEmpty else { return }
        if !isNew && group == nil { window.close(); return }   // group was removed meanwhile
        returnFocus = selected.isEmpty
        window.close()
        Huddle.shared.applyEditor(group: group, selected: selected, listed: Set(rows.map { $0.window.wid }),
                                  title: t.isEmpty ? nil : t, symbol: iconPopup.selectedItem?.representedObject as? String,
                                  anchor: preselect)
    }

    @objc private func cancel() { window.close() }

    func windowWillClose(_ notification: Notification) {
        if returnFocus, let app = previousApp, app.bundleIdentifier != Bundle.main.bundleIdentifier { app.activate() }
        DispatchQueue.main.async { if GroupEditor.current === self { GroupEditor.current = nil } }
    }
}
