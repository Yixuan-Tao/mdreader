import SwiftUI

struct EditorView: View {
    @EnvironmentObject private var store: DocumentStore
    @EnvironmentObject private var settingsStore: SettingsStore
    @State private var layout = EditorLayout(singlePane: AppSettings.defaults.defaultEditorMode)
    @State private var didApplyDefaultMode = false
    @State private var previewText = ""
    @State private var previewTask: Task<Void, Never>?
    @State private var shareItem: ShareItem?
    @State private var pendingExternalURL: URL?
    @State private var isSearchVisible = false
    @State private var searchQuery = ""
    @State private var isTableOfContentsVisible = false
    @State private var targetAnchor: String?
    let document: EditableDocument
    var onFocusModeChanged: ((Bool) -> Void)?

    init(document: EditableDocument, onFocusModeChanged: ((Bool) -> Void)? = nil) {
        self.document = document
        self.onFocusModeChanged = onFocusModeChanged
    }

    var body: some View {
        GeometryReader { proxy in
            editor(canSplit: EditorLayout.canSplit(
                width: proxy.size.width,
                isPad: UIDevice.current.userInterfaceIdiom == .pad
            ))
        }
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    isSearchVisible.toggle()
                } label: {
                    Label("Find", systemImage: "magnifyingglass")
                }
                .keyboardShortcut("f", modifiers: [.command])
            }

            ToolbarItem(placement: .primaryAction) {
                Menu {
                    if document.kind == .markdown {
                        Button {
                            isTableOfContentsVisible = true
                        } label: {
                            Label("Table of Contents", systemImage: "list.bullet.indent")
                        }
                    }

                    if isCurrentDocumentReadOnly {
                        Button {
                            store.setCurrentDocumentReadOnly(false)
                        } label: {
                            Label("Unlock Editing", systemImage: "lock.open")
                        }
                    }

                    Button("Export HTML", action: exportHTML)
                        .keyboardShortcut("e", modifiers: [.command, .shift])
                    Button("Export PDF", action: exportPDF)
                        .keyboardShortcut("p", modifiers: [.command])
                } label: {
                    Label("Document Actions", systemImage: "ellipsis.circle")
                }
            }
        }
        .onAppear {
            previewText = document.text
            applyDefaultModeIfNeeded()
        }
        .onDisappear {
            previewTask?.cancel()
        }
        .onChange(of: document.text) { _, newValue in
            schedulePreviewRefresh(newValue)
        }
        .sheet(item: $shareItem) { item in
            ShareSheet(items: [item.url])
        }
        .sheet(isPresented: $isTableOfContentsVisible) {
            NavigationStack {
                TableOfContentsView(headings: markdownHeadings) { heading in
                    targetAnchor = heading.anchor
                    layout.singlePane = .preview
                    isTableOfContentsVisible = false
                }
            }
        }
        .alert("Open in Browser?", isPresented: Binding(
            get: { pendingExternalURL != nil },
            set: { if !$0 { pendingExternalURL = nil } }
        )) {
            Button("Open") {
                if let url = pendingExternalURL {
                    UIApplication.shared.open(url)
                }
                pendingExternalURL = nil
            }
            Button("Cancel", role: .cancel) {
                pendingExternalURL = nil
            }
        } message: {
            Text(pendingExternalURL?.absoluteString ?? "")
        }
    }

    private var saveStatusLabel: some View {
        Text(store.saveState.label)
            .font(.caption)
            .foregroundStyle(statusColor)
            .lineLimit(1)
            .fixedSize()
    }

    private func editor(canSplit: Bool) -> some View {
        let mode = layout.displayMode(canSplit: canSplit)
        return VStack(spacing: 0) {
            documentHeader(canSplit: canSplit, mode: mode)
            searchBar

            if !canSplit {
                Picker("Mode", selection: $layout.singlePane) {
                    ForEach(AppSettings.DefaultEditorMode.allCases) { pane in
                        Text(pane.title).tag(pane)
                    }
                }
                .pickerStyle(.segmented)
                .padding(.horizontal, 12)
                .padding(.vertical, 6)

                Divider()
            }

            HStack(spacing: 0) {
                if mode != .previewOnly {
                    sourceEditor.frame(maxWidth: .infinity)
                }
                if mode == .split {
                    Divider()
                }
                if mode != .editOnly {
                    preview.frame(maxWidth: .infinity)
                }
            }
        }
    }

    private func documentHeader(canSplit: Bool, mode: EditorDisplayMode) -> some View {
        HStack(spacing: 8) {
            Image(systemName: document.kind.systemImage)
                .font(.caption)
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)

            Text(document.fileName)
                .font(.subheadline.weight(.semibold))
                .lineLimit(1)
                .truncationMode(.middle)

            Spacer(minLength: 12)

            saveStatusLabel

            if canSplit {
                Menu {
                    ForEach(EditorDisplayMode.allCases) { option in
                        Button {
                            layout.select(option)
                            onFocusModeChanged?(option != .split)
                        } label: {
                            Label(option.title, systemImage: option.systemImage)
                        }
                    }
                } label: {
                    Label(mode.title, systemImage: mode.systemImage)
                }
                .keyboardShortcut("m", modifiers: [.command, .shift])
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
        .background(Color(.systemBackground))
        .overlay(alignment: .bottom) {
            Divider()
        }
    }

    private var sourceEditor: some View {
        ZStack(alignment: .topTrailing) {
            TextEditor(text: Binding(
                get: { store.currentDocument?.text ?? document.text },
                set: { text in
                    guard store.currentDocument?.id == document.id else { return }
                    store.updateText(text)
                }
            ))
            .font(.system(size: settingsStore.settings.editorFontSize, design: .monospaced))
            .scrollContentBackground(.hidden)
            .padding(12)
            .background(Color(.secondarySystemBackground))
            .disabled(isCurrentDocumentReadOnly)

            if isSearchActive {
                Text("\(searchMatchCount) matches")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .background(.thinMaterial, in: Capsule())
                    .padding(12)
            }

            if isCurrentDocumentReadOnly {
                VStack(spacing: 8) {
                    Label("Read Only", systemImage: "lock")
                        .font(.caption.weight(.semibold))

                    Text("Unlock editing before changing this external file.")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)

                    Button {
                        store.setCurrentDocumentReadOnly(false)
                    } label: {
                        Label("Unlock Editing", systemImage: "lock.open")
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                }
                .padding(12)
                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 8))
                .padding(12)
            }
        }
    }

    @ViewBuilder
    private var searchBar: some View {
        if isSearchVisible {
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass")
                    .foregroundStyle(.secondary)

                TextField("Find in document", text: $searchQuery)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()

                if isSearchActive {
                    Text("\(searchMatchCount)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                }

                Button {
                    searchQuery = ""
                    isSearchVisible = false
                } label: {
                    Image(systemName: "xmark.circle.fill")
                }
                .accessibilityLabel("Close Find")
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(Color(.secondarySystemBackground))

            Divider()
        }
    }

    @ViewBuilder
    private var preview: some View {
        switch document.kind {
        case .markdown:
            MarkdownPreview(
                markdown: previewText,
                fontSize: settingsStore.settings.previewFontSize,
                baseURL: document.url.deletingLastPathComponent(),
                searchQuery: searchQuery,
                targetAnchor: targetAnchor,
                onExternalLinkTapped: { url in
                    pendingExternalURL = url
                }
            )
        case .html:
            HTMLPreview(
                html: previewText,
                baseURL: document.url.deletingLastPathComponent(),
                onExternalLinkTapped: { url in
                    pendingExternalURL = url
                }
            )
        case .text:
            PlainTextPreview(
                text: previewText,
                fontSize: settingsStore.settings.previewFontSize
            )
        }
    }

    private var statusColor: Color {
        if case .failed = store.saveState {
            return .red
        }

        if case .saved = store.saveState {
            return .green
        }

        return .secondary
    }

    private var currentText: String {
        store.currentDocument?.text ?? document.text
    }

    private var markdownHeadings: [MarkdownHeading] {
        guard document.kind == .markdown else { return [] }
        return MarkdownHTMLRenderer.tableOfContents(from: currentText)
    }

    private var isSearchActive: Bool {
        searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).count >= 2
    }

    private var searchMatchCount: Int {
        guard isSearchActive else { return 0 }
        return MarkdownHTMLRenderer.searchMatchCount(in: currentText, query: searchQuery)
    }

    private var isCurrentDocumentReadOnly: Bool {
        store.currentDocument?.isReadOnly ?? document.isReadOnly
    }

    private func schedulePreviewRefresh(_ text: String) {
        previewTask?.cancel()
        previewTask = Task {
            try? await Task.sleep(for: .milliseconds(250))
            guard !Task.isCancelled else { return }
            await MainActor.run {
                previewText = text
            }
        }
    }

    private func applyDefaultModeIfNeeded() {
        guard !didApplyDefaultMode else { return }
        didApplyDefaultMode = true

        layout.singlePane = settingsStore.settings.defaultEditorMode
    }

    private func exportHTML() {
        guard let document = store.currentDocument else { return }

        do {
            shareItem = ShareItem(url: try ExportService.htmlExportURL(for: document))
        } catch {
            store.errorMessage = "Could not export HTML: \(error.localizedDescription)"
        }
    }

    private func exportPDF() {
        guard let document = store.currentDocument else { return }

        do {
            shareItem = ShareItem(url: try ExportService.pdfExportURL(for: document))
        } catch {
            store.errorMessage = "Could not export PDF: \(error.localizedDescription)"
        }
    }
}

