import AppKit
import TTYrantKit

/// A row of the Task Manager. The same object stands for the same thing
/// each time, which is how the list knows what is open and selected.
final class ProcessRow: NSObject {
    enum Key: Hashable {
        case group(ProcessGroup.Owner)
        /// Under its owner: one can change hands when a terminal gets another session.
        case process(ProcessIdentity, ProcessGroup.Owner)
    }

    let key: Key
    let owner: ProcessGroup.Owner
    fileprivate(set) var name = ""
    /// What kind of thing it is, before its name.
    fileprivate(set) var kind = ""
    fileprivate(set) var icon: NSImage?
    /// More on a group, after its name.
    fileprivate(set) var note = ""
    fileprivate(set) var details = ""
    fileprivate(set) var process: RunningProcess?
    fileprivate(set) var cpu: Double?
    fileprivate(set) var memory: UInt64 = 0
    /// How many processes a group has; nil for a process.
    fileprivate(set) var count: Int?
    fileprivate(set) var started: Date?
    fileprivate(set) var children: [ProcessRow] = []

    fileprivate init(key: Key, owner: ProcessGroup.Owner) {
        self.key = key
        self.owner = owner
    }

    /// Its own process, or all of a group's.
    var processes: [RunningProcess] {
        if let process { return [process] }
        func all(_ row: ProcessRow) -> [RunningProcess] { (row.process.map { [$0] } ?? []) + row.children.flatMap(all) }
        return all(self)
    }
}

/// The list, which asks to stop what is selected on Command-Delete. It opens
/// and folds at once: macOS's own way takes its time to slide the rows.
final class ProcessOutlineView: NSOutlineView {
    var onStop: () -> Bool = { false }
    /// Behind every other row, and on past the last one.
    var stripe = NSColor.clear

    override func drawBackground(inClipRect clipRect: NSRect) {
        super.drawBackground(inClipRect: clipRect)
        let height = rowHeight + intercellSpacing.height
        guard height > 0 else { return }
        stripe.setFill()
        var row = max(Int(clipRect.minY / height), 0)
        while CGFloat(row) * height < clipRect.maxY {
            if row % 2 == 1 {
                NSRect(x: clipRect.minX, y: CGFloat(row) * height, width: clipRect.width, height: height)
                    .intersection(clipRect).fill(using: .sourceOver)
            }
            row += 1
        }
    }

    func toggle(_ item: Any) {
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0
            context.allowsImplicitAnimation = false
            if isItemExpanded(item) { collapseItem(item) } else { expandItem(item) }
        }
    }

    override func makeView(withIdentifier identifier: NSUserInterfaceItemIdentifier, owner: Any?) -> NSView? {
        let view = super.makeView(withIdentifier: identifier, owner: owner)
        if identifier == NSOutlineView.disclosureButtonIdentifier, let button = view as? NSButton {
            button.target = self
            button.action = #selector(toggleRow(_:))
        }
        return view
    }

    @objc private func toggleRow(_ sender: NSButton) {
        if let item = item(atRow: row(for: sender)) { toggle(item) }
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        let flags = event.modifierFlags.intersection([.command, .control, .option, .shift])
        if window?.firstResponder === self, flags == .command, [51, 117].contains(event.keyCode), onStop() { return true }
        return super.performKeyEquivalent(with: event)
    }
}

/// The one window that lists every terminal's processes, by what started them.
@MainActor
final class TaskManagerWindowController: NSWindowController, NSWindowDelegate {
    enum Column: String, CaseIterable {
        case name, pid, cpu, memory, count, time

        var title: String {
            switch self {
            case .name: "Task"
            case .pid: "Process ID"
            case .cpu: "CPU"
            case .memory: "Memory"
            case .count: "Processes"
            case .time: "Running"
            }
        }

        var width: CGFloat {
            switch self {
            case .name: 380
            case .pid, .count: 86
            case .cpu: 70
            case .memory, .time: 84
            }
        }
    }

