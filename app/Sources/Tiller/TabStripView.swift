import AppKit

@MainActor
protocol TabStripDelegate: AnyObject {
    func tabStrip(_ strip: TabStripView, select tab: Tab)
    func tabStrip(_ strip: TabStripView, close tab: Tab)
    /// The user dragged `tab` to `index`.
    func tabStrip(_ strip: TabStripView, move tab: Tab, to index: Int)
    func tabStripNewTab(_ strip: TabStripView)
    /// The menu for a right-click on `tab`.
    func tabStrip(_ strip: TabStripView, menuFor tab: Tab) -> NSMenu?
    /// The menu of a tab group's header.
    func tabStrip(_ strip: TabStripView, menuFor group: TabGroup) -> NSMenu?
}

/// The tabs, as a row in the toolbar or a column in the sidebar. In a row,
/// tabs share the width equally up to a maximum, like Safari's compact tabs.
/// Crowded tabs drop their titles and show only the icon; past that the row
/// scrolls to keep the selected tab in view. In a column, each tab is a row
/// as wide as the sidebar, a New Tab row follows the last one, and the column
/// scrolls. Tabs can be dragged to reorder them. A tab group's tabs carry
/// its color, after a header with its title.
final class TabStripView: NSView {
    enum Orientation {
        case horizontal
        case vertical
    }

    weak var delegate: TabStripDelegate?
    var orientation = Orientation.horizontal {
        didSet {
            guard orientation != oldValue else { return }
            drag = nil
            scrollOffset = 0
            frozenLength = nil
            userScrolled = false
            newTabRow.isHidden = !isVertical
            layoutItems(animated: false)
        }
    }

    private static let maxTabWidth: CGFloat = 240
    /// Below this, tabs show only their icon.
    static let titleMinWidth: CGFloat = 104
    private static let minTabWidth: CGFloat = 34
    private static let rowHeight: CGFloat = 34
    private static let headerHeight: CGFloat = 22
    private static let animationDuration = Theme.Duration.slide
    private static let edgeFadeLength: CGFloat = 16

    private var items: [TabItemView] = []
    /// The header before each group's first tab, by group.
    private var headers: [ObjectIdentifier: TabGroupHeaderView] = [:]
    private var selectedItem: TabItemView?
    /// How far the row is scrolled when the tabs don't fit.
    private var scrollOffset: CGFloat = 0
    /// Positions are along the row or column.
    private var drag: (item: TabItemView, start: CGFloat, origin: CGFloat, moved: Bool)?
    /// Follows the last tab of a column.
    private let newTabRow = NewTabRowView()
    /// The tab width held while tabs close under the mouse, so the next
    /// close button stays where the last one was, as in Safari. Let go when
    /// the mouse leaves the row.
    private var frozenLength: CGFloat?
    /// The user scrolled the row, so a layout doesn't scroll it back to the
    /// selected tab until the selection changes.
    private var userScrolled = false
    /// Fades the ends of a row that is scrolled past them.
    private let edgeFade = CAGradientLayer()

    override var isFlipped: Bool { true }

    override init(frame: NSRect) {
        super.init(frame: frame)
        clipsToBounds = true
        wantsLayer = true
        // VoiceOver reads the tabs as one group, with each one's place in it.
        setAccessibilityElement(true)
        setAccessibilityRole(.tabGroup)
        setAccessibilityLabel("Tabs")
        newTabRow.isHidden = true
        newTabRow.onClick = { [weak self] in self.map { $0.delegate?.tabStripNewTab($0) } }
        addSubview(newTabRow)
    }

    required init?(coder: NSCoder) { fatalError() }

