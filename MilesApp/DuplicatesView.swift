import AppKit
import MilesCore
import Observation
import SwiftUI

@MainActor @Observable
final class DuplicatesModel {
    let library: Library
    let fileSystem: FileSystem
    private(set) var groups: [DuplicateGroup] = []
    private(set) var loading = false
    private(set) var hashingWaiting = 0
    var includeReviewed = false { didSet { if oldValue != includeReviewed { load() } } }
    var errorMessage: String?
    /// Set when the user asks for an action. The sheet shows it and nothing is applied until they confirm.
    var preview: ChangePreview?
    /// Whether any file changed while this view was open, so the app refreshes when it closes.
    private(set) var changedFiles = false

    init(library: Library, fileSystem: FileSystem) {
        self.library = library
        self.fileSystem = fileSystem
    }

    /// Rebuilds the groups from what is hashed so far, then lists them.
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
            case .success(let (found, waiting)): groups = found; hashingWaiting = waiting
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

    /// Previews an action for an exact group. Nothing changes until the sheet's apply button.
    func plan(_ group: DuplicateGroup, action: ResolutionAction, keep: Int64?, mergeTags: Bool) {
        let library = library, fs = fileSystem
        Task {
            let result = await Task.detached { () -> Result<ChangePreview, Error> in
                Result {
                    let plan = try library.planResolution(groupID: group.id, action: action, keep: keep, mergeTags: mergeTags, fileSystem: fs)
                    return ChangePreview(resolution: plan, library: library, fileSystem: fs)
                }
            }.value
            switch result {
            case .success(let p): preview = p
            case .failure(let error): errorMessage = error.localizedDescription
            }
        }
    }

    /// Previews moving chosen files of a group to the Trash (ADR 0020). `keeping` is the copy the user chose
    /// instead, which must still be on disk for anything to be trashed; `mergeInto` is the file that keeps the tags.
    func planTrash(_ fileIDs: [Int64], keeping: Int64? = nil, mergeInto: Int64?) {
        let library = library, fs = fileSystem
        Task {
            let result = await Task.detached { () -> Result<ChangePreview, Error> in
                Result {
                    let plan = try library.planTrash(fileIDs: fileIDs, keeping: keeping, mergeTagsInto: mergeInto, fileSystem: fs)
                    return ChangePreview(trash: plan, library: library, fileSystem: fs)
                }
            }.value
            switch result {
            case .success(let p): preview = p
            case .failure(let error): errorMessage = error.localizedDescription
            }
        }
    }

    func markReviewed(_ group: DuplicateGroup, reviewed: Bool = true) {
        do { try library.setDuplicateGroupReviewed(group.id, reviewed: reviewed); load() }
        catch { errorMessage = error.localizedDescription }
    }

    func previewClosed(changed: Bool) {
        preview = nil
        if changed { changedFiles = true }
        load()
    }
}

/// Duplicate groups: exact copies, which can be resolved, and near-duplicate suggestions, which can only be
/// reviewed (ADR 0007). Miles never picks an action or a copy to keep. The keep suggestion is only a hint.
struct DuplicatesView: View {
    @Bindable var model: AppModel
    @State private var dups: DuplicatesModel
    @State private var selectedGroupID: Int64?
    @State private var keepID: Int64?
    @State private var action: ResolutionAction?
    @State private var mergeTags = false
    /// The full-size compare view (Space on a group), and which copy of the group it shows.
    @State private var comparing = false
    @State private var memberIndex = 0
    @State private var lastGroupIndex = 0
    @State private var comparedFile: IndexedFile?
    @FocusState private var compareFocused: Bool
    let onClose: () -> Void

    init(model: AppModel, library: Library, onClose: @escaping () -> Void) {
        self.model = model
        self.onClose = onClose
        _dups = State(initialValue: DuplicatesModel(library: library, fileSystem: model.fileSystem))
    }

    private var selectedGroup: DuplicateGroup? { dups.groups.first { $0.id == selectedGroupID } }

