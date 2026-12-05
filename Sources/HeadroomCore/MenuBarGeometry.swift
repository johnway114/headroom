import CoreGraphics

/// Where a popover can hang from, worked out from rectangles alone.
///
/// A status item is not always in the menu bar: when the front app's menus crowd
/// the bar, macOS keeps the item alive but parks it off the display (a frame far
/// to the left of every screen), and on a notched Mac an item can also sit in the
/// camera housing where nobody can click it. Anchoring a popover to either puts
/// the panel in the wrong place with its arrow off screen, so the item's frame has
/// to be judged before it is trusted.
public enum MenuBarGeometry {
    /// The menu bar strip. `visible` gives its height while the bar is showing;
    /// with auto-hide on, the bar's own thickness does.
    public static func menuBar(screen: CGRect, visible: CGRect, thickness: CGFloat) -> CGRect {
        let height = max(screen.maxY - visible.maxY, thickness)
        return CGRect(x: screen.minX, y: screen.maxY - height, width: screen.width, height: height)
    }

    /// Whether `item` is really sitting in this screen's menu bar, where a popover
    /// can hang off it.
    public static func holdsStatusItem(
        _ item: CGRect,
        screen: CGRect,
        visible: CGRect,
        thickness: CGFloat,
        notch: CGRect? = nil
    ) -> Bool {
        guard item.width > 2 else { return false }
        let bar = menuBar(screen: screen, visible: visible, thickness: thickness)
        guard item.midY >= bar.minY, item.midY <= bar.maxY else { return false }
        guard item.minX >= screen.minX, item.maxX <= screen.maxX else { return false }
        if let notch, notch.intersects(item) { return false }
        return true
    }

    /// The x for a popover's arrow when the item cannot be used as an anchor: the
    /// item's own centre where that is a real place on the menu bar, otherwise the
    /// right end of the bar. A parked item's frame is off screen, and clamping that
    /// to the edge would drop the panel somewhere the item never was.
    public static func anchorX(
        item: CGRect?,
        screen: CGRect,
        notch: CGRect? = nil,
        popoverWidth: CGFloat,
        margin: CGFloat
    ) -> CGFloat {
        let lowest = screen.minX + margin + popoverWidth / 2
        let highest = screen.maxX - margin - popoverWidth / 2
        guard highest >= lowest else { return screen.midX }
        guard let item, item.midX >= screen.minX, item.midX <= screen.maxX else { return highest }
        if let notch, item.midX >= notch.minX - margin, item.midX <= notch.maxX + margin { return highest }
        return min(max(item.midX, lowest), highest)
    }
}