    /// Rebuilds the row for `tabs`, reusing item views for tabs already shown.
    /// Tabs that move slide to their new place, and new ones fade in.
    func update(tabs: [Tab], selected: Tab?) {
        // The row changed under a drag; the drag's order no longer holds.
        drag = nil
        let lengthBefore = tabLength
        let selectedBefore = selectedItem
        var existing = Dictionary(uniqueKeysWithValues: items.map { (ObjectIdentifier($0.tab), $0) })
        var added: [TabItemView] = []
        items = tabs.map { tab in
            if let item = existing.removeValue(forKey: ObjectIdentifier(tab)) { return item }
            let item = TabItemView(tab: tab)
            item.strip = self
            item.onSelect = { [weak self] in self.map { $0.delegate?.tabStrip($0, select: tab) } }
            item.onClose = { [weak self] in self.map { $0.delegate?.tabStrip($0, close: tab) } }
            addSubview(item)
            added.append(item)
            return item
        }
        existing.values.forEach { $0.leave() }
        selectedItem = items.first { $0.tab === selected }
        if selectedItem !== selectedBefore { userScrolled = false }
        if !added.isEmpty {
            frozenLength = nil
        } else if !existing.isEmpty, !isVertical, isMouseInside {
            frozenLength = frozenLength ?? lengthBefore
        }
        // Selection changes redraw the two tabs concerned on their own; a tab
        // whose title or icon changed came through `refresh(_:)` already.
        for item in items {
            item.isSelected = item === selectedItem
            item.refreshGroup()
        }
        added.forEach { $0.refresh() }
        let animate = window != nil && !items.isEmpty && (added.count < items.count || !existing.isEmpty)
        layoutItems(animated: animate, fadeIn: animate ? added : [])
    }

    func refresh(_ tab: Tab) {
        items.first { $0.tab === tab }?.refresh()
    }

    override func layout() {
        super.layout()
        // A column, or a row the user scrolled, stays where it was put.
        layoutItems(animated: false, reveal: !isVertical && !userScrolled)
    }

    override func scrollWheel(with event: NSEvent) {
        var delta = event.scrollingDeltaY
        if !isVertical {
            guard overflows else { return super.scrollWheel(with: event) }
            // A trackpad swipes sideways; a plain mouse wheel only turns.
            if abs(event.scrollingDeltaX) > abs(event.scrollingDeltaY) { delta = event.scrollingDeltaX }
            userScrolled = true
        }
        let before = scrollOffset
        scrollOffset -= delta * (event.hasPreciseScrollingDeltas ? 1 : 10)
        layoutItems(animated: false, reveal: false, scrolledFrom: before)
    }

    private var hoverArea: NSTrackingArea?

