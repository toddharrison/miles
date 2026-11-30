import AppKit
import MilesCore
import SwiftUI

/// The thumbnail grid. AppKit-backed (NSCollectionView) because it must stay smooth with very large
/// result sets (ADR 0013). Items are created lazily; thumbnails load from the library's cache on
/// demand, and a file without one shows a kind icon. Badges say a file is not downloaded, has duplicates, or has
/// suggestions waiting (UI-17).
struct ThumbnailGrid: NSViewRepresentable {
    /// One entry of the context menu. A nil action is a separator.
    struct MenuEntry {
        var title: String
        var action: (() -> Void)?
        static var separator: MenuEntry { MenuEntry(title: "", action: nil) }
    }

    static let renderer = StandardThumbnailRenderer()

    var files: [IndexedFile]
    var generation: Int
    /// The thumbnail's side in points, 64 to 256 (thumbnails are made at 256, ADR 0016).
    var cellSize: CGFloat = 138
    var duplicateIDs: Set<Int64> = []
    var suggestionIDs: Set<Int64> = []
    /// The context menu, for the selection (UI-14: actions on the selection live here and in the menu bar).
    var menu: [MenuEntry] = []
    var thumbnailPath: (Int64) -> String
    /// Makes a missing thumbnail when its cell appears. True if one exists afterwards.
    var ensureThumbnail: (Int64) async -> Bool
    /// File ids selected in the grid. The grid reports the user's changes and shows what the model holds.
    var selection: Set<Int64>
    var onSelect: (Set<Int64>) -> Void
    var onOpen: (IndexedFile) -> Void
    var onOpenSelection: () -> Void
    var onReveal: () -> Void
    var onTrash: () -> Void
    var onQuickLook: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSScrollView {
        let layout = NSCollectionViewFlowLayout()
        layout.itemSize = Self.itemSize(cellSize)
        layout.minimumInteritemSpacing = 10
        layout.minimumLineSpacing = 10
        layout.sectionInset = NSEdgeInsets(top: 12, left: 12, bottom: 12, right: 12)

        let collection = OpenableCollectionView()
        collection.collectionViewLayout = layout
        collection.isSelectable = true
        collection.allowsMultipleSelection = true
        collection.backgroundColors = [.clear]
        collection.dataSource = context.coordinator
        collection.delegate = context.coordinator
        collection.register(GridItem.self, forItemWithIdentifier: GridItem.identifier)
        let coordinator = context.coordinator
        collection.onOpen = { [weak coordinator] index in coordinator?.open(index) }
        collection.onSelectionChanged = { [weak coordinator] in coordinator?.reportSelection() }
        collection.onOpenSelection = { [weak coordinator] in coordinator?.onOpenSelection() }
        collection.onTrash = { [weak coordinator] in coordinator?.onTrash() }
        collection.onQuickLook = { [weak coordinator] in coordinator?.onQuickLook() }
        collection.menu = coordinator.makeMenu(menu)
        coordinator.collection = collection

        let scroll = NSScrollView()
        scroll.documentView = collection
        scroll.hasVerticalScroller = true
        scroll.drawsBackground = false
        return scroll
    }