private struct ShareItem: Identifiable {
    let url: URL

    var id: URL { url }
}

private struct TableOfContentsView: View {
    let headings: [MarkdownHeading]
    let onSelect: (MarkdownHeading) -> Void

    @Environment(\.dismiss) private var dismiss

    var body: some View {
        List {
            if headings.isEmpty {
                ContentUnavailableView(
                    "No Headings",
                    systemImage: "list.bullet.indent",
                    description: Text("Add Markdown headings with #, ##, or ###.")
                )
            } else {
                ForEach(headings) { heading in
                    Button {
                        onSelect(heading)
                    } label: {
                        HStack(spacing: 10) {
                            Text(String(repeating: " ", count: max(0, heading.level - 1) * 2))
                                .monospaced()

                            Text(heading.title)
                                .lineLimit(2)

                            Spacer()

                            Text("H\(heading.level)")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .buttonStyle(.plain)
                }
            }
        }
        .navigationTitle("Contents")
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button("Done") {
                    dismiss()
                }
            }
        }
    }
}

struct EditorLayout {
    var singlePane: AppSettings.DefaultEditorMode
    private(set) var prefersSplit = true

    static func canSplit(width: CGFloat, isPad: Bool) -> Bool {
        isPad && width >= 640
    }

    func displayMode(canSplit: Bool) -> EditorDisplayMode {
        if canSplit && prefersSplit {
            return .split
        }
        return singlePane == .edit ? .editOnly : .previewOnly
    }

    mutating func select(_ mode: EditorDisplayMode) {
        prefersSplit = mode == .split
        switch mode {
        case .split: break
        case .editOnly: singlePane = .edit
        case .previewOnly: singlePane = .preview
        }
    }
}

enum EditorDisplayMode: String, CaseIterable, Identifiable {
    case split
    case editOnly
    case previewOnly

    var id: String { rawValue }

    var title: String {
        switch self {
        case .split: "Split"
        case .editOnly: "Edit Only"
        case .previewOnly: "Preview Only"
        }
    }

    var systemImage: String {
        switch self {
        case .split: "rectangle.split.2x1"
        case .editOnly: "pencil"
        case .previewOnly: "doc.richtext"
        }
    }
}