    // Only its own area is replaced, leaving AppKit's, such as the tooltip's.
    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let hoverArea { removeTrackingArea(hoverArea) }
        let area = NSTrackingArea(
            rect: bounds, options: [.mouseEnteredAndExited, .activeInActiveApp, .inVisibleRect], owner: self)
        addTrackingArea(area)
        hoverArea = area
    }

    override func mouseExited(with event: NSEvent) {
        guard frozenLength != nil else { return }
        frozenLength = nil
        layoutItems(animated: true, reveal: !userScrolled)
    }

    private var isMouseInside: Bool {
        guard let window else { return false }
        return bounds.contains(convert(window.mouseLocationOutsideOfEventStream, from: nil))
    }

    // MARK: Accessibility

    // In the order shown, which the subviews lose while a tab is dragged.
    override func accessibilityChildren() -> [Any]? {
        isVertical ? items as [NSView] + [newTabRow] : items
    }

    override func accessibilityTabs() -> [Any]? { items }

    // MARK: Layout

    fileprivate var isVertical: Bool { orientation == .vertical }
    private var spacing: CGFloat { isVertical ? 2 : 4 }
    /// The room along the row or column.
    private var extent: CGFloat { isVertical ? bounds.height : bounds.width }

    /// A tab's size along the row or column.
    private var tabLength: CGFloat {
        if isVertical { return Self.rowHeight }
        if let frozenLength { return frozenLength }
        let count = CGFloat(max(1, items.count))
        let headings = groupStarts().reduce(0) { $0 + headerLength($1.group) + spacing }
        let fit = (bounds.width - headings - spacing * (count - 1)) / count
        return min(Self.maxTabWidth, max(Self.minTabWidth, fit)).rounded(.down)
    }

    /// The tabs, and a column's New Tab row, take more room than there is.
    private var overflows: Bool { plan(length: tabLength).total > extent }

    /// Where each tab and each group's header start along the row or
    /// column, and how long the lot is with a column's New Tab row.
    private struct Plan {
        var starts: [CGFloat] = []
        var headers: [(group: TabGroup, start: CGFloat, length: CGFloat)] = []
        /// Where a column's New Tab row starts.
        var end: CGFloat = 0
        var total: CGFloat = 0
    }

    /// The tabs that start a group, which a header comes before.
    private func groupStarts() -> [(index: Int, group: TabGroup)] {
        items.indices.compactMap { index in
            guard let group = items[index].tab.group, index == 0 || items[index - 1].tab.group !== group else { return nil }
            return (index, group)
        }
    }

    private func headerLength(_ group: TabGroup) -> CGFloat {
        isVertical ? Self.headerHeight : TabGroupHeaderView.width(for: group)
    }

    private func plan(length: CGFloat) -> Plan {
        var plan = Plan()
        var position: CGFloat = 0
        for (index, item) in items.enumerated() {
            if let group = item.tab.group, index == 0 || items[index - 1].tab.group !== group {
                let header = headerLength(group)
                plan.headers.append((group, position, header))
                position += header + spacing
            }
            plan.starts.append(position)
            position += length + spacing
        }
        plan.end = position
        plan.total = position + (isVertical ? length + spacing : 0) - spacing
        return plan
    }

    private func rect(_ start: CGFloat, length: CGFloat) -> NSRect {
        let position = start - scrollOffset
        return isVertical
            ? NSRect(x: 0, y: position, width: bounds.width, height: length)
            : NSRect(x: position, y: 0, width: length, height: bounds.height)
    }

    /// `reveal` scrolls the selected tab into view. `scrolledFrom` is the
    /// offset before a scroll, which moves only the tabs in view.
    private func layoutItems(animated: Bool, fadeIn: [TabItemView] = [], reveal: Bool = true, scrolledFrom: CGFloat? = nil) {
        guard !items.isEmpty else { return }
        // Under Reduce Motion tabs land in their new places at once.
        let animated = animated && !Theme.reduceMotion
        let length = tabLength
        let extent = extent
        let compact = (isVertical ? bounds.width : length) < Self.titleMinWidth
        let plan = plan(length: length)
        let total = plan.total
        if total <= extent {
            scrollOffset = 0
        } else {
            if reveal, let selectedItem, let index = items.firstIndex(of: selectedItem) {
                let start = plan.starts[index]
                scrollOffset = min(max(scrollOffset, start + length - extent), start)
            }
            scrollOffset = min(max(0, scrollOffset), total - extent)
        }
        // Scrolled against an end, as momentum does for a while, nothing moves.
        if let scrolledFrom, scrolledFrom == scrollOffset { return }
        updateEdgeFade(overflowing: total > extent, total: total)
        // A scroll moves only the tabs that were or will be in view. One out
        // of view both before and after keeps its old frame, which a later
        // layout puts right; moving hundreds per scroll step adds up.
        let visible = isVertical ? bounds.insetBy(dx: 0, dy: -length) : bounds.insetBy(dx: -length, dy: 0)
        let culls = scrolledFrom != nil && !animated
        // A new tab fades in where it lands while the others make room.
        for item in fadeIn {
            item.frame = rect(plan.starts[items.firstIndex(of: item) ?? 0], length: length)
            item.fadeUp(duration: Self.animationDuration)
        }
        var unused = headers
        var placed: [(TabGroupHeaderView, NSRect)] = []
        for header in plan.headers {
            let key = ObjectIdentifier(header.group)
            let frame = rect(header.start, length: header.length)
            let view: TabGroupHeaderView
            if let existing = unused.removeValue(forKey: key) {
                view = existing
            } else {
                view = TabGroupHeaderView(group: header.group)
                view.onMenu = { [weak self, weak view] in
                    guard let self, let group = view?.group else { return nil }
                    return self.delegate?.tabStrip(self, menuFor: group)
                }
                headers[key] = view
                addSubview(view, positioned: .below, relativeTo: nil)
                view.frame = frame
                if animated { view.fadeUp(duration: Self.animationDuration) }
            }
            view.update(count: items.filter { $0.tab.group === header.group }.count, vertical: isVertical, compact: compact)
            placed.append((view, frame))
        }
        for (key, view) in unused {
            headers[key] = nil
            view.removeFromSuperview()
        }
        NSAnimationContext.runAnimationGroup { context in
            context.duration = animated ? Self.animationDuration : 0
            context.allowsImplicitAnimation = animated
            context.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            for (view, frame) in placed {
                if animated { view.animator().frame = frame } else { view.frame = frame }
            }
            for (index, item) in items.enumerated() where item !== drag?.item {
                let frame = rect(plan.starts[index], length: length)
                if culls, !item.frame.intersects(visible), !frame.intersects(visible) { continue }
                item.isCompact = compact
                item.closesOnTrailing = isVertical && !compact
                if animated {
                    item.animator().frame = frame
                    item.animator().alphaValue = 1
                } else {
                    item.frame = frame
                    item.alphaValue = 1
                }
            }
            newTabRow.isCompact = compact
            let frame = rect(plan.end, length: length)
            if animated {
                newTabRow.animator().frame = frame
            } else {
                newTabRow.frame = frame
            }
        }
    }

    /// Fades a row's or column's leading end when tabs are scrolled past it
    /// and its trailing end when more follow, so clipped tabs show they are
    /// there.
    private func updateEdgeFade(overflowing: Bool, total: CGFloat) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        guard overflowing, extent > 0 else {
            layer?.mask = nil
            return
        }
        let fade = min(Self.edgeFadeLength / extent, 0.5)
        // The strip is flipped, so its layer's y runs down: a column starts
        // at the top.
        edgeFade.startPoint = isVertical ? CGPoint(x: 0.5, y: 0) : CGPoint(x: 0, y: 0.5)
        edgeFade.endPoint = isVertical ? CGPoint(x: 0.5, y: 1) : CGPoint(x: 1, y: 0.5)
        let opaque = CGColor(gray: 0, alpha: 1)
        let clear = CGColor(gray: 0, alpha: 0)
        edgeFade.colors = [
            scrollOffset > 0.5 ? clear : opaque, opaque, opaque,
            scrollOffset < total - extent - 0.5 ? clear : opaque,
        ]
        edgeFade.locations = [0, NSNumber(value: Double(fade)), NSNumber(value: Double(1 - fade)), 1]
        edgeFade.frame = bounds
        if layer?.mask !== edgeFade { layer?.mask = edgeFade }
    }

    // MARK: Dragging

    private func position(of event: NSEvent) -> CGFloat {
        let point = convert(event.locationInWindow, from: nil)
        return isVertical ? point.y : point.x
    }

    fileprivate func beginDrag(_ item: TabItemView, with event: NSEvent) {
        drag = (item, position(of: event), isVertical ? item.frame.minY : item.frame.minX, false)
    }

    fileprivate func continueDrag(with event: NSEvent) {
        guard var drag, let from = items.firstIndex(of: drag.item) else { return }
        let delta = position(of: event) - drag.start
        if !drag.moved {
            guard abs(delta) > 4, items.count > 1 else { return }
            drag.moved = true
            // Keep the dragged tab above its neighbours.
            addSubview(drag.item, positioned: .above, relativeTo: nil)
        }
        self.drag = drag
        let length = tabLength
        let starts = plan(length: length).starts
        let last = (starts.last ?? 0) - scrollOffset
        let position = min(max(-scrollOffset, drag.origin + delta), last)
        if isVertical {
            drag.item.frame.origin.y = position
        } else {
            drag.item.frame.origin.x = position
        }
        let center = position + length / 2 + scrollOffset
        let to = min(items.count - 1, max(0, starts.lastIndex { $0 <= center } ?? 0))
        if to != from {
            items.insert(items.remove(at: from), at: to)
            layoutItems(animated: true, reveal: false)
        }
    }

    fileprivate func endDrag() {
        guard let drag else { return }
        self.drag = nil
        guard drag.moved, let index = items.firstIndex(of: drag.item) else { return }
        layoutItems(animated: true, reveal: false)
        delegate?.tabStrip(self, move: drag.item.tab, to: index)
    }
}