    var body: some View {
        VStack(spacing: 0) {
            if comparing, let group = selectedGroup, group.members.indices.contains(memberIndex) {
                compare(group)
            } else {
                header
                Divider()
                HSplitView {
                    groupList.frame(minWidth: 240, idealWidth: 280, maxWidth: 380)
                    detail.frame(minWidth: 380)
                }
            }
        }
        .frame(minWidth: 860, minHeight: 540)
        .onAppear { dups.load() }
        .onChange(of: selectedGroupID) { _, id in
            keepID = nil; action = nil; mergeTags = false; memberIndex = 0
            if let i = dups.groups.firstIndex(where: { $0.id == id }) { lastGroupIndex = i }
        }
        .onChange(of: dups.groups.map(\.id)) { _, ids in
            // The group being compared was resolved or marked reviewed: carry on with the next one.
            if let selectedGroupID, !ids.contains(selectedGroupID) {
                if ids.isEmpty { comparing = false; self.selectedGroupID = nil }
                else { self.selectedGroupID = ids[min(lastGroupIndex, ids.count - 1)] }
            }
            if let group = selectedGroup, memberIndex >= group.members.count { memberIndex = max(group.members.count - 1, 0) }
            if comparing && selectedGroup == nil { comparing = false }
        }
        .sheet(item: $dups.preview) { preview in
            ChangePreviewSheet(preview: preview) { result in
                dups.previewClosed(changed: result?.changedFiles == true)
                model.finished(result)
            }
        }
        .alert("Something went wrong", isPresented: Binding(get: { dups.errorMessage != nil }, set: { if !$0 { dups.errorMessage = nil } })) {
            Button("OK") { dups.errorMessage = nil }
        } message: { Text(dups.errorMessage ?? "") }
    }

    private var header: some View {
        HStack {
            Text("Duplicates").font(.headline)
            if dups.loading { ProgressView().controlSize(.small) }
            if dups.hashingWaiting > 0 {
                Text("\(dups.hashingWaiting.formatted()) files still being checked").font(.callout).foregroundStyle(.secondary)
            }
            Spacer()
            Toggle("Show reviewed", isOn: $dups.includeReviewed)
            Button("Compare", systemImage: "rectangle.on.rectangle") { startCompare() }
                .disabled(selectedGroup == nil)
                .help("Look at the copies one at a time at full size (Space)")
            Button("Check for Duplicates") { dups.scan() }
                .help("Hash files and fingerprint images in the background to find exact and similar copies")
            Button("Done") { onClose() }.keyboardShortcut(.cancelAction)
        }
        .padding(12)
    }

    // MARK: Groups

    private var groupList: some View {
        List(dups.groups, selection: $selectedGroupID) { group in
            HStack(spacing: 8) {
                Image(systemName: group.kind == .exact ? "doc.on.doc" : "photo.on.rectangle.angled")
                    .foregroundStyle(group.kind == .exact ? Color.accentColor : .orange)
                VStack(alignment: .leading, spacing: 2) {
                    Text((group.members.first?.relativePath as NSString?)?.lastPathComponent ?? "Group").lineLimit(1)
                    Text("\(group.kind == .exact ? "Exact" : "Similar"), \(group.members.count) copies, \(ChangePreview.megabytes(group.extraBytes)) extra"
                         + (group.status == .reviewed ? ", reviewed" : ""))
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            .tag(group.id)
        }
        .onKeyPress(.space) {
            guard selectedGroup != nil else { return .ignored }
            startCompare()
            return .handled
        }
        .overlay {
            if dups.groups.isEmpty && !dups.loading {
                ContentUnavailableView("No duplicates found", systemImage: "checkmark.circle",
                                       description: Text("Press Check for Duplicates. Files are hashed in the background, so groups appear as that finishes."))
            }
        }
    }

    // MARK: One group

    @ViewBuilder private var detail: some View {
        if let group = selectedGroup {
            VStack(alignment: .leading, spacing: 0) {
                ScrollView {
                    LazyVGrid(columns: [SwiftUI.GridItem(.adaptive(minimum: 200), spacing: 12)], spacing: 12) {
                        ForEach(group.members) { member in memberCard(member, group: group) }
                    }
                    .padding(12)
                }
                Divider()
                actions(for: group)
            }
        } else {
            ContentUnavailableView("Select a group", systemImage: "square.on.square",
                                   description: Text("Pick the copy to keep and what happens to the others. You see a preview before anything changes."))
        }
    }

    private func memberCard(_ member: DuplicateMember, group: DuplicateGroup) -> some View {
        let suggested = dups.keepSuggestion(for: group)?.fileID == member.id
        let chosen = keepID == member.id
        return VStack(alignment: .leading, spacing: 6) {
            MemberThumbnail(model: model, fileID: member.id)
                .frame(height: 130).frame(maxWidth: .infinity)
                .background(.quaternary.opacity(0.4)).clipShape(RoundedRectangle(cornerRadius: 6))
                .onTapGesture(count: 2) { quickLook(member) }
            Text(member.relativePath).font(.caption).lineLimit(2).truncationMode(.middle)
            Text("\(ChangePreview.megabytes(member.size)) · \(member.tagCount) tags · \(member.modified.formatted(date: .abbreviated, time: .omitted))"
                 + (member.similarity.map { " · \(Int($0 * 100))% alike" } ?? "")
                 + (member.icloudStatus == "local" ? "" : " · not downloaded"))
                .font(.caption2).foregroundStyle(.secondary)
            HStack {
                if group.kind == .exact {
                    Button(chosen ? "Keeping This" : "Keep This One") { keepID = member.id }
                        .buttonStyle(.bordered).tint(chosen ? .accentColor : nil)
                }
                if suggested { Text("Suggested").font(.caption2).foregroundStyle(.secondary).help("Most tags, then shortest path, then oldest. Only a hint: the choice is yours") }
                Spacer()
                Button("Preview", systemImage: "eye") { quickLook(member) }.labelStyle(.iconOnly).buttonStyle(.borderless)
                    .help("Quick Look this copy. Files not downloaded from iCloud are not read")
            }
        }
        .padding(8)
        .overlay(RoundedRectangle(cornerRadius: 8).stroke(chosen ? Color.accentColor : .secondary.opacity(0.25), lineWidth: chosen ? 2 : 1))
    }

    private func quickLook(_ member: DuplicateMember) {
        guard member.icloudStatus == "local", let file = try? dups.library.file(id: member.id) else { return }
        Task { if let url = await model.localURL(for: file) { model.quickLook.show([url]) } }
    }

    private func actions(for group: DuplicateGroup) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            if group.kind == .near {
                Text("Similar images are suggestions, not proof of identical content, so Miles will not trash or replace them. Compare them, then mark the group reviewed.")
                    .font(.callout).foregroundStyle(.secondary)
                HStack {
                    Spacer()
                    if group.status == .open { Button("Mark Reviewed") { dups.markReviewed(group) } }
                    else { Button("Mark Open Again") { dups.markReviewed(group, reviewed: false) } }
                }
            } else {
                HStack {
                    Picker("Action", selection: $action) {
                        Text("Choose…").tag(ResolutionAction?.none)
                        Text("Move extra copies to Trash").tag(ResolutionAction?.some(.trash))
                        Text("Replace extras with clones").tag(ResolutionAction?.some(.clone))
                        Text("Keep all, mark reviewed").tag(ResolutionAction?.some(.keepAll))
                    }
                    .frame(maxWidth: 320)
                    Toggle("Merge tags into the kept copy", isOn: $mergeTags).disabled(action == nil || action == .keepAll)
                    Spacer()
                    Button("Preview…") { dups.plan(group, action: action ?? .keepAll, keep: keepID, mergeTags: mergeTags) }
                        .disabled(!canPreview)
                }
                Text(hint).font(.caption).foregroundStyle(.secondary)
            }
        }
        .padding(12)
    }