    let model: TaskManagerModel
    let outline = ProcessOutlineView()
    private(set) var rows: [ProcessRow] = []
    private var known: [ProcessRow.Key: ProcessRow] = [:]
    /// The processes the user folded. A group starts folded, and all in it open.
    private var folded: Set<ProcessRow.Key> = []
    /// While the list is filled again, what opens and folds is not the user's doing.
    private var isReloading = false
    private let appearance: AppearanceStore
    private let onReveal: (String) -> Void
    /// Asks the user before anything is stopped: what, why it matters, the button.
    var confirm: (String, String, String) -> Bool = { Confirm.ask($0, detail: $1, button: $2) }
    var stop: ([ProcessIdentity], Bool) -> Void = { TaskManagerModel.stop($0, force: $1) }

    private let detail = NSTextField(wrappingLabelWithString: "")
    private let revealButton = NSButton(title: "Go to Terminal", target: nil, action: nil)
    private let copyButton = NSButton(title: "Copy Session ID", target: nil, action: nil)
    private let stopButton = NSButton(title: "Stop…", target: nil, action: nil)
    private let forceButton = NSButton(title: "Force Stop…", target: nil, action: nil)

    init(model: TaskManagerModel, appearance: AppearanceStore, onReveal: @escaping (String) -> Void) {
        self.model = model
        self.appearance = appearance
        self.onReveal = onReveal
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 980, height: 560),
            styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
        window.title = "Task Manager"
        window.isReleasedWhenClosed = false
        window.tabbingMode = .disallowed
        window.contentMinSize = NSSize(width: 520, height: 260)
        super.init(window: window)
        build()
        window.center()
        window.setFrameAutosaveName("Task Manager")
        window.delegate = self
        model.onChange = { [weak self] in self?.reload() }
        followTheme()
        showSelection()
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    func show() {
        showWindow(nil)
        window?.makeKeyAndOrderFront(nil)
        window?.makeFirstResponder(outline)
        model.watch(true)
    }

    // MARK: Window

    func windowWillClose(_ notification: Notification) { model.watch(false) }

    /// Covered, minimized or on another space, it reads nothing.
    func windowDidChangeOcclusionState(_ notification: Notification) {
        guard let window else { return }
        model.watch(window.isVisible && window.occlusionState.contains(.visible))
    }

    private func followTheme() {
        withObservationTracking {
            let current = appearance.appearance
            ChromeColors.shared.follow(current)
            window?.appearance = current.windowAppearance
            window?.backgroundColor = current.panelColor
            outline.backgroundColor = current.panelColor
            outline.stripe = NSColor.part(.text).withAlphaComponent(0.05)
            outline.enclosingScrollView?.backgroundColor = current.panelColor
            detail.textColor = .part(.secondaryText)
            outline.reloadData()
        } onChange: { [weak self] in
            Task { @MainActor in self?.followTheme() }
        }
    }