/// One tab: favicon or spinner, title, and a close button that replaces the
/// icon on hover, or sits at the end of a sidebar's tab.
final class TabItemView: NSView {
    let tab: Tab
    fileprivate weak var strip: TabStripView?
    var onSelect: (() -> Void)?
    var onClose: (() -> Void)?
    var isSelected = false {
        didSet {
            guard isSelected != oldValue else { return }
            titleLabel.font = .systemFont(ofSize: Theme.FontSize.secondary, weight: isSelected ? .medium : .regular)
            setAccessibilityValue(isSelected)
            setAccessibilitySelected(isSelected)
            updateAppearance()
        }
    }
    /// Too narrow for a title: the icon sits in the middle.
    var isCompact = false {
        didSet {
            guard isCompact != oldValue else { return }
            titleLabel.isHidden = isCompact
            // Off before on, so the two never hold at once.
            (isCompact ? iconLeading : iconCentered).isActive = false
            (isCompact ? iconCentered : iconLeading).isActive = true
            updateAppearance()
        }
    }

    /// The close button sits at the end, on the selected tab too, and the
    /// icon stays.
    var closesOnTrailing = false {
        didSet {
            guard closesOnTrailing != oldValue else { return }
            // Off before on, so the two never hold at once.
            (closesOnTrailing ? closeOverIcon : closeTrailing).isActive = false
            (closesOnTrailing ? closeTrailing : closeOverIcon).isActive = true
            updateAppearance()
        }
    }