    private var canPreview: Bool {
        guard let action else { return false }
        return action == .keepAll || keepID != nil
    }

    private var hint: String {
        if action == nil { return "Choose what to do with the extra copies. Miles never picks for you." }
        if action != .keepAll && keepID == nil { return "Choose the copy to keep." }
        return "Preview shows exactly what would change. Nothing happens until you confirm there."
    }
}

// MARK: Compare

extension DuplicatesView {
    fileprivate func startCompare() {
        guard let group = selectedGroup else { return }
        // Open on the copy Miles would keep, so the first thing you see is the likely winner.
        memberIndex = dups.keepSuggestion(for: group).flatMap { s in group.members.firstIndex { $0.id == s.fileID } } ?? 0
        comparing = true
        compareFocused = true
    }

    fileprivate func stepMember(_ delta: Int, in group: DuplicateGroup) {
        let n = group.members.count
        guard n > 0 else { return }
        memberIndex = (memberIndex + delta + n) % n
    }

    fileprivate func stepGroup(_ delta: Int) {
        let ids = dups.groups.map(\.id)
        guard let current = ids.firstIndex(where: { $0 == selectedGroupID }) else { return }
        let next = current + delta
        guard ids.indices.contains(next) else { return }
        selectedGroupID = ids[next]
        if let group = dups.groups.first(where: { $0.id == ids[next] }) {
            memberIndex = dups.keepSuggestion(for: group).flatMap { s in group.members.firstIndex { $0.id == s.fileID } } ?? 0
        }
    }

    fileprivate func useThis(_ member: DuplicateMember, in group: DuplicateGroup) {
        if group.kind == .exact {
            dups.plan(group, action: .trash, keep: member.id, mergeTags: mergeTags)
        } else {
            dups.planTrash(group.members.map(\.id).filter { $0 != member.id }, keeping: member.id, mergeInto: mergeTags ? member.id : nil)
        }
    }