    private func build() {
        for column in Column.allCases {
            let made = NSTableColumn(identifier: NSUserInterfaceItemIdentifier(column.rawValue))
            made.title = column.title
            made.width = column.width
            made.minWidth = column == .name ? 160 : 56
            made.resizingMask = column == .name ? [.autoresizingMask, .userResizingMask] : .userResizingMask
            // Names from A, numbers from the largest.
            if column != .pid { made.sortDescriptorPrototype = NSSortDescriptor(key: column.rawValue, ascending: column == .name) }
            if column != .name { made.headerCell.alignment = .right }
            outline.addTableColumn(made)
            if column == .name { outline.outlineTableColumn = made }
        }
        // Opening a row would widen the names and push the last column out.
        outline.autoresizesOutlineColumn = false
        outline.columnAutoresizingStyle = .firstColumnOnlyAutoresizingStyle
        outline.style = .fullWidth
        outline.intercellSpacing.height = 0
        outline.rowHeight = 26
        outline.allowsMultipleSelection = true
        outline.autosaveName = "Task Manager"
        outline.autosaveTableColumns = true
        outline.dataSource = self
        outline.delegate = self
        outline.target = self
        outline.doubleAction = #selector(openClicked)
        outline.setAccessibilityLabel("Processes")
        outline.onStop = { [weak self] in self?.askToStop(force: false) ?? false }
        let menu = NSMenu()
        menu.delegate = self
        outline.menu = menu

        let scroll = NSScrollView()
        scroll.documentView = outline
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = true
        scroll.autohidesScrollers = true

        detail.isSelectable = true
        detail.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        detail.maximumNumberOfLines = 4
        detail.cell?.truncatesLastVisibleLine = true
        detail.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let actions: [(NSButton, Selector)] = [
            (revealButton, #selector(revealPicked)), (copyButton, #selector(copySessionID)),
            (stopButton, #selector(stopPicked)), (forceButton, #selector(forceStopPicked)),
        ]
        for (button, action) in actions {
            button.target = self
            button.action = action
            button.bezelStyle = .push
        }
        let buttons = NSStackView(views: [revealButton, copyButton, NSView(), stopButton, forceButton])
        let stack = NSStackView(views: [scroll, detail, buttons])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 8
        stack.edgeInsets = NSEdgeInsets(top: 0, left: 0, bottom: 12, right: 0)
        let content = NSView()
        stack.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(stack)
        window?.contentView = content
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: content.topAnchor), stack.bottomAnchor.constraint(equalTo: content.bottomAnchor),
            stack.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            scroll.widthAnchor.constraint(equalTo: stack.widthAnchor),
            detail.leadingAnchor.constraint(equalTo: stack.leadingAnchor, constant: 16),
            detail.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -32),
            buttons.leadingAnchor.constraint(equalTo: stack.leadingAnchor, constant: 16),
            buttons.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -32),
        ])
    }

    // MARK: Rows

    /// Takes what the model has now, with the same rows open and selected.
    func reload() {
        let picked = picked.map(\.key)
        var kept: [ProcessRow.Key: ProcessRow] = [:]
        func row(_ key: ProcessRow.Key, _ owner: ProcessGroup.Owner) -> ProcessRow {
            let row = known[key] ?? ProcessRow(key: key, owner: owner)
            kept[key] = row
            return row
        }
        func made(_ node: ProcessNode, _ owner: ProcessGroup.Owner) -> ProcessRow {
            let row = row(.process(node.id, owner), owner)
            row.process = node.process
            row.name = model.name(of: node.process, in: owner)
            row.kind = TaskManagerModel.kind(of: node.process, in: owner)
            row.cpu = node.process.cpu
            row.memory = node.process.memory
            row.started = node.process.id.started
            row.children = node.children.map { made($0, owner) }
            return row
        }
        rows = model.groups.map { group in
            let row = row(.group(group.id), group.id)
            row.name = model.title(of: group.id)
            row.kind = model.kind(of: group.id)
            row.icon = model.icon(of: group.id)
            row.note = model.note(on: group)
            row.details = model.details(of: group)
            row.cpu = group.cpu
            row.memory = group.memory
            row.count = group.count
            row.children = group.roots.map { made($0, group.id) }
            return row
        }
        known = kept
        folded.formIntersection(kept.keys)
        sort()
        isReloading = true
        outline.reloadData()
        for row in rows where outline.isItemExpanded(row) { openInside(row) }
        isReloading = false
        select(picked)
    }

    /// Opens what is in an open row, but for what the user folded. From the
    /// top down: the list does not open a row that is in a folded one.
    private func openInside(_ row: ProcessRow) {
        for child in row.children where !child.children.isEmpty && !folded.contains(child.key) {
            if !outline.isItemExpanded(child) { outline.expandItem(child) }
            openInside(child)
        }
    }

    private func select(_ keys: [ProcessRow.Key]) {
        let indexes = keys.compactMap { known[$0] }.map { outline.row(forItem: $0) }.filter { $0 >= 0 }
        outline.selectRowIndexes(IndexSet(indexes), byExtendingSelection: false)
        showSelection()
    }

    /// By the column picked, or else as the model has them: sessions first.
    private func sort() {
        guard let descriptor = outline.sortDescriptors.first, let column = descriptor.key.flatMap(Column.init), column != .pid
        else { return }
        func isBefore(_ a: ProcessRow, _ b: ProcessRow) -> Bool {
            func compare<T: Comparable>(_ x: T, _ y: T) -> Bool { descriptor.ascending ? x < y : x > y }
            switch column {
            case .name:
                let order = a.name.localizedStandardCompare(b.name)
                return order == (descriptor.ascending ? .orderedAscending : .orderedDescending)
            case .pid: return false
            case .cpu: return compare(a.cpu ?? 0, b.cpu ?? 0)
            case .memory: return compare(a.memory, b.memory)
            case .count: return compare(a.count ?? 0, b.count ?? 0)
            // The longest running started first.
            case .time: return compare(b.started ?? .distantFuture, a.started ?? .distantFuture)
            }
        }
        func sorted(_ rows: [ProcessRow]) -> [ProcessRow] {
            for row in rows { row.children = sorted(row.children) }
            // Those that are the same stay in their order.
            return rows.enumerated().sorted {
                isBefore($0.element, $1.element) || (!isBefore($1.element, $0.element) && $0.offset < $1.offset)
            }.map(\.element)
        }
        rows = sorted(rows)
    }

    /// What a cell says.
    static func text(_ row: ProcessRow, _ column: Column, now: Date = Date()) -> String {
        switch column {
        case .name: row.kind.isEmpty ? row.name : "\(row.kind): \(row.name)"
        case .pid: row.process.map { String($0.pid) } ?? ""
        case .cpu: row.cpu.map { ($0 / 100).formatted(.percent.precision(.fractionLength(1))) } ?? "–"
        case .memory: Int64(clamping: row.memory).formatted(.byteCount(style: .memory))
        case .count: row.count.map { $0.formatted() } ?? ""
        case .time: row.started.map { elapsed(now.timeIntervalSince($0)) } ?? ""
        }
    }

    static func elapsed(_ interval: TimeInterval) -> String {
        let seconds = Int(max(interval, 0))
        if seconds < 60 { return "\(seconds)s" }
        if seconds < 3600 { return "\(seconds / 60)m \(seconds % 60)s" }
        if seconds < 86400 { return "\(seconds / 3600)h \(seconds % 3600 / 60)m" }
        return "\(seconds / 86400)d \(seconds % 86400 / 3600)h"
    }

    // MARK: What is selected

    private var picked: [ProcessRow] { outline.selectedRowIndexes.compactMap { outline.item(atRow: $0) as? ProcessRow } }

    /// The terminal that what is selected is in, when it is all in one.
    private var pickedPane: String? {
        let panes = Set(picked.map { model.pane(of: $0.owner, $0.process) })
        return panes.count == 1 ? panes.first ?? nil : nil
    }

    private var pickedSession: String? {
        guard let first = picked.first else { return nil }
        let id = first.process?.origin?.sessionID ?? model.sessionID(of: first.owner)
        return picked.allSatisfy { ($0.process?.origin?.sessionID ?? model.sessionID(of: $0.owner)) == id } ? id : nil
    }

    /// Nil when something selected is not to be stopped from here.
    private var stoppable: [RunningProcess]? {
        let picked = picked
        guard !picked.isEmpty, picked.allSatisfy({ $0.process.map(TaskManagerModel.canStop) ?? TaskManagerModel.canStopAll($0.owner) }) else { return nil }
        var seen: Set<ProcessIdentity> = []
        return picked.flatMap(\.processes).filter { seen.insert($0.id).inserted }
    }

    private func showSelection() {
        revealButton.isEnabled = pickedPane != nil
        copyButton.isEnabled = pickedSession != nil
        stopButton.isEnabled = stoppable != nil
        forceButton.isEnabled = stoppable != nil
        let text = details()
        // Setting it again would drop what is selected in it.
        if detail.stringValue != text { detail.stringValue = text }
    }

    private func details() -> String {
        guard picked.count == 1, let row = picked.first else {
            return picked.isEmpty ? "Select a process to see its command." : "\(picked.count) selected"
        }
        var lines: [String] = []
        if let process = row.process {
            lines.append(ProcessSampler.command(of: process.id)?.joined(separator: " ") ?? process.name)
            if process.isDockerMachine {
                lines = ["The virtual machine that all of Docker’s containers run in. To see each one’s share, run: docker stats"]
            }
        } else {
            lines.append(row.details)
        }
        if let session = pickedSession { lines.append("Session ID: \(session)") }
        return lines.joined(separator: "\n")
    }

    /// A double click opens or folds a group, and goes to a process's terminal.
    @objc private func openClicked() {
        guard let row = outline.item(atRow: outline.clickedRow) as? ProcessRow else { return }
        if row.process == nil { outline.toggle(row) } else { revealPicked() }
    }

    @objc func revealPicked() { if let pickedPane { onReveal(pickedPane) } }

    @objc private func copySessionID() { if let pickedSession { copy(pickedSession) } }

    @objc private func copyProcessID() { copy(picked.compactMap(\.process).map { String($0.pid) }.joined(separator: "\n")) }

    private func copy(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    @objc private func stopPicked() { _ = askToStop(force: false) }
    @objc private func forceStopPicked() { _ = askToStop(force: true) }

    /// False when there is nothing selected that can be stopped.
    @discardableResult
    func askToStop(force: Bool) -> Bool {
        guard let processes = stoppable, let first = processes.first else { return false }
        let what = processes.count == 1 ? "“\(first.name)” (\(first.pid))" : "\(processes.count) processes"
        let names = processes.count == 1 ? "" : processes.prefix(8).map { "\($0.name) (\($0.pid))" }.joined(separator: ", ")
            + (processes.count > 8 ? " and \(processes.count - 8) more" : "") + "\n\n"
        let detail = force
            ? "It ends at once and can’t save anything." : "It is asked to end, and may take a moment or refuse."
        let button = force ? "Force Stop" : "Stop"
        // As they were when asked for: the list goes on while the question is up.
        if confirm("\(button) \(what)?", names + detail, button) {
            stop(processes.map(\.id), force)
            Task { await model.refresh() }
        }
        return true
    }
}