    private let icon = FaviconView()
    /// A red dot on the icon's corner while the page records from the camera
    /// or microphone.
    private let captureDot = PassThroughView()
    /// The tab group's color: a line under a row's tab, a bar beside a
    /// column's.
    private let groupMark = PassThroughView()
    private var groupTitle: String?
    private let spinner = NSProgressIndicator()
    private let titleLabel = NSTextField(labelWithString: "")
    private let closeButton = HoverButton()
    private var isHovered = false { didSet { if isHovered != oldValue { updateAppearance() } } }
    private var isPressed = false { didSet { updateAppearance() } }
    private var iconLeading: NSLayoutConstraint!
    private var iconCentered: NSLayoutConstraint!
    private var closeOverIcon: NSLayoutConstraint!
    private var closeTrailing: NSLayoutConstraint!
    private var titleToClose: NSLayoutConstraint!

    private static let globe = NSImage(systemSymbolName: "globe", accessibilityDescription: nil)
    private static let closeImage = Theme.closeImage(size: 9, label: "Close Tab")
    private static let closeSize: CGFloat = 18
    private static let captureDotSize: CGFloat = 7

    init(tab: Tab) {
        self.tab = tab
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = Theme.Radius.row
        layer?.cornerCurve = .continuous
        // VoiceOver reads a tab as one of a group of radio buttons, as it
        // does the tabs of a tab view.
        setAccessibilityElement(true)
        setAccessibilityRole(.radioButton)
        setAccessibilityValue(false)
        setAccessibilitySelected(false)
        setAccessibilityCustomActions([
            NSAccessibilityCustomAction(name: "Close Tab", target: self, selector: #selector(closeFromAccessibility)),
        ])

        icon.imageScaling = .scaleProportionallyDown
        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.isDisplayedWhenStopped = false

        titleLabel.font = .systemFont(ofSize: Theme.FontSize.secondary)
        titleLabel.lineBreakMode = .byTruncatingTail
        titleLabel.cell?.truncatesLastVisibleLine = true
        titleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        closeButton.image = Self.closeImage
        closeButton.isBordered = false
        closeButton.bezelStyle = .accessoryBarAction
        closeButton.contentTintColor = Theme.secondaryText
        closeButton.target = self
        closeButton.action = #selector(closeClicked)
        closeButton.toolTip = "Close Tab"
        // A round plate under the mouse, as in Safari.
        closeButton.plateRadius = Self.closeSize / 2

        captureDot.wantsLayer = true
        captureDot.layer?.cornerRadius = Self.captureDotSize / 2
        captureDot.isHidden = true
        groupMark.wantsLayer = true
        groupMark.layer?.cornerRadius = 1
        groupMark.isHidden = true
        addSubview(groupMark)

        for view in [icon, spinner, titleLabel, closeButton, captureDot] as [NSView] {
            view.translatesAutoresizingMaskIntoConstraints = false
            addSubview(view)
        }
        iconLeading = icon.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10)
        iconCentered = icon.centerXAnchor.constraint(equalTo: centerXAnchor)
        // On hover the close button takes the icon's place, as in Safari.
        closeOverIcon = closeButton.centerXAnchor.constraint(equalTo: icon.centerXAnchor)
        closeTrailing = closeButton.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -6)
        titleToClose = titleLabel.trailingAnchor.constraint(lessThanOrEqualTo: closeButton.leadingAnchor, constant: -2)
        // Gives way in a compact tab, which has no room after a centered icon.
        let titleLeading = titleLabel.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: 7)
        titleLeading.priority = .defaultHigh
        NSLayoutConstraint.activate([
            iconLeading,
            icon.centerYAnchor.constraint(equalTo: centerYAnchor),
            icon.widthAnchor.constraint(equalToConstant: 16),
            icon.heightAnchor.constraint(equalToConstant: 16),
            captureDot.centerXAnchor.constraint(equalTo: icon.trailingAnchor, constant: -1),
            captureDot.centerYAnchor.constraint(equalTo: icon.topAnchor, constant: 1),
            captureDot.widthAnchor.constraint(equalToConstant: Self.captureDotSize),
            captureDot.heightAnchor.constraint(equalToConstant: Self.captureDotSize),
            spinner.centerXAnchor.constraint(equalTo: icon.centerXAnchor),
            spinner.centerYAnchor.constraint(equalTo: icon.centerYAnchor),
            closeOverIcon,
            closeButton.centerYAnchor.constraint(equalTo: icon.centerYAnchor),
            closeButton.widthAnchor.constraint(equalToConstant: Self.closeSize),
            closeButton.heightAnchor.constraint(equalToConstant: Self.closeSize),

            titleLeading,
            titleLabel.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -10),
            titleLabel.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
        refresh()
    }

    required init?(coder: NSCoder) { fatalError() }

    func refresh() {
        let title = tab.displayTitle
        let capturing = tab.capturing.isEmpty ? "" : " – using your \(MediaDevice.names(tab.capturing))"
        let grouped = tab.group.map { " – in \($0.title)" } ?? ""
        if titleLabel.stringValue != title || toolTip != title + capturing + grouped {
            titleLabel.stringValue = title
            toolTip = title + capturing + grouped
            setAccessibilityLabel(title + capturing + grouped)
        }
        icon.image = tab.favicon ?? Self.globe
        icon.contentTintColor = Theme.secondaryText
        updateAppearance()
    }

    private func updateAppearance() {
        let fill = Theme.fill(hovered: isHovered, pressed: isPressed, selected: isSelected)
        // The fill eases between rest, hover and selected rather than snapping.
        withEasing { layer?.backgroundColor = fill.layerColor }
        // Under Increase Contrast the selected tab gets an outline too.
        layer?.borderWidth = Theme.hairlineWidth
        layer?.borderColor = Theme.selectionOutline(selected: isSelected).layerColor
        // Unselected titles in secondary gray read as disabled; the weight
        // alone marks the selected one. A tab whose page isn't loaded,
        // restored at launch or unloaded to save memory, is dimmed for that.
        let dimmed = !tab.isStarted && !isSelected
        titleLabel.textColor = dimmed ? Theme.secondaryText : Theme.text
        // A compact tab only offers to close when it is the selected one, so a
        // pass of the mouse along a crowded row can't hit a close button.
        let showsClose = closesOnTrailing ? isHovered || isSelected : isHovered && (!isCompact || isSelected)
        closeButton.setShown(showsClose)
        titleToClose.isActive = closesOnTrailing && showsClose
        let coversIcon = showsClose && !closesOnTrailing
        icon.setShown(!(coversIcon || tab.isLoading), alpha: dimmed ? 0.5 : 1)
        captureDot.layer?.backgroundColor = Theme.danger.layerColor
        // Over the icon, the spinner or the close button, whichever is there.
        captureDot.setShown(!tab.capturing.isEmpty)
        if tab.isLoading && !coversIcon {
            spinner.startAnimation(nil)
        } else {
            spinner.stopAnimation(nil)
        }
    }

    override func updateLayer() {
        super.updateLayer()
        updateAppearance() // layer colors don't follow light/dark changes on their own
        groupMark.layer?.backgroundColor = tab.group?.nsColor.layerColor
    }

    /// Shows the tab's group, or that it has none, after it joined or left one.
    func refreshGroup() {
        groupMark.isHidden = tab.group == nil
        groupMark.layer?.backgroundColor = tab.group?.nsColor.layerColor
        if groupTitle != tab.group?.title {
            groupTitle = tab.group?.title
            refresh()
        }
        needsLayout = true
    }

    override func layout() {
        super.layout()
        groupMark.frame = strip?.isVertical == true
            ? NSRect(x: 1, y: 8, width: 3, height: max(0, bounds.height - 16))
            : NSRect(x: 8, y: 0, width: max(0, bounds.width - 16), height: 2)
    }

    override var wantsUpdateLayer: Bool { true }

    // MARK: Mouse

    private var hoverArea: NSTrackingArea?

    // Only its own area is replaced, leaving AppKit's, such as the tooltip's.
    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let hoverArea { removeTrackingArea(hoverArea) }
        let area = NSTrackingArea(
            rect: bounds, options: [.mouseEnteredAndExited, .activeInActiveApp, .inVisibleRect], owner: self)
        addTrackingArea(area)
        hoverArea = area
        // A tab that slides under a still mouse, or out from under it, gets
        // no enter or exit event.
        if let window, NSApp.isActive {
            isHovered = bounds.contains(convert(window.mouseLocationOutsideOfEventStream, from: nil))
        }
    }

    override func mouseEntered(with event: NSEvent) { isHovered = true }

    override func mouseExited(with event: NSEvent) {
        isHovered = false
        isPressed = false
    }

    override func mouseDown(with event: NSEvent) {
        isPressed = true
        onSelect?()
        strip?.beginDrag(self, with: event)
    }

    override func mouseDragged(with event: NSEvent) { strip?.continueDrag(with: event) }

    override func mouseUp(with event: NSEvent) {
        isPressed = false
        strip?.endDrag()
    }

    /// Whether the middle button went down on this tab, so a release here
    /// from a press that began elsewhere closes nothing.
    private var middlePressed = false

    override func otherMouseDown(with event: NSEvent) {
        guard event.buttonNumber == 2 else { return super.otherMouseDown(with: event) }
        middlePressed = true
    }

    // Middle click closes, as in other browsers.
    override func otherMouseUp(with event: NSEvent) {
        guard event.buttonNumber == 2 else { return super.otherMouseUp(with: event) }
        let pressed = middlePressed
        middlePressed = false
        if pressed, bounds.contains(convert(event.locationInWindow, from: nil)) { onClose?() }
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        guard let strip else { return nil }
        return strip.delegate?.tabStrip(strip, menuFor: tab)
    }

    // Clicks in the tab select it instead of dragging the window.
    override var mouseDownCanMoveWindow: Bool { false }

    @objc private func closeClicked() { onClose?() }

    /// Closed, so fading out of the row while the others close up. It
    /// takes no more clicks meanwhile, which would act on a closed tab.
    private var isLeaving = false

    fileprivate func leave() {
        isLeaving = true
        onSelect = nil
        onClose = nil
        setAccessibilityElement(false)
        fadeOut(self, Theme.Duration.quick) { [weak self] in self?.removeFromSuperview() }
    }

    override func hitTest(_ point: NSPoint) -> NSView? { isLeaving ? nil : super.hitTest(point) }

    // MARK: Accessibility

    override func accessibilityPerformPress() -> Bool {
        onSelect?()
        return true
    }

    @objc private func closeFromAccessibility() -> Bool {
        onClose?()
        return true
    }
}

