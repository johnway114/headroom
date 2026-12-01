import AppKit
import HeadroomCore
import SwiftUI

@MainActor
final class StatusItemController: NSObject, NSPopoverDelegate {
    private let store: UsageStore
    private let statusItem: NSStatusItem
    private let popover = NSPopover()
    private let fallbackWindow: NSWindow
    private var refreshTimer: Timer?
    private var clockTimer: Timer?
    private var snapshotWatch: Task<Void, Never>?
    private var outsideClickMonitor: Any?
    private var panel: PopoverHostingController<UsagePopoverView>?
    /// What the popover currently hangs off: the status item, or its stand-in.
    private weak var anchorView: NSView?

    init(store: UsageStore) {
        self.store = store
        let positionKey = "NSStatusItem Preferred Position headroom"
        let current = UserDefaults.standard.object(forKey: positionKey) as? Double
        if current == nil || (current ?? 0) < 500 {
            UserDefaults.standard.set(560.0, forKey: positionKey)
        }
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        item.autosaveName = NSStatusItem.AutosaveName("headroom")
        self.statusItem = item
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 2, height: 2),
            styleMask: .borderless,
            backing: .buffered,
            defer: true
        )
        window.isOpaque = false
        window.backgroundColor = .clear
        window.level = .statusBar
        window.ignoresMouseEvents = true
        window.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle]
        self.fallbackWindow = window
        super.init()
    }

    func install() {
        popover.behavior = .transient
        popover.animates = false
        popover.delegate = self
        let hosting = PopoverHostingController(rootView: UsagePopoverView(store: store))
        hosting.onLayout = { [weak self] in self?.reanchorPopover() }
        popover.contentViewController = hosting
        panel = hosting
        // Builds the SwiftUI view and sizes the popover now, so the first open is
        // neither cold nor a resize.
        fitPopoverToPanel()

        guard let button = statusItem.button else { return }
        button.imagePosition = .imageOnly
        button.imageScaling = .scaleProportionallyDown
        button.setAccessibilityLabel("Headroom")
        button.setAccessibilityIdentifier("Headroom")
        button.target = self
        button.action = #selector(togglePopover)
        button.sendAction(on: [.leftMouseUp])
        renderButton()

        snapshotWatch = Task { [weak self] in
            guard let self else { return }
            while !Task.isCancelled {
                self.renderButton()
                try? await Task.sleep(for: .milliseconds(400))
            }
        }

        refreshTimer = Timer.scheduledTimer(withTimeInterval: 15 * 60, repeats: true) { [weak self] _ in
            guard let self else { return }
            Task { @MainActor in
                await self.store.refresh(force: false)
                self.renderButton()
            }
        }
        clockTimer = Timer.scheduledTimer(withTimeInterval: 30, repeats: true) { [weak self] _ in
            guard let self else { return }
            Task { @MainActor in
                self.store.tick()
                if self.popover.isShown {
                    self.renderButton()
                }
            }
        }
    }

    func showPopover(userOpened: Bool = false) {
        guard let button = statusItem.button else { return }
        if popover.isShown { return }
        NSApp.activate(ignoringOtherApps: true)
        if statusButtonIsVisible(button) {
            present(from: button)
            button.highlight(true)
        } else {
            presentFromMenuBarEdge(itemFrame: button.window.map { $0.convertToScreen(button.bounds) })
        }
        installOutsideClickMonitor()

        Task { await store.refresh(force: false) }
        // `--open` at launch is not an owner click: only a click may start `agy`.
        if userOpened { store.popoverOpened() }
    }

    /// Drops the popover out of the menu bar when the status item itself cannot be
    /// used as an anchor. When the front app's menus crowd the bar, macOS parks the
    /// item off screen (x far to the left of the display), and anchoring a popover
    /// there puts it nowhere near the bar with its arrow off screen. An invisible
    /// stand-in the size of a status item goes in the menu bar instead, so the
    /// popover still drops out of the bar, arrow and all.
    private func presentFromMenuBarEdge(itemFrame: NSRect?) {
        guard let view = fallbackWindow.contentView, let screen = NSScreen.main else { return }
        let bar = menuBarRect(on: screen)
        let centreX = MenuBarGeometry.anchorX(
            item: itemFrame,
            screen: screen.frame,
            notch: notchRect(on: screen),
            popoverWidth: Self.popoverWidth,
            margin: Self.screenMargin)
        let side = Self.anchorSide
        fallbackWindow.setFrame(
            NSRect(x: centreX - side / 2, y: bar.minY, width: side, height: side),
            display: true)
        fallbackWindow.orderFront(nil)
        present(from: view)
    }

    private func present(from view: NSView) {
        anchorView = view
        fitPopoverToPanel()
        popover.show(relativeTo: view.bounds, of: view, preferredEdge: .minY)
    }

    /// Sizes the popover to the panel before it is shown.
    ///
    /// NSPopover works out where its window goes when it is shown and then holds
    /// that origin, so a panel that grows afterwards climbs upwards, over the menu
    /// bar and off the top of the screen. Left to itself SwiftUI reports its height
    /// a moment after the window appears, which opened the popover small and jumped
    /// it into place; asking the panel what it needs first opens it at full size.
    private func fitPopoverToPanel() {
        guard let panel else { return }
        let size = panel.sizeThatFits(
            in: NSSize(width: Self.popoverWidth, height: .greatestFiniteMagnitude))
        guard size.height > 1 else { return }
        if popover.contentSize != size { popover.contentSize = size }
    }

    /// Backstop for a panel that changes height while it is open — a refresh that
    /// adds or drops rows — which would otherwise leave it climbing off its anchor.
    /// The drift check keeps re-seating it from looping.
    private func reanchorPopover() {
        guard popover.isShown, let view = anchorView, let window = view.window else { return }
        let arrowLine = window.convertToScreen(view.convert(view.bounds, to: nil)).minY
        let pane = popover.contentViewController?.view.window
        if let pane, abs(pane.frame.maxY - arrowLine) < 1 { return }
        popover.show(relativeTo: view.bounds, of: view, preferredEdge: .minY)
    }

    @objc private func togglePopover() {
        if popover.isShown {
            popover.performClose(nil)
        } else {
            showPopover(userOpened: true)
        }
    }

    func popoverDidClose(_ notification: Notification) {
        statusItem.button?.highlight(false)
        fallbackWindow.orderOut(nil)
        removeOutsideClickMonitor()
    }

    private func installOutsideClickMonitor() {
        guard outsideClickMonitor == nil else { return }
        outsideClickMonitor = NSEvent.addGlobalMonitorForEvents(
            matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown]
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.popover.performClose(nil)
            }
        }
    }

    private func removeOutsideClickMonitor() {
        guard let outsideClickMonitor else { return }
        NSEvent.removeMonitor(outsideClickMonitor)
        self.outsideClickMonitor = nil
    }

    /// Whether the status item is really sitting in the menu bar, where a popover
    /// can hang off it.
    private func statusButtonIsVisible(_ button: NSStatusBarButton) -> Bool {
        guard let window = button.window, let screen = window.screen ?? NSScreen.main else {
            return false
        }
        return MenuBarGeometry.holdsStatusItem(
            window.convertToScreen(button.bounds),
            screen: screen.frame,
            visible: screen.visibleFrame,
            thickness: NSStatusBar.system.thickness,
            notch: notchRect(on: screen))
    }

    private func menuBarRect(on screen: NSScreen) -> NSRect {
        MenuBarGeometry.menuBar(
            screen: screen.frame,
            visible: screen.visibleFrame,
            thickness: NSStatusBar.system.thickness)
    }

    /// The camera housing, when this screen has one: the gap between the two
    /// auxiliary areas the menu bar is split into.
    private func notchRect(on screen: NSScreen) -> NSRect? {
        guard let left = screen.auxiliaryTopLeftArea, let right = screen.auxiliaryTopRightArea,
              right.minX > left.maxX
        else { return nil }
        return NSRect(x: left.maxX, y: left.minY, width: right.minX - left.maxX, height: left.height)
    }

    private static let screenMargin: CGFloat = 12
    private static let popoverWidth = UsagePopoverView.width
    /// A status item's own square, so the stand-in anchor matches the real one.
    private static let anchorSide: CGFloat = 22

    private func renderButton() {
        guard let button = statusItem.button else { return }
        button.imagePosition = .imageOnly
        button.title = ""
        button.attributedTitle = NSAttributedString()
        if let snapshot = store.snapshot, let tightest = snapshot.tightest {
            let remaining = tightest.1.remainingShare
            button.image = MenuBarIcon.make(remaining: remaining)
            button.toolTip = Format.tooltip(for: snapshot, now: store.clock)
            button.setAccessibilityValue("\(Format.remainingPercent(tightest.1.amount)) percent remaining")
        } else if store.error != nil {
            button.image = MenuBarIcon.make(remaining: nil)
            button.toolTip = store.error
            button.setAccessibilityValue("error")
        } else {
            button.image = MenuBarIcon.make(remaining: nil)
            button.toolTip = "Headroom"
            button.setAccessibilityValue("loading")
        }
    }
}

/// Lets SwiftUI drive the popover's height: the content is a fixed-width column of
/// rows and AppKit resizes the popover to whatever that column asks for, rather
/// than the hand measurement that settled one row short and clipped the footer.
/// Each layout is reported, because a resize moves the popover off its anchor.
private final class PopoverHostingController<Content: View>: NSHostingController<Content> {
    var onLayout: (() -> Void)?

    override func viewDidLoad() {
        super.viewDidLoad()
        sizingOptions = [.preferredContentSize]
    }

    override func viewDidLayout() {
        super.viewDidLayout()
        onLayout?()
    }
}