/// A cell whose text makes room for an icon when it has one.
private final class TaskCell: NSTableCellView {
    var start: NSLayoutConstraint!
    /// The color of its text while its row is not selected.
    var color = NSColor.labelColor { didSet { recolor() } }
    override var backgroundStyle: NSView.BackgroundStyle { didSet { recolor() } }

    private func recolor() {
        textField?.textColor = backgroundStyle == .emphasized ? .alternateSelectedControlTextColor : color
    }

    var showsIcon = false {
        didSet {
            imageView?.isHidden = !showsIcon
            start.constant = showsIcon ? TaskManagerModel.iconSize + 9 : 2
        }
    }
}

/// A row that lets the list's stripes through, but for its selection.
private final class ClearRowView: NSTableRowView {
    override func drawBackground(in dirtyRect: NSRect) {}
}

extension TaskManagerWindowController: NSOutlineViewDataSource, NSOutlineViewDelegate, NSMenuDelegate {
    func outlineView(_ outlineView: NSOutlineView, rowViewForItem item: Any) -> NSTableRowView? { ClearRowView() }

    private func children(_ item: Any?) -> [ProcessRow] { item == nil ? rows : (item as? ProcessRow)?.children ?? [] }

    func outlineView(_ outlineView: NSOutlineView, numberOfChildrenOfItem item: Any?) -> Int { children(item).count }
    func outlineView(_ outlineView: NSOutlineView, child index: Int, ofItem item: Any?) -> Any { children(item)[index] }
    func outlineView(_ outlineView: NSOutlineView, isItemExpandable item: Any) -> Bool { !children(item).isEmpty }