    fileprivate func compare(_ group: DuplicateGroup) -> some View {
        let member = group.members[memberIndex]
        let suggested = dups.keepSuggestion(for: group)?.fileID == member.id
        let others = group.members.filter { $0.id != member.id }
        let position = (dups.groups.firstIndex { $0.id == group.id } ?? 0) + 1
        return VStack(spacing: 0) {
            HStack {
                Button("Back to List", systemImage: "chevron.left") { comparing = false }.keyboardShortcut(.cancelAction)
                Text("Group \(position.formatted()) of \(dups.groups.count.formatted()) · \(group.kind == .exact ? "exact copies" : "similar images")")
                    .foregroundStyle(.secondary)
                Spacer()
                Text("← → copies   ↑ ↓ groups   Space back").font(.callout).foregroundStyle(.secondary)
            }
            .padding(12)
            Divider()
            Group {
                if let file = comparedFile, file.id == member.id {
                    MediaPreview(model: model, file: file, maxHeight: .infinity, maxPixelSize: 3200)
                } else {
                    ProgressView().controlSize(.small)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(.quaternary.opacity(0.3))
            .task(id: member.id) { comparedFile = try? dups.library.file(id: member.id) }
            Divider()
            HStack(alignment: .top, spacing: 12) {
                VStack(alignment: .leading, spacing: 3) {
                    HStack {
                        Text("Copy \(memberIndex + 1) of \(group.members.count)").font(.headline)
                        if suggested { Text("Suggested to keep").font(.caption).padding(.horizontal, 6).padding(.vertical, 1)
                            .background(.green.opacity(0.2), in: Capsule()) }
                    }
                    Text(member.relativePath).lineLimit(2).truncationMode(.middle).textSelection(.enabled)
                    Text("\(ChangePreview.megabytes(member.size)) · \(member.tagCount) tags · \(member.modified.formatted(date: .abbreviated, time: .shortened))"
                         + (member.similarity.map { " · \(Int($0 * 100))% alike" } ?? "")
                         + (member.icloudStatus == "local" ? "" : " · not downloaded"))
                        .font(.callout).foregroundStyle(.secondary)
                    if !others.isEmpty {
                        let bigger = member.size - (others.map(\.size).max() ?? member.size)
                        Text(bigger == 0 ? "Same size as the largest other copy" : bigger > 0 ? "\(ChangePreview.megabytes(bigger)) larger than the others" : "\(ChangePreview.megabytes(-bigger)) smaller than the largest other copy")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
                Spacer()
                ScrollView(.horizontal) {
                    HStack(spacing: 6) {
                        ForEach(Array(group.members.enumerated()), id: \.element.id) { i, m in
                            MemberThumbnail(model: model, fileID: m.id)
                                .frame(width: 64, height: 64)
                                .background(.quaternary.opacity(0.4)).clipShape(RoundedRectangle(cornerRadius: 4))
                                .overlay(RoundedRectangle(cornerRadius: 4).stroke(i == memberIndex ? Color.accentColor : .clear, lineWidth: 2))
                                .onTapGesture { memberIndex = i }
                        }
                    }
                }
                .frame(maxWidth: 300)
            }
            .padding(12)
            Divider()
            HStack {
                Button("Use This One (K)") { useThis(member, in: group) }
                    .help("Keep this copy and move the other \(others.count == 1 ? "copy" : "\(others.count) copies") to the Trash. You see a preview first")
                if others.count == 1, let other = others.first {
                    Button("Use the Other (O)") { useThis(other, in: group) }
                        .help("Keep the other copy and move this one to the Trash. You see a preview first")
                }
                Button("Delete This One (D)", role: .destructive) { dups.planTrash([member.id], mergeInto: nil) }
                    .help("Move only this copy to the Trash, keep the rest. You see a preview first")
                Toggle("Merge tags", isOn: $mergeTags).help("The kept copy gains the accepted tags of the ones removed")
                Spacer()
                Button(group.kind == .exact ? "Keep All (N)" : "Not Duplicates (N)") { dups.markReviewed(group) }
                    .help(group.kind == .exact ? "Leave every copy as it is and mark the group reviewed" : "These are different pictures: leave them and mark the group reviewed")
                Button("Skip (S)") { stepGroup(1) }.help("Next group without deciding")
            }
            .padding(12)
        }
        .focusable()
        .focusEffectDisabled()
        .focused($compareFocused)
        .onAppear { compareFocused = true }
        .onKeyPress(phases: .down) { press in
            guard dups.preview == nil else { return .ignored }
            switch press.key {
            case .leftArrow: stepMember(-1, in: group)
            case .rightArrow: stepMember(1, in: group)
            case .upArrow: stepGroup(-1)
            case .downArrow: stepGroup(1)
            case .space: comparing = false
            default:
                switch press.characters.lowercased() {
                case "k": useThis(member, in: group)
                case "o": if others.count == 1, let other = others.first { useThis(other, in: group) } else { return .ignored }
                case "d": dups.planTrash([member.id], mergeInto: nil)
                case "n": dups.markReviewed(group)
                case "s": stepGroup(1)
                default: return .ignored
                }
            }
            return .handled
        }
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
