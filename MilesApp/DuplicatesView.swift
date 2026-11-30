import AppKit
import ImageIO
import MilesCore
import Observation
import SwiftUI

/// Duplicate groups and the decisions made about them in this session (UI-6). Going through groups only records
/// decisions; nothing on disk changes until the user applies them all in one previewed batch. Decisions are not
/// kept between launches. Miles never picks an action or a copy (ADR 0007); its keep suggestion is only a hint.
@MainActor @Observable
final class DuplicatesModel {
    let library: Library
    let fileSystem: FileSystem
    private(set) var groups: [DuplicateGroup] = []
    private(set) var loading = false
    private(set) var hashingWaiting = 0
    var includeReviewed = false { didSet { if oldValue != includeReviewed { load() } } }
    var errorMessage: String?
    /// The batch preview. Nothing is applied until the user confirms it.
    var preview: ChangePreview?

    /// Decisions by group, and the order they were made in (for taking the last one back).
    private(set) var decisions: [Int64: DuplicateDecision] = [:]
    private var order: [Int64] = []
    /// What happens to extra exact copies. No default: the user chooses (ADR 0007).
    var exactAction: ResolutionAction?
    /// On by default, so no copy's tags are lost without the user turning it off (UI-12, ADR 0008).
    var mergeTags = true
    /// The sheet's undo manager: ⌘Z takes back the last decision while the duplicates view is open.
    weak var undoManager: UndoManager?

    init(library: Library, fileSystem: FileSystem) {
        self.library = library
        self.fileSystem = fileSystem
    }

    var exactGroups: [DuplicateGroup] { groups.filter { $0.kind == .exact } }
    /// Similar groups, largest waste first like the exact ones.
    var nearGroups: [DuplicateGroup] { groups.filter { $0.kind == .near } }
    var folderPairs: [DuplicateFolderPair] { Library.folderPairs(in: exactGroups) }

    /// Groups, files and space to reclaim, for a list's header (UI-7).
    static func totals(_ list: [DuplicateGroup]) -> String {
        let files = list.reduce(0) { $0 + $1.members.count }
        let bytes = list.reduce(Int64(0)) { $0 + $1.extraBytes }
        return "\(ChangePreview.count(list.count, "group", "groups")) · \(ChangePreview.count(files, "file", "files")) · \(ChangePreview.megabytes(bytes)) to reclaim"
    }

    /// Rebuilds the groups from what is hashed so far, then lists them. Decisions for groups that are gone are dropped.
    func load() {
        loading = true
        let library = library
        let reviewed = includeReviewed
        Task {
            let result = await Task.detached { () -> Result<([DuplicateGroup], Int), Error> in
                Result {
                    try library.refreshDuplicateGroups()
                    _ = try library.refreshNearDuplicateGroups()
                    let waiting = (try library.waitingJobCountsByKind()).filter { $0.key == .hashPartial || $0.key == .hashFull || $0.key == .fingerprint }
                        .values.reduce(0, +)
                    return (try library.duplicateGroups(includeReviewed: reviewed), waiting)
                }
            }.value
            loading = false
            switch result {
            case .success(let (found, waiting)):
                groups = found
                hashingWaiting = waiting
                let live = Set(found.map(\.id))
                decisions = decisions.filter { live.contains($0.key) }
                order.removeAll { !live.contains($0) }
            case .failure(let error): errorMessage = error.localizedDescription
            }
        }
    }

    /// Queues the hashing and fingerprint jobs that find duplicates. The app's background queue runs them.
    func scan() {
        let library = library
        Task {
            let error = await Task.detached { () -> String? in
                do { _ = try library.enqueueHashingJobs() + library.enqueueFingerprintJobs(); return nil }
                catch { return error.localizedDescription }
            }.value
            errorMessage = error
            load()
        }
    }

    func keepSuggestion(for group: DuplicateGroup) -> KeepSuggestion? { library.suggestKeep(in: group) }

    // MARK: Decisions

