import Foundation
import SwiftUI
import UniformTypeIdentifiers

@MainActor
final class DocumentStore: ObservableObject {
    enum SaveState: Equatable {
        case idle
        case pending
        case saving
        case saved(Date)
        case readOnly
        case failed(String)

        var label: String {
            switch self {
            case .idle:
                return "Ready"
            case .pending:
                return "Waiting"
            case .saving:
                return "Saving..."
            case .saved:
                return "Saved"
            case .readOnly:
                return "Read Only"
            case .failed:
                return "Save failed"
            }
        }
    }

    @Published private(set) var currentDocument: EditableDocument?
    @Published var recentDocuments: [RecentDocument] = []
    @Published var saveState: SaveState = .idle
    @Published var errorMessage: String?
    @Published var unavailableRecentDocument: RecentDocument?

    private let recentDocumentsKey = "recentDocuments"
    private let lastActiveAtKey = "lastActiveAt"
    private let userDefaults: UserDefaults
    private var saveTask: Task<Void, Never>?
    private var activeSecurityURL: URL?

    init(userDefaults: UserDefaults = .standard) {
        self.userDefaults = userDefaults
        loadRecentDocuments()
    }

    deinit {
        activeSecurityURL?.stopAccessingSecurityScopedResource()
        saveTask?.cancel()
    }

    func open(url: URL) {
        guard let kind = DocumentKind.kind(for: url) else {
            errorMessage = "Unsupported file type. Choose .md, .markdown, .html, .htm, or .txt."
            return
        }

        do {
            try switchDocument(to: url, kind: kind)
        } catch {
            errorMessage = "Could not open \(url.lastPathComponent): \(error.localizedDescription)"
        }
    }

    func openIncomingURL(_ url: URL) {
        open(url: url)
        markAppActive()
    }

    func reopen(_ recentDocument: RecentDocument, showsUnavailableAlert: Bool = true) {
        var isStale = false

        do {
            let url = try URL(
                resolvingBookmarkData: recentDocument.bookmark,
                options: [],
                relativeTo: nil,
                bookmarkDataIsStale: &isStale
            )

            guard let kind = DocumentKind.kind(for: url) else {
                throw CocoaError(.fileReadUnsupportedScheme)
            }

            try switchDocument(to: url, kind: kind)
        } catch {
            if showsUnavailableAlert {
                unavailableRecentDocument = recentDocument
            }
        }
    }

    func createNewDocument(kind: DocumentKind) {
        guard saveImmediately() else { return }

        do {
            let directory = try FileManager.default.url(
                for: .documentDirectory,
                in: .userDomainMask,
                appropriateFor: nil,
                create: true
            )
            let url = try NewDocumentService.createDocument(kind: kind, in: directory)
            open(url: url)
        } catch {
            errorMessage = "Could not create \(kind.displayName) document: \(error.localizedDescription)"
        }
    }

    func removeRecentDocument(_ recentDocument: RecentDocument) {
        recentDocuments.removeAll { $0.id == recentDocument.id }
        persistRecentDocuments()

        if unavailableRecentDocument?.id == recentDocument.id {
            unavailableRecentDocument = nil
        }
    }

    func openSample(_ sample: SampleDocumentService.Sample) {
        do {
            let url = try SampleDocumentService.sampleURL(for: sample)
            open(url: url)
        } catch {
            errorMessage = "Could not open \(sample.title): \(error.localizedDescription)"
        }
    }

    func openSample(id: String) {
        guard let sample = SampleDocumentService.sample(with: id) else {
            errorMessage = "Sample document not found."
            return
        }

        openSample(sample)
    }

    func restoreMostRecentDocumentIfRecentlyActive(maxIdleInterval: TimeInterval) {
        guard currentDocument == nil else { return }
        guard let lastActiveAt = userDefaults.object(forKey: lastActiveAtKey) as? Date else { return }
        guard Date().timeIntervalSince(lastActiveAt) <= maxIdleInterval else { return }
        guard let recentDocument = recentDocuments.first else { return }

        reopen(recentDocument, showsUnavailableAlert: false)
    }

    func markAppActive() {
        userDefaults.set(Date(), forKey: lastActiveAtKey)
    }