/// The row after the last tab of a sidebar, which opens a new tab.
final class NewTabRowView: NSView {
    var onClick: (() -> Void)?
    /// Too narrow for a title: the plus sits in the middle.
    var isCompact = false {
        didSet {
            guard isCompact != oldValue else { return }
            titleLabel.isHidden = isCompact
            // Off before on, so the two never hold at once.
            (isCompact ? iconLeading : iconCentered).isActive = false
            (isCompact ? iconCentered : iconLeading).isActive = true
        }
    }

    private let icon = NSImageView()
    private let titleLabel = NSTextField(labelWithString: "New Tab")
    private var isHovered = false { didSet { needsDisplay = true } }
    private var isPressed = false { didSet { needsDisplay = true } }
    private var iconLeading: NSLayoutConstraint!
    private var iconCentered: NSLayoutConstraint!

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.cornerRadius = Theme.Radius.row
        layer?.cornerCurve = .continuous
        toolTip = "New Tab"
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
        setAccessibilityLabel("New Tab")

        icon.image = Theme.symbol("plus", size: Theme.Symbol.row, label: "New Tab")
        icon.contentTintColor = Theme.secondaryText
        titleLabel.font = .systemFont(ofSize: Theme.FontSize.secondary)
        titleLabel.textColor = Theme.secondaryText
        titleLabel.lineBreakMode = .byTruncatingTail
        titleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        for view in [icon, titleLabel] as [NSView] {
            view.translatesAutoresizingMaskIntoConstraints = false
            addSubview(view)
        }
        iconLeading = icon.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10)
        iconCentered = icon.centerXAnchor.constraint(equalTo: centerXAnchor)
        // Gives way in a compact tab, which has no room after a centered icon.
        let titleLeading = titleLabel.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: 7)
        titleLeading.priority = .defaultHigh
        NSLayoutConstraint.activate([
            iconLeading,
            icon.centerYAnchor.constraint(equalTo: centerYAnchor),
            icon.widthAnchor.constraint(equalToConstant: 16),
            titleLeading,
            titleLabel.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -10),
            titleLabel.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
    }

    required init?(coder: NSCoder) { fatalError() }

    override var wantsUpdateLayer: Bool { true }

    override func updateLayer() {
        super.updateLayer()
        let fill = Theme.fill(hovered: isHovered, pressed: isPressed)
        withEasing { layer?.backgroundColor = fill.layerColor }
    }

    private var hoverArea: NSTrackingArea?

    // Only its own area is replaced, leaving AppKit's, such as the tooltip's.
    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let hoverArea { removeTrackingArea(hoverArea) }
        let area = NSTrackingArea(
            rect: bounds, options: [.mouseEnteredAndExited, .activeInActiveApp, .inVisibleRect], owner: self)
        addTrackingArea(area)
        hoverArea = area
    }

    override func mouseEntered(with event: NSEvent) { isHovered = true }

    override func mouseExited(with event: NSEvent) {
        isHovered = false
        isPressed = false
    }

    override func mouseDown(with event: NSEvent) { isPressed = true }

    override func mouseUp(with event: NSEvent) {
        isPressed = false
        if bounds.contains(convert(event.locationInWindow, from: nil)) { onClick?() }
    }

    override func accessibilityPerformPress() -> Bool {
        onClick?()
        return true
    }

    override var mouseDownCanMoveWindow: Bool { false }
}