    /// Records a decision. Nothing on disk changes. ⌘Z takes it back.
    func decide(_ group: DuplicateGroup, _ choice: DuplicateDecision.Choice) {
        set(DuplicateDecision(groupID: group.id, choice: choice, mergeTags: mergeTags), for: group.id)
    }

    /// Records the same choice for many groups at once, as one step to take back (UI-9).
    func decideAll(_ new: [DuplicateDecision]) {
        let before = new.map { ($0.groupID, decisions[$0.groupID]) }
        for decision in new { store(decision, for: decision.groupID) }
        undoManager?.registerUndo(withTarget: self) { model in
            MainActor.assumeIsolated { for (id, old) in before { model.set(old, for: id, registering: false) } }
        }
        undoManager?.setActionName("Decisions")
    }

    func undecide(_ group: DuplicateGroup) { set(nil, for: group.id) }

    /// Takes back the most recent decision, for the Take Back button.
    func takeBackLast() -> Int64? {
        guard let last = order.last else { return nil }
        set(nil, for: last)
        return last
    }

    private func set(_ decision: DuplicateDecision?, for groupID: Int64, registering: Bool = true) {
        let old = decisions[groupID]
        guard old != decision else { return }
        store(decision, for: groupID)
        guard registering else { return }
        // Setting the old value back is idempotent, so a decision taken back by the button and then by ⌘Z is harmless.
        undoManager?.registerUndo(withTarget: self) { model in MainActor.assumeIsolated { model.set(old, for: groupID) } }
        undoManager?.setActionName("Decision")
    }

    private func store(_ decision: DuplicateDecision?, for groupID: Int64) {
        decisions[groupID] = decision
        order.removeAll { $0 == groupID }
        if decision != nil { order.append(groupID) }
    }

    var pendingCount: Int { decisions.count }

    /// Plans every decision and shows the one preview for them (UI-6).
    func reviewDecisions() {
        let library = library, fs = fileSystem
        let list = order.compactMap { decisions[$0] }
        guard !list.isEmpty else { return }
        Task {
            let result = await Task.detached { () -> Result<ChangePreview, Error> in
                Result { ChangePreview(decisions: try library.planDuplicateDecisions(list, fileSystem: fs), library: library, fileSystem: fs) }
            }.value
            switch result {
            case .success(let p): preview = p
            case .failure(let error): errorMessage = error.localizedDescription
            }
        }
    }

    /// The preview closed. Applied decisions are done; cancelled ones stay for the user to change or apply.
    func previewClosed(applied: Bool) {
        preview = nil
        if applied {
            decisions = [:]
            order = []
            undoManager?.removeAllActions(withTarget: self)
        }
        load()
    }

    func discardDecisions() {
        decisions = [:]
        order = []
        undoManager?.removeAllActions(withTarget: self)
    }

    /// A short description of a decision, for the group lists.
    func label(for group: DuplicateGroup) -> String? {
        guard let decision = decisions[group.id] else { return nil }
        switch decision.choice {
        case .keepAll: return group.kind == .exact ? "Keep all" : "Not duplicates"
        case .keep(let id, let action):
            let n = (group.members.firstIndex { $0.id == id } ?? 0) + 1
            return "Keep #\(n)" + (action == .clone ? ", clone the rest" : ", trash the rest")
        }
    }
}

struct DuplicatesView: View {
    @Bindable var model: AppModel
    @State private var dups: DuplicatesModel
    @Environment(\.undoManager) private var undoManager
    @State private var tab = Tab.exact
    @State private var exactSelection: ExactItem?
    @State private var nearIndex = 0
    @State private var confirmingClose = false
    let onClose: () -> Void

    enum Tab: Hashable { case exact, similar }
    enum ExactItem: Hashable { case pair(String), group(Int64) }