    static func itemSize(_ side: CGFloat) -> NSSize { NSSize(width: side + 12, height: side + 38) }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        let c = context.coordinator
        if c.cellSize != cellSize, let layout = c.collection?.collectionViewLayout as? NSCollectionViewFlowLayout {
            c.cellSize = cellSize
            layout.itemSize = Self.itemSize(cellSize)
        }
        c.collection?.menu = c.makeMenu(menu)
        if c.duplicateIDs != duplicateIDs || c.suggestionIDs != suggestionIDs {
            c.duplicateIDs = duplicateIDs
            c.suggestionIDs = suggestionIDs
            for case let cell as GridItem in c.collection?.visibleItems() ?? [] { c.applyBadges(cell) }
        }
        c.thumbnailPath = thumbnailPath
        c.ensureThumbnail = ensureThumbnail
        c.onOpen = onOpen
        c.onSelect = onSelect
        c.onOpenSelection = onOpenSelection
        c.onReveal = onReveal
        c.onTrash = onTrash
        c.onQuickLook = onQuickLook
        let changed = c.files != files
        let regenerated = c.generation != generation
        c.files = files
        if regenerated { c.generation = generation; c.images.removeAllObjects() }
        if changed || regenerated { c.collection?.reloadData() }
        // reloadData drops the selection, so put the model's back whenever the items or the selection changed.
        if changed || regenerated || c.selection != selection {
            c.selection = selection
            c.collection?.selectionIndexPaths = Set(files.indices.filter { selection.contains(files[$0].id) }.map { IndexPath(item: $0, section: 0) })
        }
    }

    @MainActor
    final class Coordinator: NSObject, NSCollectionViewDataSource, NSCollectionViewDelegate {
        var files: [IndexedFile] = []
        var selection: Set<Int64> = []
        var onSelect: (Set<Int64>) -> Void = { _ in }
        var onOpenSelection: () -> Void = {}
        var onReveal: () -> Void = {}
        var onTrash: () -> Void = {}
        var onQuickLook: () -> Void = {}
        var generation = 0
        var thumbnailPath: (Int64) -> String = { _ in "" }
        var ensureThumbnail: (Int64) async -> Bool = { _ in false }
        var onOpen: (IndexedFile) -> Void = { _ in }
        weak var collection: NSCollectionView?
        let images = NSCache<NSNumber, NSImage>()
        var cellSize: CGFloat = 138
        var duplicateIDs: Set<Int64> = []
        var suggestionIDs: Set<Int64> = []
        private var menuActions: [() -> Void] = []

        func makeMenu(_ entries: [ThumbnailGrid.MenuEntry]) -> NSMenu {
            let menu = NSMenu()
            menuActions = []
            for entry in entries {
                guard let action = entry.action else { menu.addItem(.separator()); continue }
                let item = NSMenuItem(title: entry.title, action: #selector(menuItemChosen(_:)), keyEquivalent: "")
                item.target = self
                item.tag = menuActions.count
                menuActions.append(action)
                menu.addItem(item)
            }
            return menu
        }

        @objc func menuItemChosen(_ item: NSMenuItem) {
            if menuActions.indices.contains(item.tag) { menuActions[item.tag]() }
        }

        func applyBadges(_ cell: GridItem) {
            cell.setBadges(duplicates: duplicateIDs.contains(cell.fileID), suggestions: suggestionIDs.contains(cell.fileID))
        }

        func collectionView(_ collectionView: NSCollectionView, numberOfItemsInSection section: Int) -> Int { files.count }

        func collectionView(_ collectionView: NSCollectionView, itemForRepresentedObjectAt indexPath: IndexPath) -> NSCollectionViewItem {
            let item = collectionView.makeItem(withIdentifier: GridItem.identifier, for: indexPath)
            guard let cell = item as? GridItem, indexPath.item < files.count else { return item }
            cell.configure(files[indexPath.item], path: thumbnailPath(files[indexPath.item].id), cache: images, ensure: ensureThumbnail)
            applyBadges(cell)
            return cell
        }

        func open(_ index: Int) {
            guard index < files.count else { return }
            onOpen(files[index])
        }

        func collectionView(_ collectionView: NSCollectionView, didSelectItemsAt indexPaths: Set<IndexPath>) { reportSelection() }
        func collectionView(_ collectionView: NSCollectionView, didDeselectItemsAt indexPaths: Set<IndexPath>) { reportSelection() }

        func reportSelection() {
            guard let collection else { return }
            let ids = Set(collection.selectionIndexPaths.compactMap { $0.item < files.count ? files[$0.item].id : nil })
            selection = ids
            onSelect(ids)
        }

    }
}