/// A view that only draws: clicks go to what is under it.
private final class PassThroughView: NSView {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

/// The header before a tab group's first tab: its title in its color, and in
/// a column how many tabs it has. A click or right-click shows its menu.
final class TabGroupHeaderView: NSView {
    let group: TabGroup
    var onMenu: (() -> NSMenu?)?
    private let label = NSTextField(labelWithString: "")
    private let countLabel = NSTextField(labelWithString: "")
    private let plate = NSView()
    private var isVertical = false

    private static let font = NSFont.systemFont(ofSize: Theme.FontSize.caption, weight: .semibold)

    /// A row's header is as wide as its title, within limits.
    static func width(for group: TabGroup) -> CGFloat {
        let text = (group.title as NSString).size(withAttributes: [.font: font]).width
        return min(140, max(36, (text + 28).rounded(.up)))
    }

    override var isFlipped: Bool { true }

    init(group: TabGroup) {
        self.group = group
        super.init(frame: .zero)
        wantsLayer = true
        plate.wantsLayer = true
        plate.layer?.cornerRadius = Theme.Radius.row
        plate.layer?.cornerCurve = .continuous
        addSubview(plate)
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
        for field in [label, countLabel] {
            field.font = Self.font
            field.lineBreakMode = .byTruncatingTail
            field.cell?.truncatesLastVisibleLine = true
            addSubview(field)
        }
        countLabel.alignment = .right
        countLabel.textColor = Theme.secondaryText
    }

