import AppKit
import QuartzCore
import ApplicationServices
import Carbon.HIToolbox
import ServiceManagement
import UniformTypeIdentifiers

// MARK: - New Group / Edit Group window

final class GroupEditor: NSObject, NSWindowDelegate, NSTextFieldDelegate {
    private static var current: GroupEditor?

    private let window: NSWindow
    private weak var group: TabGroup?
    private let isNew: Bool
    private let previousApp: NSRunningApplication?
    private let nameField = NSTextField()
    private let iconPopup = NSPopUpButton()
    private let list = NSStackView()
    private let saveButton: NSButton
    private var rows: [(bid: String, check: NSButton)] = []
    private var returnFocus = true

    static func show(editing g: TabGroup?, preselect: String? = nil) {
        current?.window.close()
        let e = GroupEditor(group: g, preselect: preselect)
        current = e
        NSApp.activate()
        e.window.center()
        e.window.makeKeyAndOrderFront(nil)
        e.window.makeFirstResponder(e.nameField)
    }

    private init(group: TabGroup?, preselect: String?) {
        self.group = group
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
        updateLetterIcon()
        let nameRow = NSStackView(views: [nameField, iconPopup])
        nameRow.orientation = .horizontal
        nameRow.spacing = 8

        let appsLabel = NSTextField(labelWithString: "Apps")
        appsLabel.font = .systemFont(ofSize: 13, weight: .semibold)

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
            list.trailingAnchor.constraint(lessThanOrEqualTo: doc.trailingAnchor, constant: -10),
            list.topAnchor.constraint(equalTo: doc.topAnchor, constant: 8),
            list.bottomAnchor.constraint(equalTo: doc.bottomAnchor, constant: -8),
            doc.leadingAnchor.constraint(equalTo: scroll.contentView.leadingAnchor),
            doc.topAnchor.constraint(equalTo: scroll.contentView.topAnchor),
            doc.widthAnchor.constraint(equalTo: scroll.contentView.widthAnchor),
        ])

        let hint = NSTextField(wrappingLabelWithString:
            "Apps stay in their group after they quit. When one opens again, Huddle tucks it back into the group.")
        hint.font = .systemFont(ofSize: 11)
        hint.textColor = .secondaryLabelColor

        let addOther = NSButton(title: "Add Other App…", target: self, action: #selector(addOther))
        let cancel = NSButton(title: "Cancel", target: self, action: #selector(cancel))
        cancel.keyEquivalent = "\u{1b}"
        saveButton.target = self
        saveButton.action = #selector(save)
        saveButton.keyEquivalent = "\r"
        let spacer = NSView()
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        let buttons = NSStackView(views: [addOther, spacer, cancel, saveButton])
        buttons.orientation = .horizontal

        let content = NSStackView(views: [nameLabel, nameRow, appsLabel, scroll, hint, buttons])
        content.orientation = .vertical
        content.alignment = .leading
        content.spacing = 8
        content.setCustomSpacing(16, after: nameRow)
        content.setCustomSpacing(12, after: hint)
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
            hint.widthAnchor.constraint(equalTo: content.widthAnchor, constant: -40),
            buttons.widthAnchor.constraint(equalTo: content.widthAnchor, constant: -40),
        ])

        // Current members first (checked), then every other open app.
        for bid in group?.members ?? [] { addRow(bid, checked: true) }
        for app in Apps.candidates(excluding: Set(group?.members ?? [])) {
            if let bid = app.bundleIdentifier { addRow(bid, checked: bid == preselect) }
        }
        updateSave()
    }

    private func addRow(_ bid: String, checked: Bool) {
        if let r = rows.first(where: { $0.bid == bid }) { r.check.state = .on; return }
        let check = NSButton(checkboxWithTitle: "", target: self, action: #selector(toggled))
        let title = NSMutableAttributedString()
        if let icon = Apps.icon(bid) {
            let att = NSTextAttachment()
            att.image = icon
            att.bounds = NSRect(x: 0, y: -3, width: 16, height: 16)
            title.append(NSAttributedString(attachment: att))
            title.append(NSAttributedString(string: "  "))
        }
        title.append(NSAttributedString(string: Apps.name(bid), attributes: [.font: NSFont.systemFont(ofSize: 13)]))
        check.attributedTitle = title
        check.state = checked ? .on : .off

        var note = ""
        if let other = Huddle.shared.group(containing: bid), other !== group { note = "in \(other.name)" }
        else if Apps.running(bid) == nil { note = "not open" }
        let noteLabel = NSTextField(labelWithString: note)
        noteLabel.font = .systemFont(ofSize: 11)
        noteLabel.textColor = .secondaryLabelColor

        let row = NSStackView(views: [check, noteLabel])
        row.orientation = .horizontal
        row.spacing = 8
        list.addArrangedSubview(row)
        rows.append((bid, check))
    }

    private var checked: [String] { rows.filter { $0.check.state == .on }.map(\.bid) }

    private func updateSave() {
        saveButton.isEnabled = checked.count >= 2
        saveButton.toolTip = checked.count >= 2 ? nil : "Pick at least two apps"
    }

    @objc private func toggled() { updateSave() }

    /// The Letter choice shows the letter the name starts with (or the first app's, with no name).
    private func updateLetterIcon() {
        let t = nameField.stringValue.trimmingCharacters(in: .whitespaces)
        let source = t.isEmpty ? (checked.first.map(Apps.name) ?? "") : t
        let letter = source.first.map { String($0).uppercased() } ?? "?"
        iconPopup.item(at: 0)?.image = GroupIcon.image(symbol: nil, letter: letter)
    }
    func controlTextDidChange(_ obj: Notification) { updateLetterIcon() }

    @objc private func addOther() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.application]
        panel.directoryURL = URL(fileURLWithPath: "/Applications")
        panel.allowsMultipleSelection = true
        panel.prompt = "Add"
        panel.beginSheetModal(for: window) { [weak self] result in
            guard let self, result == .OK else { return }
            for url in panel.urls {
                if let bid = Bundle(url: url)?.bundleIdentifier, bid != Bundle.main.bundleIdentifier { self.addRow(bid, checked: true) }
            }
            self.updateSave()
        }
    }

    @objc private func save() {
        let t = nameField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        let members = checked
        guard members.count >= 2 else { return }
        if !isNew && group == nil { window.close(); return }   // group was removed meanwhile
        returnFocus = false
        window.close()
        Huddle.shared.applyEditor(group: group, members: members, title: t.isEmpty ? nil : t,
                                  symbol: iconPopup.selectedItem?.representedObject as? String, anchor: previousApp?.bundleIdentifier)
    }

    @objc private func cancel() { window.close() }

    func windowWillClose(_ notification: Notification) {
        if returnFocus, let app = previousApp, app.bundleIdentifier != Bundle.main.bundleIdentifier { app.activate() }
        DispatchQueue.main.async { if GroupEditor.current === self { GroupEditor.current = nil } }
    }
}