/// Adds what NSCollectionView lacks: double-click to open, Return to open, Space for Quick Look, and a context
/// menu that acts on the item under the pointer. Arrow keys and Command-A come from NSCollectionView itself.
final class OpenableCollectionView: NSCollectionView {
    var onOpen: ((Int) -> Void)?
    var onSelectionChanged: (() -> Void)?
    var onOpenSelection: (() -> Void)?
    var onQuickLook: (() -> Void)?
    var onTrash: (() -> Void)?

    override func keyDown(with event: NSEvent) {
        switch event.keyCode {
        case 49: onQuickLook?()
        case 36, 76: onOpenSelection?()
        case 51, 117: onTrash?()  // Delete, Forward Delete: a small trash happens at once with Undo, a larger one is previewed (ADR 0023)
        default: super.keyDown(with: event)
        }
    }

    override func selectAll(_ sender: Any?) {
        super.selectAll(sender)
        onSelectionChanged?()
    }

    override func deselectAll(_ sender: Any?) {
        super.deselectAll(sender)
        onSelectionChanged?()
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        guard let path = indexPathForItem(at: convert(event.locationInWindow, from: nil)) else { return nil }
        if !selectionIndexPaths.contains(path) {
            selectionIndexPaths = [path]
            onSelectionChanged?()
        }
        return super.menu(for: event)
    }

    override func mouseDown(with event: NSEvent) {
        super.mouseDown(with: event)
        guard event.clickCount == 2, let path = indexPathForItem(at: convert(event.locationInWindow, from: nil)) else { return }
        onOpen?(path.item)
    }
}

final class GridItem: NSCollectionViewItem {
    static let identifier = NSUserInterfaceItemIdentifier("GridItem")

    private let picture = NSImageView()
    private let badge = NSImageView()
    private let duplicateBadge = NSImageView()
    private let suggestionBadge = NSImageView()
    private let label = NSTextField(labelWithString: "")
    private(set) var fileID: Int64 = -1
    private var loadTask: Task<Void, Never>?

    override func loadView() {
        let box = NSView(frame: NSRect(x: 0, y: 0, width: 150, height: 176))
        box.wantsLayer = true
        box.layer?.cornerRadius = 8

        picture.imageScaling = .scaleProportionallyUpOrDown
        picture.translatesAutoresizingMaskIntoConstraints = false
        badge.image = NSImage(systemSymbolName: "icloud.fill", accessibilityDescription: "Not downloaded")
        badge.contentTintColor = .systemBlue
        badge.translatesAutoresizingMaskIntoConstraints = false
        badge.toolTip = "Not downloaded from iCloud"
        duplicateBadge.image = NSImage(systemSymbolName: "square.on.square.fill", accessibilityDescription: "Has duplicates")
        duplicateBadge.contentTintColor = .systemOrange
        duplicateBadge.toolTip = "Has exact or similar copies; see Duplicates"
        suggestionBadge.image = NSImage(systemSymbolName: "sparkles", accessibilityDescription: "Has suggestions")
        suggestionBadge.contentTintColor = .systemPurple
        suggestionBadge.toolTip = "Has suggested tags waiting for review"
        let badges = NSStackView(views: [duplicateBadge, suggestionBadge])
        badges.orientation = .horizontal
        badges.spacing = 2
        badges.translatesAutoresizingMaskIntoConstraints = false
        for view in [duplicateBadge, suggestionBadge] {
            view.widthAnchor.constraint(equalToConstant: 18).isActive = true
            view.heightAnchor.constraint(equalToConstant: 18).isActive = true
            view.isHidden = true
        }
        label.lineBreakMode = .byTruncatingMiddle
        label.alignment = .center
        label.font = .systemFont(ofSize: 11)
        label.translatesAutoresizingMaskIntoConstraints = false
        for view in [picture, badge, badges, label] { box.addSubview(view) }

        // The picture takes whatever the cell size leaves above the one-line name, so the size slider scales it.
        NSLayoutConstraint.activate([
            picture.topAnchor.constraint(equalTo: box.topAnchor, constant: 6),
            picture.leadingAnchor.constraint(equalTo: box.leadingAnchor, constant: 6),
            picture.trailingAnchor.constraint(equalTo: box.trailingAnchor, constant: -6),
            picture.bottomAnchor.constraint(equalTo: label.topAnchor, constant: -4),
            label.bottomAnchor.constraint(equalTo: box.bottomAnchor, constant: -6),
            badges.leadingAnchor.constraint(equalTo: picture.leadingAnchor),
            badges.bottomAnchor.constraint(equalTo: picture.bottomAnchor),
            badge.trailingAnchor.constraint(equalTo: picture.trailingAnchor),
            badge.bottomAnchor.constraint(equalTo: picture.bottomAnchor),
            badge.widthAnchor.constraint(equalToConstant: 20),
            badge.heightAnchor.constraint(equalToConstant: 20),
            label.leadingAnchor.constraint(equalTo: box.leadingAnchor, constant: 6),
            label.trailingAnchor.constraint(equalTo: box.trailingAnchor, constant: -6),
        ])
        view = box
    }