    required init?(coder: NSCoder) { fatalError() }

    func update(count: Int, vertical: Bool, compact: Bool) {
        isVertical = vertical
        label.stringValue = group.title
        label.isHidden = vertical && compact
        countLabel.stringValue = "\(count)"
        countLabel.isHidden = !vertical || compact
        let tabs = count == 1 ? "1 tab" : "\(count) tabs"
        toolTip = "\(group.title) – \(tabs) an agent opened"
        setAccessibilityLabel("\(group.title) tab group, \(tabs)")
        needsDisplay = true
        needsLayout = true
    }

    override var wantsUpdateLayer: Bool { true }

    // Layer colors don't follow light/dark changes on their own.
    override func updateLayer() {
        label.textColor = group.nsColor
        plate.layer?.backgroundColor = group.nsColor.withAlphaComponent(0.16).layerColor
    }

    override func layout() {
        super.layout()
        let height = label.intrinsicContentSize.height
        // A tinted chip in the group's color with its title, and in a column
        // the count at the end.
        plate.frame = isVertical ? bounds.insetBy(dx: 0, dy: 2) : bounds.insetBy(dx: 0, dy: 7)
        let y = (plate.frame.midY - height / 2).rounded()
        label.frame = NSRect(x: 10, y: y, width: max(0, bounds.width - (isVertical ? 44 : 16)), height: height)
        countLabel.frame = NSRect(x: bounds.width - 38, y: y, width: 28, height: height)
        needsDisplay = true
    }

    override func mouseDown(with event: NSEvent) {
        guard let menu = onMenu?() else { return }
        NSMenu.popUpContextMenu(menu, with: event, for: self)
    }

    override func menu(for event: NSEvent) -> NSMenu? { onMenu?() }

    override func accessibilityPerformPress() -> Bool {
        guard let menu = onMenu?() else { return false }
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: bounds.height), in: self)
        return true
    }
}