    func updateText(_ text: String) {
        guard var document = currentDocument else { return }
        guard !document.isReadOnly else { return }
        document.text = text
        document.isModified = true
        currentDocument = document
        scheduleAutosave(for: document.id)
    }

    func setCurrentDocumentReadOnly(_ isReadOnly: Bool) {
        if isReadOnly && !saveImmediately() { return }

        guard var document = currentDocument, document.isReadOnly != isReadOnly else { return }
        document.isReadOnly = isReadOnly
        currentDocument = document
        saveState = isReadOnly ? .readOnly : .saved(.now)
    }

    private func saveImmediately() -> Bool {
        saveTask?.cancel()
        saveTask = nil
        guard let documentID = currentDocument?.id else { return true }
        return saveDocument(id: documentID)
    }

    private func scheduleAutosave(for documentID: UUID) {
        saveTask?.cancel()
        saveState = .pending

        saveTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(800))
            guard !Task.isCancelled else { return }
            _ = self?.saveDocument(id: documentID)
        }
    }

    private func saveDocument(id: UUID) -> Bool {
        guard var document = currentDocument, document.id == id, document.isModified else { return true }
        saveState = .saving

        do {
            try document.text.write(to: document.url, atomically: true, encoding: .utf8)
            document.isModified = false
            currentDocument = document
            saveState = .saved(.now)
            remember(url: document.url, kind: document.kind)
            return true
        } catch {
            saveState = .failed(error.localizedDescription)
            errorMessage = "Could not save \(document.fileName): \(error.localizedDescription)"
            return false
        }
    }

    private func switchDocument(to url: URL, kind: DocumentKind) throws {
        guard saveImmediately() else { return }

        let didStartAccessing = url.startAccessingSecurityScopedResource()
        do {
            let document = try loadDocument(url: url, kind: kind)
            activeSecurityURL?.stopAccessingSecurityScopedResource()
            activeSecurityURL = didStartAccessing ? url : nil
            currentDocument = document
            saveState = document.isReadOnly ? .readOnly : .saved(.now)
            remember(url: url, kind: kind)
        } catch {
            if didStartAccessing {
                url.stopAccessingSecurityScopedResource()
            }
            throw error
        }
    }

    private func loadDocument(url: URL, kind: DocumentKind) throws -> EditableDocument {
        let text = try String(contentsOf: url, encoding: .utf8)
        return EditableDocument(url: url, kind: kind, text: text, isReadOnly: !isAppManagedDocument(url))
    }

    private func isAppManagedDocument(_ url: URL) -> Bool {
        guard let documentsURL = try? FileManager.default.url(
            for: .documentDirectory,
            in: .userDomainMask,
            appropriateFor: nil,
            create: false
        ) else {
            return false
        }

        let documentPath = url.standardizedFileURL.path
        let appDocumentsPath = documentsURL.standardizedFileURL.path
        return documentPath == appDocumentsPath || documentPath.hasPrefix(appDocumentsPath + "/")
    }

    private func remember(url: URL, kind: DocumentKind) {
        do {
            let bookmark = try url.bookmarkData(options: [], includingResourceValuesForKeys: nil, relativeTo: nil)
            let item = RecentDocument(bookmark: bookmark, fileName: url.lastPathComponent, kind: kind, lastOpenedAt: .now)
            recentDocuments.removeAll { $0.fileName == item.fileName && $0.kind == item.kind }
            recentDocuments.insert(item, at: 0)
            recentDocuments = Array(recentDocuments.prefix(12))
            persistRecentDocuments()
        } catch {
            errorMessage = "Opened file, but could not remember it for later: \(error.localizedDescription)"
        }
    }

    private func loadRecentDocuments() {
        guard let data = userDefaults.data(forKey: recentDocumentsKey) else { return }
        do {
            recentDocuments = try JSONDecoder().decode([RecentDocument].self, from: data)
        } catch {
            recentDocuments = []
        }
    }

    private func persistRecentDocuments() {
        do {
            let data = try JSONEncoder().encode(recentDocuments)
            userDefaults.set(data, forKey: recentDocumentsKey)
        } catch {
            errorMessage = "Could not save recent documents."
        }
    }
}
