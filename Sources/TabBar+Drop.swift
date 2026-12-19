import AppKit

extension TabBar {
    // MARK: Drop target (dragging another app's window onto this bar)

    func dropRect() -> NSRect {
        if vertical { return sideArea().insetBy(dx: 4, dy: 4) }
        return NSRect(x: 3, y: container.bounds.height - barHeight + 2, width: container.bounds.width - 6, height: barHeight - 4)
    }

    /// Where a window dragged over this bar offers to join the group (screen coordinates): the tab strip,
    /// or the whole sidebar.
    func dropZone() -> NSRect {
        let f = frame
        if vertical {
            let w = min(sideWidth, f.width)
            return NSRect(x: placement == .right ? f.maxX - w : f.minX, y: f.minY, width: w, height: f.height)
        }
        return NSRect(x: f.minX, y: f.maxY - barHeight - 10, width: f.width, height: barHeight + 20)
    }

    /// The drop overlay's label: one line on the top bar; "Add" over the app's name in a sidebar, or
    /// just a + with icons only.
    func layoutDropLabel(_ o: FillView) {
        guard let l = o.subviews.first as? NSTextField else { return }
        let lh = l.intrinsicContentSize.height
        l.frame = NSRect(x: 4, y: (o.bounds.height - lh) / 2, width: max(0, o.bounds.width - 8), height: lh)
    }

    func setDropTarget(_ appName: String?) {
        if let appName {
            expander.collapse()
            if dropOverlay == nil {
                let o = FillView()
                o.color = NSColor.controlAccentColor.withAlphaComponent(0.22)
                o.borderColor = .controlAccentColor
                let l = NSTextField(wrappingLabelWithString: "")
                l.font = .systemFont(ofSize: 12, weight: .semibold)
                l.alignment = .center
                o.addSubview(l)
                container.addSubview(o)
                dropOverlay = o
            }
            guard let o = dropOverlay else { return }
            o.frame = dropRect()
            o.radius = tabRadius
            if let l = o.subviews.first as? NSTextField {
                l.stringValue = !vertical ? "Add \(appName) to this group"
                    : sideWidth < sidebarMinNamed ? "+" : "Add\n\(appName)"
                l.preferredMaxLayoutWidth = max(0, o.bounds.width - 8)
                layoutDropLabel(o)
            }
            alphaValue = 1
            orderFrontRegardless()
        } else if let o = dropOverlay {
            o.removeFromSuperview()
            dropOverlay = nil
        }
    }
}