    init(model: AppModel, library: Library, onClose: @escaping () -> Void) {
        self.model = model
        self.onClose = onClose
        _dups = State(initialValue: DuplicatesModel(library: library, fileSystem: model.fileSystem))
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            switch tab {
            case .exact: ExactCopiesPane(model: model, dups: dups, selection: $exactSelection)
            case .similar: SimilarImagesPane(model: model, dups: dups, index: $nearIndex)
            }
        }
        .frame(minWidth: 960, minHeight: 600)
        .onAppear { dups.undoManager = undoManager; dups.load() }
        .onChange(of: undoManager) { _, manager in dups.undoManager = manager }
        .sheet(item: $dups.preview) { preview in
            ChangePreviewSheet(preview: preview) { result in
                dups.previewClosed(applied: result != nil)
                model.finished(result)
            }
        }
        .confirmationDialog("You have \(ChangePreview.count(dups.pendingCount, "decision", "decisions")) not applied",
                            isPresented: $confirmingClose, titleVisibility: .visible) {
            Button("Review and Apply…") { dups.reviewDecisions() }
            Button("Discard Them", role: .destructive) { dups.discardDecisions(); onClose() }
            Button("Keep Deciding", role: .cancel) {}
        } message: {
            Text("Decisions are only kept while this view is open. Nothing has changed on disk yet.")
        }
        .alert("Something went wrong", isPresented: Binding(get: { dups.errorMessage != nil }, set: { if !$0 { dups.errorMessage = nil } })) {
            Button("OK") { dups.errorMessage = nil }
        } message: { Text(dups.errorMessage ?? "") }
    }

    private var header: some View {
        HStack(spacing: 12) {
            Picker("", selection: $tab) {
                Text("Exact Copies (\(dups.exactGroups.count.formatted()))").tag(Tab.exact)
                Text("Similar Images (\(dups.nearGroups.count.formatted()))").tag(Tab.similar)
            }
            .pickerStyle(.segmented).labelsHidden().fixedSize()
            Text(DuplicatesModel.totals(tab == .exact ? dups.exactGroups : dups.nearGroups))
                .font(.callout).foregroundStyle(.secondary)
            if dups.loading { ProgressView().controlSize(.small) }
            if dups.hashingWaiting > 0 {
                Text("\(dups.hashingWaiting.formatted()) files still being checked").font(.callout).foregroundStyle(.secondary)
            }
            Spacer()
            Toggle("Show reviewed", isOn: $dups.includeReviewed)
            Button("Check for Duplicates") { dups.scan() }
                .help("Hash files and fingerprint images in the background to find exact and similar copies")
            Button(dups.pendingCount == 0 ? "Apply Decisions…" : "Apply \(ChangePreview.count(dups.pendingCount, "Decision", "Decisions"))…") { dups.reviewDecisions() }
                .buttonStyle(.borderedProminent)
                .disabled(dups.pendingCount == 0)
                .help("See everything your decisions would do in one preview, then apply them as one batch you can undo")
            Button("Done") { if dups.pendingCount > 0 { confirmingClose = true } else { onClose() } }
                .keyboardShortcut(.cancelAction)
        }
        .padding(12)
    }
}

// MARK: Exact copies (UI-8, UI-9)

/// Exact copies are identical, so they are decided by where they are, not by looking: a short table of the copies,
/// and the keys 1 to 9 to keep one. Copies that come as whole folders are decided by folder.
private struct ExactCopiesPane: View {
    let model: AppModel
    @Bindable var dups: DuplicatesModel
    @Binding var selection: DuplicatesView.ExactItem?
    @FocusState private var listFocused: Bool