    func outlineView(_ outlineView: NSOutlineView, viewFor tableColumn: NSTableColumn?, item: Any) -> NSView? {
        guard let row = item as? ProcessRow, let id = tableColumn?.identifier, let column = Column(rawValue: id.rawValue)
        else { return nil }
        let cell = outlineView.makeView(withIdentifier: id, owner: nil) as? NSTableCellView ?? Self.makeCell(id, column)
        cell.textField?.stringValue = Self.text(row, column)
        (cell as? TaskCell)?.color = .part(column == .name || row.process == nil ? .text : .secondaryText)
        let size = NSFont.systemFontSize
        cell.textField?.font = column == .name
            ? .systemFont(ofSize: size, weight: row.process == nil ? .semibold : .regular)
            : .monospacedDigitSystemFont(ofSize: size, weight: .regular)
        let icon = column == .name ? row.icon : nil
        cell.imageView?.image = icon
        (cell as? TaskCell)?.showsIcon = icon != nil
        if column == .name, !row.note.isEmpty, let label = cell.textField {
            let text = NSMutableAttributedString(attributedString: label.attributedStringValue)
            text.append(NSAttributedString(string: "   " + row.note, attributes: [
                .font: NSFont.systemFont(ofSize: NSFont.smallSystemFontSize), .foregroundColor: NSColor.part(.secondaryText),
            ]))
            label.attributedStringValue = text
        }
        return cell
    }

