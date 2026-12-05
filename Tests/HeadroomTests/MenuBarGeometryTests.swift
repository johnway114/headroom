import CoreGraphics
import HeadroomCore
import Testing

/// Rectangles read off a 16-inch MacBook Pro: a 1728x1117 screen whose menu bar is
/// 33pt tall, with the camera housing between the two auxiliary areas. The parked
/// frame is the one macOS gave the status item while the front app's menus crowded
/// the bar, which is where the popover used to end up over the menu bar.
private let screen = CGRect(x: 0, y: 0, width: 1728, height: 1117)
private let visible = CGRect(x: 0, y: 0, width: 1728, height: 1084)
private let notch = CGRect(x: 771, y: 1085, width: 185, height: 32)
private let thickness: CGFloat = 24
/// Where a 312pt popover's arrow lands when it drops from the right end of the bar.
private let rightEndAnchor: CGFloat = 1728 - 12 - 156

struct MenuBarGeometryTests {
    @Test func menuBarIsTheStripAboveTheVisibleFrame() {
        let bar = MenuBarGeometry.menuBar(screen: screen, visible: visible, thickness: thickness)
        #expect(bar == CGRect(x: 0, y: 1084, width: 1728, height: 33))
    }

    @Test func menuBarFallsBackToItsOwnThicknessWhenAutoHidden() {
        let bar = MenuBarGeometry.menuBar(screen: screen, visible: screen, thickness: thickness)
        #expect(bar == CGRect(x: 0, y: 1093, width: 1728, height: 24))
    }

    @Test func acceptsAnItemSittingInTheMenuBar() {
        let item = CGRect(x: 1250, y: 1084, width: 22, height: 22)
        #expect(
            MenuBarGeometry.holdsStatusItem(
                item, screen: screen, visible: visible, thickness: thickness, notch: notch))
    }

    @Test func rejectsAnItemParkedOffScreen() {
        let parked = CGRect(x: -3844, y: 1084, width: 22, height: 22)
        #expect(
            !MenuBarGeometry.holdsStatusItem(
                parked, screen: screen, visible: visible, thickness: thickness, notch: notch))
    }

    @Test func rejectsAnItemBehindTheNotch() {
        let hidden = CGRect(x: 800, y: 1090, width: 22, height: 22)
        #expect(
            !MenuBarGeometry.holdsStatusItem(
                hidden, screen: screen, visible: visible, thickness: thickness, notch: notch))
    }

    @Test func rejectsAnItemBelowTheMenuBar() {
        let below = CGRect(x: 1250, y: 900, width: 22, height: 22)
        #expect(
            !MenuBarGeometry.holdsStatusItem(
                below, screen: screen, visible: visible, thickness: thickness, notch: notch))
    }

    @Test func rejectsACollapsedItem() {
        let collapsed = CGRect(x: 1250, y: 1084, width: 0, height: 22)
        #expect(
            !MenuBarGeometry.holdsStatusItem(
                collapsed, screen: screen, visible: visible, thickness: thickness, notch: notch))
    }

    @Test func anchorsUnderAnItemThatHasAPlaceOnTheBar() {
        let item = CGRect(x: 1250, y: 1084, width: 22, height: 22)
        let x = MenuBarGeometry.anchorX(
            item: item, screen: screen, notch: notch, popoverWidth: 312, margin: 12)
        #expect(x == item.midX)
    }

    @Test func anchorsAtTheRightEndForAParkedItem() {
        let parked = CGRect(x: -3844, y: 1084, width: 22, height: 22)
        let x = MenuBarGeometry.anchorX(
            item: parked, screen: screen, notch: notch, popoverWidth: 312, margin: 12)
        #expect(x == rightEndAnchor)
    }

    @Test func anchorsAtTheRightEndRatherThanTheNotch() {
        let behindNotch = CGRect(x: 850, y: 1090, width: 22, height: 22)
        let x = MenuBarGeometry.anchorX(
            item: behindNotch, screen: screen, notch: notch, popoverWidth: 312, margin: 12)
        #expect(x == rightEndAnchor)
    }

    @Test func keepsThePopoverOnScreenNearTheEdges() {
        let atEdge = CGRect(x: 1720, y: 1084, width: 22, height: 22)
        let x = MenuBarGeometry.anchorX(
            item: atEdge, screen: screen, notch: notch, popoverWidth: 312, margin: 12)
        #expect(x + 156 <= screen.maxX - 12)
    }
}