    private var groups: [DuplicateGroup] { dups.exactGroups }
    private var pairs: [DuplicateFolderPair] { dups.folderPairs }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                Picker("Extra copies:", selection: $dups.exactAction) {
                    Text("Choose…").tag(ResolutionAction?.none)
                    Text("Move to the Trash").tag(ResolutionAction?.some(.trash))
                    Text("Replace with clones").tag(ResolutionAction?.some(.clone))
                }
                .fixedSize()
                .help("What happens to the copies you do not keep. Miles never picks this for you")
                Toggle("Merge tags into the kept copy", isOn: $dups.mergeTags)
                    .help("The kept copy gains the accepted tags of the copies that go, so none are lost")
                Spacer()
                Text(dups.exactAction == nil ? "Choose what happens to extra copies, then press 1–9 to keep a copy, 0 to keep all."
                                             : "1–9 keep that copy · 0 keep all · ⌘Z take back")
                    .font(.callout).foregroundStyle(.secondary)
            }
            .padding(.horizontal, 12).padding(.vertical, 8)
            Divider()
            HSplitView {
                list.frame(minWidth: 280, idealWidth: 320, maxWidth: 420)
                detail.frame(minWidth: 460)
            }
        }
        .onAppear { if selection == nil { selection = groups.first.map { .group($0.id) } } }
    }

    private var list: some View {
        List(selection: $selection) {
            if !pairs.isEmpty {
                Section("Folders") {
                    ForEach(pairs) { pair in
                        VStack(alignment: .leading, spacing: 2) {
                            Text("\(folderName(pair.first)) and \(folderName(pair.second))").lineLimit(2)
                            Text("\(ChangePreview.count(pair.groupIDs.count, "identical file", "identical files")) · \(ChangePreview.megabytes(pair.bytes))")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        .tag(DuplicatesView.ExactItem.pair(pair.id))
                    }
                }
            }
            Section("Groups, most space first") {
                ForEach(groups) { group in
                    HStack(spacing: 8) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text((group.members.first?.relativePath as NSString?)?.lastPathComponent ?? "Group").lineLimit(1)
                            Text("\(group.members.count) copies · \(ChangePreview.megabytes(group.extraBytes)) extra" + (group.status == .reviewed ? " · reviewed" : ""))
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        if let label = dups.label(for: group) {
                            Text(label).font(.caption).padding(.horizontal, 6).padding(.vertical, 1)
                                .background(Color.accentColor.opacity(0.18), in: Capsule())
                        }
                    }
                    .tag(DuplicatesView.ExactItem.group(group.id))
                }
            }
        }
        .focused($listFocused)
        .onAppear { listFocused = true }
        .onKeyPress(phases: .down) { press in
            guard case .group(let id) = selection, let group = groups.first(where: { $0.id == id }),
                  let digit = Int(press.characters), press.modifiers.isEmpty else { return .ignored }
            if digit == 0 { decide(group, .keepAll); return .handled }
            guard group.members.indices.contains(digit - 1) else { return .ignored }
            keep(group.members[digit - 1], in: group)
            return .handled
        }
        .overlay {
            if groups.isEmpty && !dups.loading {
                ContentUnavailableView("No exact copies", systemImage: "checkmark.circle",
                                       description: Text("Press Check for Duplicates. Files are hashed in the background, so groups appear as that finishes."))
            }
        }
    }

    @ViewBuilder private var detail: some View {
        switch selection {
        case .pair(let id): if let pair = pairs.first(where: { $0.id == id }) { pairDetail(pair) }
        case .group(let id): if let group = groups.first(where: { $0.id == id }) { groupDetail(group) }
        case nil:
            ContentUnavailableView("Select a group", systemImage: "doc.on.doc",
                                   description: Text("Mark the copy to keep. Nothing changes until you apply your decisions."))
        }
    }

    private func groupDetail(_ group: DuplicateGroup) -> some View {
        let decision = dups.decisions[group.id]
        let suggested = dups.keepSuggestion(for: group)?.fileID
        return VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 4) {
                Text("\(group.members.count) identical copies of \(ChangePreview.megabytes(group.members.first?.size ?? 0))").font(.headline)
                Text("They are byte for byte the same, so the question is which location to keep.").font(.callout).foregroundStyle(.secondary)
            }
            .padding(12)
            Divider()
            List {
                ForEach(Array(group.members.enumerated()), id: \.element.id) { index, member in
                    let keeping = decision?.keptFileID == member.id
                    HStack(spacing: 10) {
                        Text("\(index + 1)").font(.body.monospacedDigit()).frame(width: 18)
                            .foregroundStyle(keeping ? Color.accentColor : .secondary)
                        Image(systemName: keeping ? "checkmark.circle.fill" : decision?.keptFileID != nil ? "trash" : "circle")
                            .foregroundStyle(keeping ? Color.accentColor : .secondary)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(folderName(Library.folder(of: member))).lineLimit(1).truncationMode(.middle)
                            Text((member.relativePath as NSString).lastPathComponent).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                        }
                        Spacer()
                        VStack(alignment: .trailing, spacing: 2) {
                            Text(member.modified.formatted(date: .abbreviated, time: .shortened)).font(.caption)
                            Text(ChangePreview.count(member.tagCount, "tag", "tags") + (member.icloudStatus == "local" ? "" : " · not downloaded"))
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        if suggested == member.id {
                            Text("Suggested").font(.caption2).foregroundStyle(.secondary)
                                .help("Most tags, then shortest path, then oldest. Only a hint: the choice is yours")
                        }
                    }
                    .contentShape(Rectangle())
                    .onTapGesture { keep(member, in: group) }
                    .contextMenu {
                        Button("Keep This Copy") { keep(member, in: group) }
                        Button("Quick Look") { quickLook(member) }
                        Button("Reveal in Finder") { reveal(member) }
                    }
                }
            }
            Divider()
            HStack {
                Button("Keep All (0)") { decide(group, .keepAll) }
                    .help("Leave every copy as it is and mark the group reviewed")
                if decision != nil { Button("Undecide") { dups.undecide(group) } }
                Spacer()
                if decision != nil { Text(dups.label(for: group) ?? "").foregroundStyle(.secondary) }
                else if dups.exactAction == nil { Text("Choose what happens to extra copies first.").foregroundStyle(.secondary) }
            }
            .padding(12)
        }
    }

    private func pairDetail(_ pair: DuplicateFolderPair) -> some View {
        let decided = pair.groupIDs.filter { dups.decisions[$0] != nil }.count
        return VStack(alignment: .leading, spacing: 16) {
            Text("\(folderName(pair.first)) and \(folderName(pair.second)) share \(ChangePreview.count(pair.groupIDs.count, "identical file", "identical files")), \(ChangePreview.megabytes(pair.bytes))")
                .font(.headline)
            Text("Choose the folder whose copies you keep. The other folder's copies of these files are handled as you chose above; files only in one folder are not touched.")
                .foregroundStyle(.secondary)
            HStack {
                ForEach([pair.first, pair.second], id: \.self) { side in
                    Button("Keep \(folderName(side))") {
                        guard let action = dups.exactAction else { dups.errorMessage = "Choose what happens to extra copies first."; return }
                        dups.decideAll(pair.decisions(keeping: side, action: action, mergeTags: dups.mergeTags, groups: groups))
                    }
                    .disabled(dups.exactAction == nil)
                }
            }
            if decided > 0 { Text("\(decided.formatted()) of these groups have a decision.").font(.callout).foregroundStyle(.secondary) }
            Spacer()
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func keep(_ member: DuplicateMember, in group: DuplicateGroup) {
        guard let action = dups.exactAction else { dups.errorMessage = "Choose what happens to extra copies (Move to the Trash or Replace with clones) first."; return }
        decide(group, .keep(member.id, action))
    }

    /// Records the decision and moves to the next group without one, so each decision is one key (UI-6).
    private func decide(_ group: DuplicateGroup, _ choice: DuplicateDecision.Choice) {
        dups.decide(group, choice)
        guard let i = groups.firstIndex(where: { $0.id == group.id }) else { return }
        if let next = (groups[(i + 1)...] + groups[..<i]).first(where: { dups.decisions[$0.id] == nil }) { selection = .group(next.id) }
    }

    private func folderName(_ ref: FolderRef) -> String {
        let root = model.roots.first { $0.id == ref.rootID }
            .flatMap { $0.location.resolve(fileSystem: model.fileSystem) }.map { ($0 as NSString).lastPathComponent } ?? "Folder"
        return ref.path.isEmpty ? root : "\(root)/\(ref.path)"
    }

    private func quickLook(_ member: DuplicateMember) {
        guard member.icloudStatus == "local", let file = try? dups.library.file(id: member.id) else { return }
        Task { if let url = await model.localURL(for: file) { model.quickLook.show([url]) } }
    }

    private func reveal(_ member: DuplicateMember) {
        guard let file = try? dups.library.file(id: member.id) else { return }
        Task { if let url = await model.localURL(for: file) { NSWorkspace.shared.activateFileViewerSelecting([url]) } }
    }
}

// MARK: Similar images (UI-10, UI-11)

/// Similar images side by side at full size, zoom and pan locked together, with what differs. Keys: ← keep left,
/// → keep right, ↓ keep both (not duplicates), ↑ back one group, Space flips between them in place, ⌘Z takes back.
private struct SimilarImagesPane: View {
    let model: AppModel
    @Bindable var dups: DuplicatesModel
    @Binding var index: Int
    @State private var leftIndex = 0
    @State private var rightIndex = 1
    /// Nil: side by side. Otherwise the one side shown in place, which Space flips.
    @State private var flipped: Side?
    @State private var zoom: CGFloat = 1
    @State private var pan: CGSize = .zero
    @GestureState private var liveZoom: CGFloat = 1
    @GestureState private var livePan: CGSize = .zero
    @State private var images: [Int64: ComparedImage] = [:]
    @FocusState private var focused: Bool

    enum Side { case left, right }

    private var groups: [DuplicateGroup] { dups.nearGroups }
    private var group: DuplicateGroup? { groups.indices.contains(index) ? groups[index] : nil }

    var body: some View {
        if let group, group.members.count >= 2 {
            compare(group)
                .focusable().focusEffectDisabled().focused($focused)
                .onAppear { focused = true; pick(group) }
                .onChange(of: group.id) { _, _ in pick(group) }
                .onKeyPress(phases: .down) { press in handle(press, group) }
        } else {
            ContentUnavailableView("No similar images", systemImage: "photo.on.rectangle.angled",
                                   description: Text("Images that look alike appear here once they are fingerprinted. Press Check for Duplicates."))
                .onAppear { if index >= groups.count { index = max(groups.count - 1, 0) } }
        }
    }

    private func compare(_ group: DuplicateGroup) -> some View {
        let left = group.members[min(leftIndex, group.members.count - 1)]
        let right = group.members[min(rightIndex, group.members.count - 1)]
        return VStack(spacing: 0) {
            HStack(spacing: 12) {
                Text("Group \((index + 1).formatted()) of \(groups.count.formatted())").font(.headline)
                if let label = dups.label(for: group) {
                    Text(label).font(.caption).padding(.horizontal, 6).padding(.vertical, 1).background(Color.accentColor.opacity(0.18), in: Capsule())
                }
                Toggle("Merge tags", isOn: $dups.mergeTags).help("The kept image gains the accepted tags of the ones that go")
                Spacer()
                Text("← keep left   → keep right   ↓ keep both   ↑ back   Space flip   ⌘Z take back").font(.callout).foregroundStyle(.secondary)
            }
            .padding(12)
            Divider()
            GeometryReader { geo in
                HStack(spacing: 2) {
                    switch flipped {
                    case nil:
                        pane(left, side: .left, other: right).frame(width: geo.size.width / 2 - 1)
                        pane(right, side: .right, other: left).frame(width: geo.size.width / 2 - 1)
                    case .left?: pane(left, side: .left, other: right)
                    case .right?: pane(right, side: .right, other: left)
                    }
                }
                .contentShape(Rectangle())
                .gesture(MagnifyGesture().updating($liveZoom) { value, state, _ in state = value.magnification }
                    .onEnded { zoom = min(max(zoom * $0.magnification, 1), 12) })
                .simultaneousGesture(DragGesture().updating($livePan) { value, state, _ in state = value.translation }
                    .onEnded { pan = CGSize(width: pan.width + $0.translation.width, height: pan.height + $0.translation.height) })
                .onTapGesture(count: 2) { zoom = 1; pan = .zero }
            }
            .background(.quaternary.opacity(0.3))
            if group.members.count > 2 { filmstrip(group) }
            Divider()
            HStack {
                Button("Keep Left (←)") { keep(left, group) }
                    .help(group.members.count > 2 ? "Keep the left image; the other \(group.members.count - 1) go to the Trash" : "Keep the left image; the right one goes to the Trash")
                Button("Keep Right (→)") { keep(right, group) }
                Button("Keep Both (↓)") { decide(group, .keepAll) }
                    .help("They are different pictures: leave them and mark the group reviewed")
                Button(flipped == nil ? "Flip (Space)" : "Side by Side") { flipped = flipped == nil ? .left : nil }
                Spacer()
                Button("Take Back") { if let id = dups.takeBackLast(), let i = groups.firstIndex(where: { $0.id == id }) { index = i } }
                    .disabled(dups.pendingCount == 0)
                Button("Previous (↑)") { index = max(index - 1, 0) }.disabled(index == 0)
                Button("Next") { index = min(index + 1, groups.count - 1) }.disabled(index >= groups.count - 1)
            }
            .padding(12)
        }
    }

    /// One image, zoomed and panned with the other, and a line of what it is, with what differs from the other in bold.
    private func pane(_ member: DuplicateMember, side: Side, other: DuplicateMember) -> some View {
        let image = images[member.id]
        let facts = ComparedImage.facts(member, image)
        let theirs = ComparedImage.facts(other, images[other.id])
        return VStack(spacing: 0) {
            ZStack {
                if let nsImage = image?.image {
                    Image(nsImage: nsImage).resizable().scaledToFit()
                        .scaleEffect(zoom * liveZoom)
                        .offset(x: pan.width + livePan.width, y: pan.height + livePan.height)
                } else if member.icloudStatus != "local" || image?.notLocal == true {
                    Label("In iCloud, not downloaded. Miles does not download it to compare.", systemImage: "icloud").foregroundStyle(.secondary)
                } else if image != nil {
                    Label("No preview for this file", systemImage: "eye.slash").foregroundStyle(.secondary)
                } else {
                    ProgressView().controlSize(.small)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .clipped()
            .task(id: member.id) { if images[member.id] == nil { images[member.id] = await load(member) } }
            VStack(spacing: 2) {
                Text(side == .left ? "Left" : "Right").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                Text(member.relativePath).font(.caption).lineLimit(1).truncationMode(.middle)
                HStack(spacing: 4) {
                    ForEach(Array(facts.enumerated()), id: \.offset) { i, fact in
                        if i > 0 { Text("·").foregroundStyle(.secondary) }
                        Text(fact).fontWeight(theirs.indices.contains(i) && theirs[i] != fact ? .bold : .regular)
                    }
                }
                .font(.callout)
            }
            .padding(6)
        }
    }

    private func filmstrip(_ group: DuplicateGroup) -> some View {
        ScrollView(.horizontal) {
            HStack(spacing: 6) {
                ForEach(Array(group.members.enumerated()), id: \.element.id) { i, member in
                    VStack(spacing: 2) {
                        MemberThumbnail(model: model, fileID: member.id).frame(width: 64, height: 64)
                            .background(.quaternary.opacity(0.4)).clipShape(RoundedRectangle(cornerRadius: 4))
                            .overlay(RoundedRectangle(cornerRadius: 4).stroke(i == leftIndex || i == rightIndex ? Color.accentColor : .clear, lineWidth: 2))
                        Text(i == leftIndex ? "Left" : i == rightIndex ? "Right" : " ").font(.caption2)
                    }
                    .onTapGesture { show(i, onLeft: NSEvent.modifierFlags.contains(.option)) }
                    .help("Click to compare on the right, Option-click for the left")
                }
            }
            .padding(.horizontal, 12).padding(.vertical, 6)
        }
    }

    private func show(_ i: Int, onLeft: Bool) {
        if onLeft { if i == rightIndex { rightIndex = leftIndex }; leftIndex = i }
        else { if i == leftIndex { leftIndex = rightIndex }; rightIndex = i }
    }

    /// Starts a group on the copy Miles would keep on the left, the next one on the right, at fit-to-window.
    private func pick(_ group: DuplicateGroup) {
        let suggested = dups.keepSuggestion(for: group).flatMap { s in group.members.firstIndex { $0.id == s.fileID } } ?? 0
        leftIndex = suggested
        rightIndex = suggested == 0 ? 1 : 0
        flipped = nil
        zoom = 1
        pan = .zero
    }

    private func handle(_ press: KeyPress, _ group: DuplicateGroup) -> KeyPress.Result {
        guard dups.preview == nil, press.modifiers.isEmpty else { return .ignored }
        switch press.key {
        case .leftArrow: keep(group.members[leftIndex], group)
        case .rightArrow: keep(group.members[rightIndex], group)
        case .downArrow: decide(group, .keepAll)
        case .upArrow: index = max(index - 1, 0)
        case .space: flipped = flipped == .left ? .right : .left
        default: return .ignored
        }
        return .handled
    }

    private func keep(_ member: DuplicateMember, _ group: DuplicateGroup) { decide(group, .keep(member.id, .trash)) }

    /// Records the decision and moves on to the next group without one (UI-6).
    private func decide(_ group: DuplicateGroup, _ choice: DuplicateDecision.Choice) {
        dups.decide(group, choice)
        guard let i = groups.firstIndex(where: { $0.id == group.id }) else { return }
        if let next = groups.indices.filter({ $0 > i }).first(where: { dups.decisions[groups[$0].id] == nil }) { index = next }
    }

    private func load(_ member: DuplicateMember) async -> ComparedImage {
        guard member.icloudStatus == "local", let file = try? dups.library.file(id: member.id),
              let url = await model.localURL(for: file) else { return ComparedImage(notLocal: member.icloudStatus != "local") }
        let fs = model.fileSystem
        return await Task.detached { ComparedImage.load(url: url, fileSystem: fs) }.value
    }
}

/// An image decoded for comparing, with the facts shown under it. Never downloads: a file that is not on disk now is
/// not read, whatever the index says (ARCHITECTURE).
struct ComparedImage {
    var image: NSImage?
    var pixelWidth = 0
    var pixelHeight = 0
    var format = ""
    var notLocal = false

    static func load(url: URL, fileSystem fs: FileSystem) -> ComparedImage {
        guard let meta = try? fs.metadata(at: url.path), !meta.isDataless else { return ComparedImage(notLocal: true) }
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return ComparedImage() }
        let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any] ?? [:]
        var w = props[kCGImagePropertyPixelWidth] as? Int ?? 0, h = props[kCGImagePropertyPixelHeight] as? Int ?? 0
        if let orientation = props[kCGImagePropertyOrientation] as? Int, orientation >= 5 { swap(&w, &h) }
        let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: 3200,
        ] as CFDictionary).map { NSImage(cgImage: $0, size: .zero) }
        return ComparedImage(image: image, pixelWidth: w, pixelHeight: h, format: url.pathExtension.uppercased())
    }

    /// Dimensions, file size, format, date and tags, in a fixed order so two images' facts line up.
    static func facts(_ member: DuplicateMember, _ image: ComparedImage?) -> [String] {
        let dims = (image?.pixelWidth ?? 0) > 0 ? "\(image!.pixelWidth) × \(image!.pixelHeight)" : "—"
        let format = image?.format.isEmpty == false ? image!.format : (member.relativePath as NSString).pathExtension.uppercased()
        return [dims, ChangePreview.megabytes(member.size), format, member.modified.formatted(date: .abbreviated, time: .omitted),
                ChangePreview.count(member.tagCount, "tag", "tags")]
    }
}

/// A thumbnail for one duplicate member, made on demand like the grid's.
private struct MemberThumbnail: View {
    let model: AppModel
    let fileID: Int64
    @State private var image: NSImage?

    var body: some View {
        Group {
            if let image { Image(nsImage: image).resizable().scaledToFit() }
            else { Image(systemName: "doc").font(.largeTitle).foregroundStyle(.secondary) }
        }
        .task(id: fileID) {
            if image == nil { image = NSImage(contentsOfFile: model.thumbnailPath(for: fileID)) }
            if image == nil, await model.ensureThumbnail(fileID) { image = NSImage(contentsOfFile: model.thumbnailPath(for: fileID)) }
        }
    }
}