    override var isSelected: Bool {
        didSet { view.layer?.backgroundColor = isSelected ? NSColor.selectedContentBackgroundColor.withAlphaComponent(0.35).cgColor : nil }
    }

    func configure(_ file: IndexedFile, path: String, cache: NSCache<NSNumber, NSImage>, ensure: @escaping (Int64) async -> Bool) {
        fileID = file.id
        label.stringValue = (file.relativePath as NSString).lastPathComponent
        let notOnDisk = file.icloudStatus == "dataless"
        badge.isHidden = !notOnDisk
        // Placeholder first, so scrolling never waits on the disk.
        showPlaceholder(kind: file.kind, dimmed: notOnDisk)
        if let cached = cache.object(forKey: NSNumber(value: file.id)) {
            show(cached)
            return
        }
        let id = file.id
        // Images, video and documents get thumbnails (VIEW-3); other kinds keep their icon.
        let canRender = !notOnDisk && ThumbnailGrid.renderer.canRender(kind: file.kind)
        loadTask?.cancel()
        loadTask = Task { [weak self] in
            func read() async -> Data? { await Task.detached(priority: .utility) { try? Data(contentsOf: URL(fileURLWithPath: path)) }.value }
            var data = await read()
            // No cached thumbnail yet: make it now, for this cell, instead of waiting for a pass over everything.
            if data == nil, canRender, await ensure(id) { data = await read() }
            guard let data, let image = NSImage(data: data), let self, self.fileID == id else { return }
            cache.setObject(image, forKey: NSNumber(value: id))
            self.show(image)
        }
    }

    func setBadges(duplicates: Bool, suggestions: Bool) {
        duplicateBadge.isHidden = !duplicates
        suggestionBadge.isHidden = !suggestions
    }

    private func show(_ image: NSImage) {
        picture.image = image
        picture.contentTintColor = nil
        picture.alphaValue = 1
    }

    private func showPlaceholder(kind: String?, dimmed: Bool) {
        let symbol = switch kind {
        case "image": "photo"
        case "video": "film"
        case "audio": "waveform"
        case "document": "doc.richtext"
        case "text": "doc.text"
        case "archive": "archivebox"
        default: "doc"
        }
        picture.image = NSImage(systemSymbolName: symbol, accessibilityDescription: kind)?
            .withSymbolConfiguration(.init(pointSize: 44, weight: .light))
        picture.contentTintColor = .secondaryLabelColor
        picture.alphaValue = dimmed ? 0.5 : 0.8
    }

    override func prepareForReuse() {
        super.prepareForReuse()
        // Scrolled out of view: drop the pending thumbnail request.
        loadTask?.cancel()
        loadTask = nil
        fileID = -1
    }
}
