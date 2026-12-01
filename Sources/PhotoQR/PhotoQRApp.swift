import AppKit
import PhotoQRCore
import SwiftUI
import UniformTypeIdentifiers

@main
struct PhotoQRApp: App {
    var body: some Scene {
        WindowGroup { Workspace().frame(minWidth: 760, minHeight: 530) }
    }
}

private enum Page: String, CaseIterable, Identifiable {
    case encode = "Encode", retrieve = "Retrieve", library = "Library", settings = "Settings"
    var id: Self { self }
    var icon: String {
        switch self {
        case .encode: "qrcode"
        case .retrieve: "qrcode.viewfinder"
        case .library: "photo.on.rectangle"
        case .settings: "gearshape"
        }
    }
}

private struct Retrieval: Identifiable {
    let id = UUID()
    let name: String
    var entry: Entry?
    var original: URL?
    var error: String?
}

@MainActor
private struct Workspace: View {
    @State private var page: Page? = .encode
    @State private var source: URL?
    @State private var output: URL?
    @State private var registry: Registry?
    @State private var running: Task<Void, Never>?
    @State private var status = ""
    @State private var successes = 0
    @State private var skipped = 0
    @State private var failures: [String] = []
    @State private var began = Date()
    @State private var rate = 0.0
    @State private var results: [Retrieval] = []
    @State private var entries: [Entry] = []
    @State private var search = ""
    @State private var restoreURL: URL?
    @State private var confirmRestore = false
    @State private var lastPreview: URL?
    @AppStorage("qrSize") private var size = 8.0
    @AppStorage("qrMargin") private var margin = 1.0
    @AppStorage("jpegQuality") private var quality = 95.0
    @AppStorage("recursive") private var recursive = true
    @AppStorage("workers") private var workers = 1

    var body: some View {
        NavigationSplitView {
            List(selection: $page) {
                if let url = Bundle.main.url(forResource: "PhotoQRLogo", withExtension: "png"),
                   let logo = NSImage(contentsOf: url) {
                    Image(nsImage: logo)
                        .resizable()
                        .scaledToFit()
                        .frame(maxWidth: .infinity)
                        .frame(height: 108)
                        .accessibilityLabel("PhotoQR")
                }
                ForEach(Page.allCases) { item in
                    Label(item.rawValue, systemImage: item.icon).tag(item)
                }
            }
            .navigationSplitViewColumnWidth(155)
        } detail: {
            VStack(alignment: .leading, spacing: 16) {
                Text((page ?? .encode).rawValue).font(.largeTitle.bold()).accessibilityAddTraits(.isHeader)
                Group {
                    switch page ?? .encode {
                    case .encode: encode
                    case .retrieve: retrieve
                    case .library: library
                    case .settings: preferences
                    }
                }
                if running != nil {
                    HStack {
                        ProgressView().controlSize(.small)
                        Button("Cancel") { running?.cancel() }
                    }
                }
                if !status.isEmpty { Text(status).foregroundStyle(.secondary).textSelection(.enabled) }
            }
            .padding(24)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
        .task {
            guard registry == nil else { return }
            do {
                let support = try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                                          appropriateFor: nil, create: true)
                registry = try Registry(url: support.appendingPathComponent("PhotoQR/Registry.sqlite"))
                try await refresh()
            } catch { status = error.localizedDescription }
        }
        .confirmationDialog("Replace the current registry?", isPresented: $confirmRestore, titleVisibility: .visible) {
            Button("Restore Registry", role: .destructive) {
                guard let restoreURL, let registry else { return }
                launch {
                    try await registry.restore(from: restoreURL)
                    results = []
                    try await refresh()
                }
            }
        } message: { Text("Restoring a backup replaces the PhotoQR IDs and locations in the current registry.") }
    }

