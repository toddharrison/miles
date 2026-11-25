import AppKit
import MilesCore
import SwiftUI

/// AI suggestions waiting for the user (ADR 0003, 0010), grouped by file. Select a file to see it and every tag
/// suggested for it, then accept or reject them one by one or all together. Accepting makes a tag searchable;
/// rejecting keeps it from being suggested again for that file.
struct ReviewQueueView: View {
    @Bindable var model: AppModel
    @State private var threshold = 0.8
    @State private var selectedFileID: Int64?
    @FocusState private var listFocused: Bool

    private struct FileGroup: Identifiable {
        var id: Int64
        var path: String
        var suggestions: [Suggestion]
    }

    private var groups: [FileGroup] {
        var order: [Int64] = []
        var byFile: [Int64: FileGroup] = [:]
        for s in model.suggestions {
            if byFile[s.fileID] == nil { order.append(s.fileID); byFile[s.fileID] = FileGroup(id: s.fileID, path: s.relativePath, suggestions: []) }
            byFile[s.fileID]?.suggestions.append(s)
        }
        return order.compactMap { byFile[$0] }
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("\(model.suggestionCount) suggestions to review").font(.headline)
                Picker("Sort", selection: $model.reviewSort) {
                    Text("Most confident").tag(ReviewSort.confidence)
                    Text("Most suggestions").tag(ReviewSort.mostSuggestions)
                    Text("Most tags overall").tag(ReviewSort.mostTags)
                    ForEach(model.suggestionNamespaces, id: \.self) { Text("Most \($0) tags").tag(ReviewSort.namespace($0)) }
                }
                .frame(maxWidth: 230)
                Spacer()
                Stepper(value: $threshold, in: 0.1...1, step: 0.05) {
                    Text("Accept all at or above \(threshold, format: .number.precision(.fractionLength(2)))")
                        .monospacedDigit()
                }
                Button("Accept") { model.acceptAll(minConfidence: threshold) }
                    .disabled(model.suggestions.isEmpty)
            }
            .padding(12)
            Divider()
            if model.suggestions.isEmpty {
                ContentUnavailableView("Nothing to review", systemImage: "checkmark.circle",
                                       description: Text("Suggestions from the on-device models appear here. Tags you accept become searchable."))
            } else {
                HSplitView {
                    List(groups, selection: $selectedFileID) { group in
                        HStack(spacing: 10) {
                            thumbnail(group.id).frame(width: 40, height: 40).clipShape(RoundedRectangle(cornerRadius: 4))
                            VStack(alignment: .leading, spacing: 2) {
                                Text((group.path as NSString).lastPathComponent).lineLimit(1)
                                Text(group.suggestions.prefix(3).map(\.tag.display).joined(separator: ", ")
                                     + (group.suggestions.count > 3 ? ", …" : ""))
                                    .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                            }
                            Spacer()
                            Text("\(group.suggestions.count)").font(.caption).foregroundStyle(.secondary)
                        }
                        .tag(group.id)
                    }
                    .focused($listFocused)
                    .frame(minWidth: 240, idealWidth: 280, maxWidth: 360)
                    detail.frame(minWidth: 340, maxWidth: .infinity, maxHeight: .infinity)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .frame(minWidth: 820, maxWidth: .infinity, minHeight: 520, maxHeight: .infinity, alignment: .top)
        .onKeyPress(.space) { previewSelected(); return .handled }
        .onAppear {
            model.reloadSuggestions()
            if selectedFileID == nil { selectedFileID = groups.first?.id }
            listFocused = true
        }
        // Keep keyboard focus on the list, so Space and the arrow keys work after clicking a button or the window.
        .onChange(of: selectedFileID) { _, _ in
            listFocused = true
            if model.quickLook.isShowing { showPreview() }  // the open preview follows the selection
        }
        .onChange(of: model.suggestions) { _, _ in listFocused = true }
        .onChange(of: model.suggestions) { _, _ in
            // Keep a file selected: stay on this one while it has suggestions left, otherwise move to the first.
            if selectedFileID == nil || !groups.contains(where: { $0.id == selectedFileID }) { selectedFileID = groups.first?.id }
        }
    }

    /// Space previews the selected file full size, like elsewhere in the app. Not-downloaded files are not read.
    private func previewSelected() {
        if model.quickLook.isShowing { model.quickLook.close(); return }
        showPreview()
    }

    private func showPreview() {
        guard let library = model.library, let id = selectedFileID else { return }
        Task {
            let found = await Task.detached { () -> IndexedFile? in (try? library.file(id: id)) ?? nil }.value
            guard let file = found, file.icloudStatus != "dataless" else { return }
            if let url = await model.localURL(for: file) { model.quickLook.show([url]) }
        }
    }

    private func thumbnail(_ fileID: Int64) -> some View {
        Group {
            if let image = NSImage(contentsOfFile: model.thumbnailPath(for: fileID)) {
                Image(nsImage: image).resizable().scaledToFill()
            } else {
                Image(systemName: "doc").foregroundStyle(.secondary)
            }
        }
    }

    @ViewBuilder private var detail: some View {
        if let group = groups.first(where: { $0.id == selectedFileID }) {
            ReviewFileDetail(model: model, group: group.suggestions, path: group.path, fileID: group.id)
                .id(group.id)
        } else {
            ContentUnavailableView("Select a file", systemImage: "photo",
                                   description: Text("See the file and every tag suggested for it, then accept or reject them."))
        }
    }
}

/// One file with all of its pending suggestions and the tags it already has.
private struct ReviewFileDetail: View {
    @Bindable var model: AppModel
    let group: [Suggestion]
    let path: String
    let fileID: Int64
    @State private var file: IndexedFile?
    @State private var existing: [FileTagInfo] = []

