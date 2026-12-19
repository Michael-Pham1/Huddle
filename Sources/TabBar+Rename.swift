import AppKit

extension TabBar: NSTextFieldDelegate {
    // MARK: Renaming in place

    /// A bar showing the group's name (the top bar, or a sidebar that isn't icons only): edit it right there. Return saves, Esc cancels, clicking
    /// anywhere else saves. Returns false when there's no name on screen to edit (use the dialog).
    func beginRename() -> Bool {
        guard nameField == nil, let nameView, !nameView.isHidden, isVisible, let g = group else { return false }
        let f = BarTextField(string: g.title ?? "")
        f.placeholderString = "Group name"
        f.font = .systemFont(ofSize: 12, weight: .bold)
        f.isBezeled = false
        f.isBordered = false
        f.drawsBackground = false
        f.focusRingType = .none
        nameBox.color = NSColor.labelColor.withAlphaComponent(0.08)
        nameBox.borderColor = NSColor.labelColor.withAlphaComponent(0.12)
        nameBox.borderWidth = 1
        nameBox.radius = 7
        container.addSubview(nameBox)
        f.cell?.isScrollable = true
        f.cell?.wraps = false
        f.cell?.usesSingleLineMode = true
        f.delegate = self
        container.addSubview(f)
        nameField = f
        nameView.alphaValue = 0
        if vertical { placeNameField(f, over: nameView) } else { layoutTabs() }
        makeKey()
        makeFirstResponder(f)
        f.currentEditor()?.selectAll(nil)
        NotificationCenter.default.addObserver(self, selector: #selector(renameLostKey), name: NSWindow.didResignKeyNotification, object: self)
        return true
    }

    func placeNameField(_ f: NSTextField, over n: NSView) {
        // The box spans the name's row with 10 pt of room either side of the text and 6 pt above and below.
        let th = f.intrinsicContentSize.height
        let box = NSRect(x: n.frame.minX + 2, y: (n.frame.midY - (th + 12) / 2).rounded(), width: max(40, n.frame.width - 4), height: th + 12)
        nameBox.frame = box
        f.frame = NSRect(x: box.minX + 10, y: box.minY + 6, width: max(20, box.width - 20), height: th)
    }

    @objc private func renameLostKey() { endRename(save: true) }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy sel: Selector) -> Bool {
        if sel == #selector(NSResponder.insertNewline(_:)) { endRename(save: true); return true }
        if sel == #selector(NSResponder.cancelOperation(_:)) { endRename(save: false); return true }
        return false
    }

    func endRename(save: Bool) {
        guard let f = nameField else { return }
        nameField = nil              // first: everything below can come back here
        NotificationCenter.default.removeObserver(self, name: NSWindow.didResignKeyNotification, object: self)
        let text = f.stringValue
        f.delegate = nil
        f.removeFromSuperview()
        nameBox.removeFromSuperview()
        nameView?.alphaValue = 1
        if !vertical { layoutTabs() }                // back to the name's own width
        guard let g = group else { return }
        if save { Huddle.shared.setTitle(g, text) }
        Huddle.shared.focusGroupApp(g)
    }
}