    private var encode: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                folderRow("Source Folder", url: source) { source = choose(folders: true).first ?? source }
                    .dropDestination(for: URL.self) { urls, _ in
                        guard running == nil, let folder = urls.first,
                              (try? folder.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true else { return false }
                        source = folder
                        return true
                    }
                folderRow("Output Folder", url: output) { output = choose(folders: true).first ?? output }
                Button("Encode Photos", systemImage: "qrcode") {
                    guard let source, let output else { return }
                    batch(source, output: output)
                }
                .buttonStyle(.borderedProminent)
                .disabled(source == nil || output == nil || registry == nil || running != nil)
                Text("\(successes) succeeded · \(skipped) skipped · \(failures.count) errors · \(rate, specifier: "%.1f") photos/s")
                    .monospacedDigit()
                if let lastPreview { Thumbnail(url: lastPreview, limit: 480).frame(height: 200) }
                failureList
            }
        }
    }

    private var retrieve: some View {
        VStack(alignment: .leading) {
            Button("Choose QR Images", systemImage: "photo.badge.plus") { decode(choose(multiple: true)) }
                .disabled(registry == nil || running != nil)
            if results.isEmpty {
                ContentUnavailableView("Drop QR Images Here", systemImage: "qrcode.viewfinder",
                                       description: Text("Select shared photos or screenshots to find their originals."))
            } else {
                List(results) { item in
                    HStack {
                        if let url = item.original { Thumbnail(url: url, limit: 264).frame(width: 115, height: 85) }
                        VStack(alignment: .leading) {
                            Text(item.name).font(.headline)
                            if let error = item.error { Text(error).foregroundStyle(.secondary) }
                            if let original = item.original, let entry = item.entry {
                                Text(original.lastPathComponent)
                                HStack {
                                    Button("Reveal in Finder") {
                                        launch {
                                            let verified = try await LocalStorageProvider().resolve(entry)
                                            NSWorkspace.shared.activateFileViewerSelecting([verified])
                                        }
                                    }
                                    Button("Export Original") {
                                        guard let destination = choose(folders: true).first else { return }
                                        launch { try await LocalStorageProvider().copy(entry, to: destination) }
                                    }
                                }.buttonStyle(.borderless).disabled(running != nil)
                            }
                        }
                    }
                }
            }
        }
        .dropDestination(for: URL.self) { urls, _ in
            guard registry != nil, running == nil, !urls.isEmpty else { return false }
            decode(urls)
            return true
        }
    }

    private var library: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                TextField("Search by filename or ID", text: $search)
                Button("Reindex Folder") {
                    guard let folder = choose(folders: true).first else { return }
                    batch(folder, output: nil)
                }.disabled(registry == nil || running != nil)
            }
            List(entries.filter { entry in
                search.isEmpty || entry.id.localizedCaseInsensitiveContains(search.replacingOccurrences(of: "-", with: "")) ||
                    entry.locations.contains { $0.lastPathComponent.localizedCaseInsensitiveContains(search) }
            }) { entry in
                HStack(alignment: .top) {
                    if let url = entry.locations.first {
                        Thumbnail(url: url, limit: 128, verifiedEntry: entry).frame(width: 60, height: 48)
                    }
                    VStack(alignment: .leading) {
                        Text(entry.locations.first?.lastPathComponent ?? entry.id).font(.headline)
                        Text(entry.id).font(.system(.caption, design: .monospaced)).textSelection(.enabled)
                        DisclosureGroup("\(entry.locations.count) registered locations") {
                            ForEach(entry.locations, id: \.self) { url in
                                Text(url.path).textSelection(.enabled)
                            }
                        }
                    }
                }
            }
            failureList
        }
    }

    private var preferences: some View {
        VStack(alignment: .leading, spacing: 12) {
            controls
            Divider()
            HStack {
                Button("Back Up Registry") {
                    let panel = NSSavePanel()
                    panel.nameFieldStringValue = "PhotoQR-backup.sqlite"
                    guard panel.runModal() == .OK, let url = panel.url, let registry else { return }
                    launch { try await registry.backup(to: url) }
                }
                Button("Restore Registry…") {
                    restoreURL = choose().first
                    confirmRestore = restoreURL != nil
                }
            }.disabled(registry == nil || running != nil)
            Spacer()
        }
    }

    private var controls: some View {
        VStack(alignment: .leading) {
            numeric("QR Width", value: $size, range: 4...40)
            numeric("Edge Margin", value: $margin, range: 0...10)
            numeric("JPEG Quality", value: $quality, range: 50...100)
            Toggle("Include subfolders", isOn: $recursive)
            Stepper("Concurrent photos · \(workers)", value: $workers, in: 1...4)
        }.disabled(running != nil)
    }

    private var failureList: some View {
        ForEach(Array(failures.enumerated()), id: \.offset) { _, failure in
            Text(failure).font(.caption).foregroundStyle(.red).textSelection(.enabled)
        }
    }

    private func numeric(_ label: String, value: Binding<Double>, range: ClosedRange<Double>) -> some View {
        Slider(value: value, in: range, step: 1) { Text(label) }
            .accessibilityValue("\(Int(value.wrappedValue)) percent")
            .overlay(alignment: .trailing) { Text("\(Int(value.wrappedValue))%").monospacedDigit().offset(x: 45) }
            .padding(.trailing, 48)
    }

    private func folderRow(_ title: String, url: URL?, action: @escaping () -> Void) -> some View {
        HStack {
            Button(title, systemImage: "folder", action: action).disabled(running != nil)
            Text(url?.path ?? "Choose a folder").foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
        }
    }

    private func choose(folders: Bool = false, multiple: Bool = false) -> [URL] {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = folders
        panel.canChooseFiles = !folders
        panel.allowsMultipleSelection = multiple
        if multiple { panel.allowedContentTypes = [.image] }
        return panel.runModal() == .OK ? panel.urls : []
    }

    private func launch(_ action: @escaping @MainActor () async throws -> Void) {
        guard running == nil else { return }
        status = ""
        running = Task {
            defer { running = nil }
            do {
                try await action()
                if status.isEmpty { status = "Complete" }
            } catch is CancellationError {
                status = "Cancelled"
            } catch {
                status = error.localizedDescription
            }
        }
    }

    private func refresh() async throws {
        if let registry { entries = try await registry.entries() }
    }

    private func batch(_ source: URL, output: URL?) {
        guard let registry else { return }
        var settings = ExportSettings()
        settings.size = size
        settings.margin = margin
        settings.quality = quality
        settings.recursive = recursive
        settings.workers = workers
        successes = 0
        skipped = 0
        rate = 0
        failures = []
        lastPreview = nil
        began = Date()
        launch {
            do {
                try await Batch.run(source: source, output: output, settings: settings, registry: registry, report: record)
            } catch {
                try? await refresh()
                throw error
            }
            try await refresh()
            if output == nil { status = "\(successes) matched · \(skipped) skipped · \(failures.count) errors" }
        }
    }

    @Sendable private func record(_ file: URL, _ result: BatchResult) async {
        switch result {
        case .success(let exported):
            successes += 1
            if lastPreview == nil { lastPreview = exported }
        case .skipped: skipped += 1
        case .failure(let error): failures.append(file.lastPathComponent + " — " + error)
        }
        rate = Double(successes) / max(0.01, Date().timeIntervalSince(began))
    }

    private func decode(_ urls: [URL]) {
        guard let registry, !urls.isEmpty else { return }
        results = []
        launch {
            for url in urls {
                try Task.checkCancellation()
                let name = url.lastPathComponent
                do {
                    let ids = try await decodeImage(url)
                    for id in ids {
                        do {
                            let entry = try await registry.entry(id)
                            let original = try await LocalStorageProvider().resolve(entry)
                            results.append(Retrieval(name: name, entry: entry, original: original))
                        } catch is CancellationError { throw CancellationError() }
                        catch { results.append(Retrieval(name: name, error: error.localizedDescription)) }
                    }
                } catch is CancellationError { throw CancellationError() }
                catch { results.append(Retrieval(name: name, error: error.localizedDescription)) }
            }
        }
    }
}

private func decodeImage(_ url: URL) async throws -> [String] { try PhotoQRCodec.decode(url) }

private func loadThumbnail(_ url: URL, limit: Int, entry: Entry?) async throws -> CGImage {
    let verified: URL
    if let entry { verified = try await LocalStorageProvider().resolve(entry) } else { verified = url }
    return try PhotoQRCodec.thumbnail(verified, limit: limit)
}

private struct Thumbnail: View {
    let url: URL
    let limit: Int
    var verifiedEntry: Entry? = nil
    @State private var image: CGImage?
    var body: some View {
        Group {
            if let image { Image(decorative: image, scale: 1).resizable().scaledToFit() }
            else { Image(systemName: "photo").foregroundStyle(.secondary) }
        }.task(id: url) {
            image = nil
            image = try? await loadThumbnail(url, limit: limit, entry: verifiedEntry)
        }
    }
}