    var body: some View {
        GeometryReader { geo in
            VStack(alignment: .leading, spacing: 0) {
                Group {
                    if let file { MediaPreview(model: model, file: file) }
                    else { ProgressView().frame(maxWidth: .infinity, minHeight: 120) }
                }
                .frame(height: max(220, geo.size.height * 0.42))
                Text(path).font(.caption).foregroundStyle(.secondary).lineLimit(2).truncationMode(.middle)
                    .padding(.horizontal, 12).padding(.top, 6)
                Divider().padding(.top, 6)
                ScrollView {
                    VStack(alignment: .leading, spacing: 12) {
                        if !existing.isEmpty {
                            VStack(alignment: .leading, spacing: 4) {
                                Text("Already tagged").font(.headline)
                                FlowText(existing.map(\.name.display))
                            }
                        }
                        Text("Suggested (\(group.count))").font(.headline)
                        LazyVGrid(columns: [SwiftUI.GridItem(.adaptive(minimum: 250), spacing: 8)], spacing: 8) {
                            ForEach(group) { s in suggestionCell(s) }
                        }
                    }
                    .padding(12)
                }
                Divider()
                HStack {
                    Spacer()
                    Button("Reject All for This File") { model.decideAll(group, accept: false) }
                    Button("Accept All for This File") { model.decideAll(group, accept: true) }.keyboardShortcut(.defaultAction)
                }
                .padding(12)
            }
        }
        .task {
            guard let library = model.library else { return }
            let id = fileID
            let loaded = await Task.detached { () -> (IndexedFile?, [FileTagInfo]) in
                ((try? library.file(id: id)) ?? nil, ((try? library.tags(forFile: id)) ?? []).filter { $0.status == "accepted" })
            }.value
            file = loaded.0
            existing = loaded.1
        }
    }

    private func suggestionCell(_ s: Suggestion) -> some View {
        HStack(spacing: 6) {
            VStack(alignment: .leading, spacing: 1) {
                Text(s.tag.display).font(.body.weight(.medium)).lineLimit(1).truncationMode(.tail)
                HStack(spacing: 4) {
                    if let c = s.confidence { Text(c, format: .percent.precision(.fractionLength(0))).monospacedDigit() }
                    Text(s.provider ?? "")
                }
                .font(.caption).foregroundStyle(.secondary)
                .help("\(s.provider ?? "?") / \(s.model ?? "?")")
            }
            Spacer(minLength: 4)
            Button("Accept", systemImage: "checkmark") { model.decide(s, accept: true) }.labelStyle(.iconOnly).buttonStyle(.borderless)
            Button("Reject", systemImage: "xmark") { model.decide(s, accept: false) }.labelStyle(.iconOnly).buttonStyle(.borderless)
        }
        .padding(.horizontal, 10).padding(.vertical, 6)
        .background(.quaternary.opacity(0.4), in: RoundedRectangle(cornerRadius: 6))
    }
}

private struct FlowText: View {
    let items: [String]
    init(_ items: [String]) { self.items = items }
    var body: some View { Text(items.joined(separator: ", ")).foregroundStyle(.secondary) }
}

/// Plain-language search: shows the query the on-device model wrote, editable, and runs it only when asked (ADR 0015).
struct AskView: View {
    @Bindable var model: AppModel
    @State private var request = ""
    @State private var query = ""
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Describe what you are looking for").font(.headline)
            TextField("pictures from this year bigger than 5 MB", text: $request)
                .onSubmit { model.translate(request) }
            if model.translating { ProgressView().controlSize(.small) }
            if let t = model.translation {
                Text("Miles will search for:").font(.subheadline).foregroundStyle(.secondary)
                TextField("Query", text: $query).font(.body.monospaced())
                    .onSubmit { run() }
                    .onAppear { query = t.query }
                    .onChange(of: t.query) { _, new in query = new }
                Text("Written by the on-device model, which can get it wrong. Edit it if needed.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            HStack {
                Spacer()
                Button("Cancel") { model.translation = nil; dismiss() }
                if model.translation == nil {
                    Button("Write Query") { model.translate(request) }
                        .keyboardShortcut(.defaultAction).disabled(request.isEmpty || model.translating)
                } else {
                    Button("Search") { run() }.keyboardShortcut(.defaultAction)
                }
            }
        }
        .padding(16).frame(width: 460)
    }

    private func run() {
        model.runTranslation(query)
        dismiss()
    }
}