    private static func makeCell(_ id: NSUserInterfaceItemIdentifier, _ column: Column) -> NSTableCellView {
        let cell = TaskCell()
        cell.identifier = id
        let label = NSTextField(labelWithString: "")
        label.lineBreakMode = .byTruncatingTail
        label.alignment = column == .name ? .left : .right
        label.translatesAutoresizingMaskIntoConstraints = false
        cell.addSubview(label)
        cell.textField = label
        NSLayoutConstraint.activate([
            label.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -2),
            label.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
        ])
        let picture = NSImageView()
        picture.translatesAutoresizingMaskIntoConstraints = false
        picture.setAccessibilityElement(false)
        cell.addSubview(picture)
        cell.imageView = picture
        cell.start = label.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 2)
        NSLayoutConstraint.activate([
            cell.start,
            picture.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 2),
            picture.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
            picture.widthAnchor.constraint(equalToConstant: TaskManagerModel.iconSize),
            picture.heightAnchor.constraint(equalToConstant: TaskManagerModel.iconSize),
        ])
        return cell
    }

    func outlineViewItemDidExpand(_ notification: Notification) {
        guard !isReloading, let row = notification.userInfo?["NSObject"] as? ProcessRow else { return }
        folded.remove(row.key)
        openInside(row)
    }

    func outlineViewItemDidCollapse(_ notification: Notification) {
        guard !isReloading, let row = notification.userInfo?["NSObject"] as? ProcessRow, row.process != nil else { return }
        folded.insert(row.key)
    }

    func outlineViewSelectionDidChange(_ notification: Notification) { showSelection() }
    func outlineView(_ outlineView: NSOutlineView, sortDescriptorsDidChange oldDescriptors: [NSSortDescriptor]) { reload() }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        menu.autoenablesItems = false
        let clicked = outline.clickedRow
        // On a row that is not selected, the menu is about that one.
        if clicked >= 0, !outline.selectedRowIndexes.contains(clicked) {
            outline.selectRowIndexes([clicked], byExtendingSelection: false)
        }
        guard !picked.isEmpty else { return }
        func add(_ title: String, _ action: Selector, _ isEnabled: Bool) {
            let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
            item.target = self
            item.isEnabled = isEnabled
            menu.addItem(item)
        }
        add("Go to Terminal", #selector(revealPicked), pickedPane != nil)
        menu.addItem(.separator())
        add("Copy Process ID", #selector(copyProcessID), picked.contains { $0.process != nil })
        add("Copy Session ID", #selector(copySessionID), pickedSession != nil)
        menu.addItem(.separator())
        add("Stop…", #selector(stopPicked), stoppable != nil)
        add("Force Stop…", #selector(forceStopPicked), stoppable != nil)
    }
}
