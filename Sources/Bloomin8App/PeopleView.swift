import Bloomin8Core
import Bloomin8Faces
import AppKit
import SwiftUI

/// Owns the people catalog and the scan for the People screen.
@MainActor
final class PeopleModel: ObservableObject {
    @Published var people: [PersonSummary] = []
    @Published var progress: FaceScanner.Progress?
    @Published var isScanning = false
    @Published var message: String?
    @Published var photosScanned = 0

    let isSupported = FaceEngine.isSupportedPlatform
    private var store: PeopleStore?
    private var task: Task<Void, Never>?

    func openStore() -> PeopleStore? {
        if let store { return store }
        do {
            store = try PeopleStore()
        } catch {
            message = error.localizedDescription
        }
        return store
    }

    func reload() {
        guard let store = openStore() else { return }
        people = store.people()
        photosScanned = store.scannedPhotoCount()
    }

    func scan(folder: String) {
        guard !isScanning, let store = openStore(), let resources = FaceEngine.resourcesURL() else { return }
        let trimmed = folder.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { message = "Choose a photo folder in Settings first."; return }
        message = nil
        isScanning = true
        progress = nil
        task = Task {
            let scanner = FaceScanner(store: store, resources: resources)
            do {
                try await scanner.scan(folder: URL(fileURLWithPath: trimmed, isDirectory: true)) { [weak self] update in
                    Task { @MainActor in
                        self?.progress = update
                        if update.scanned % 25 == 0 || update.finished { self?.reload() }
                    }
                }
            } catch {
                message = error.localizedDescription
            }
            isScanning = false
            reload()
        }
    }

    func cancel() { task?.cancel() }

    func rename(_ id: Int64, to name: String) {
        try? openStore()?.rename(person: id, to: name)
        reload()
    }

    func merge(_ from: Int64, into: Int64) {
        try? openStore()?.merge(from, into: into)
        reload()
    }

    func deleteAll() {
        try? openStore()?.deleteAll()
        reload()
    }
}

/// People found in the photos, grouped by face. Everything is worked out on
/// this Mac; a separate helper process does the face work and is shut out of
/// the network by the system before it starts.
struct PeopleView: View {
    @ObservedObject var settings: AppSettings
    @ObservedObject var controller: PhotoController
    @StateObject private var model = PeopleModel()
    @State private var selected: Int64?
    @State private var confirmDelete = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            Divider()
            if !model.isSupported {
                unsupported
            } else if let id = selected, let person = model.people.first(where: { $0.id == id }) {
                PersonDetailView(model: model, person: person, others: model.people.filter { $0.id != id }, onBack: { selected = nil })
            } else {
                grid
            }
        }
        .onAppear { model.reload() }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("People").font(.title2.bold())
                Spacer()
                if model.isScanning {
                    Button("Stop") { model.cancel() }
                } else {
                    Button(model.photosScanned == 0 ? "Scan Local Folder" : "Scan for New Photos") {
                        model.scan(folder: settings.randomFolderPath)
                    }
                    .disabled(!model.isSupported)
                    Menu {
                        Button("Delete All Face Data…", role: .destructive) { confirmDelete = true }
                    } label: { Image(systemName: "ellipsis.circle") }
                    .menuStyle(.borderlessButton).fixedSize()
                }
            }
            if let progress = model.progress, model.isScanning {
                ProgressView(value: Double(progress.scanned), total: Double(max(1, progress.total)))
                Text("\(progress.scanned) of \(progress.total) photos · \(progress.faces) faces found")
                    .font(.caption).foregroundStyle(.secondary)
            } else {
                Text(model.photosScanned == 0
                     ? "Finds the faces in your local photo folder and groups them by person, then you name each one. Nothing leaves this Mac."
                     : "\(model.photosScanned) photos scanned · \(model.people.count) people")
                    .font(.caption).foregroundStyle(.secondary)
            }
            if let message = model.message { Text(message).font(.caption).foregroundStyle(.orange) }
        }
        .padding(16)
        .confirmationDialog("Delete all face data?", isPresented: $confirmDelete) {
            Button("Delete Face Data", role: .destructive) { model.deleteAll(); selected = nil }
        } message: {
            Text("Removes every scanned face and every name. Your photos aren't touched.")
        }
    }

    private var unsupported: some View {
        VStack(spacing: 8) {
            Image(systemName: "person.crop.circle.badge.xmark").font(.largeTitle).foregroundStyle(.secondary)
            Text("People needs an Apple Silicon Mac running macOS 14 or later.").foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var grid: some View {
        ScrollView {
            if model.people.isEmpty {
                Text(model.isScanning ? "Looking for faces…" : "No people yet. Scan your photo folder to start.")
                    .foregroundStyle(.secondary).frame(maxWidth: .infinity).padding(40)
            } else {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 150), spacing: 16)], spacing: 20) {
                    ForEach(model.people) { person in
                        VStack(spacing: 6) {
                            FaceCircle(model: model, faceID: person.coverFaceID, size: 110)
                            Text(person.name ?? "Unnamed").font(.callout.weight(.medium))
                                .foregroundStyle(person.name == nil ? .secondary : .primary).lineLimit(1)
                            Text("\(person.photoCount) photos").font(.caption).foregroundStyle(.secondary)
                        }
                        .contentShape(Rectangle())
                        // A plain tap gesture, not a Button: Buttons in a lazy grid drop clicks on this SDK.
                        .onTapGesture { selected = person.id }
                    }
                }
                .padding(16)
            }
        }
    }
}

/// A round picture of one face.
struct FaceCircle: View {
    @ObservedObject var model: PeopleModel
    let faceID: Int64?
    let size: CGFloat
    @State private var image: NSImage?

    var body: some View {
        ZStack {
            Circle().fill(Color.gray.opacity(0.15))
            if let image {
                Image(nsImage: image).resizable().aspectRatio(contentMode: .fill)
            } else {
                Image(systemName: "person.fill").font(.system(size: size * 0.4)).foregroundStyle(.tertiary)
            }
        }
        .frame(width: size, height: size)
        .clipShape(Circle())
        .task(id: faceID) {
            guard let faceID, let face = model.openStore()?.face(id: faceID) else { image = nil; return }
            image = await Task.detached(priority: .utility) { FaceThumbnail.image(for: face, size: size * 2) }.value
        }
    }
}

/// One person: their name, their photos, and merging.
struct PersonDetailView: View {
    @ObservedObject var model: PeopleModel
    let person: PersonSummary
    let others: [PersonSummary]
    let onBack: () -> Void

    @State private var name = ""
    @State private var photos: [String] = []

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 14) {
                Button { onBack() } label: { Label("People", systemImage: "chevron.left") }
                FaceCircle(model: model, faceID: person.coverFaceID, size: 56)
                TextField("Name", text: $name, prompt: Text("Name this person"))
                    .textFieldStyle(.roundedBorder).frame(maxWidth: 260)
                    .onSubmit { model.rename(person.id, to: name) }
                Button("Save Name") { model.rename(person.id, to: name) }
                    .disabled(name.trimmingCharacters(in: .whitespaces) == (person.name ?? ""))
                Spacer()
                Menu("Merge Into…") {
                    ForEach(others.prefix(40)) { other in
                        Button(other.name ?? "Unnamed · \(other.photoCount) photos") {
                            model.merge(person.id, into: other.id)
                            onBack()
                        }
                    }
                }
                .menuStyle(.borderlessButton).fixedSize().disabled(others.isEmpty)
            }
            .padding(.horizontal, 16).padding(.top, 12)
            Text("\(person.photoCount) photos. A name applies to every photo here, so merge groups of the same person before naming. Removing a wrong photo isn't built yet.")
                .font(.caption).foregroundStyle(.secondary).padding(.horizontal, 16)
            ScrollView {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 130), spacing: 8)], spacing: 8) {
                    ForEach(photos, id: \.self) { path in
                        PhotoTile(path: path)
                            .onTapGesture(count: 2) { NSWorkspace.shared.open(URL(fileURLWithPath: path)) }
                    }
                }
                .padding(16)
            }
        }
        .onAppear {
            name = person.name ?? ""
            photos = Array(Set(model.openStore()?.faces(ofPerson: person.id).map(\.path) ?? [])).sorted()
        }
    }
}

private struct PhotoTile: View {
    let path: String
    @State private var image: NSImage?
    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 6).fill(Color.gray.opacity(0.12))
            if let image { Image(nsImage: image).resizable().aspectRatio(contentMode: .fill) }
        }
        .frame(height: 130)
        .clipShape(RoundedRectangle(cornerRadius: 6))
        .contentShape(Rectangle())
        .task { image = await ThumbnailStore.shared.thumbnail(for: URL(fileURLWithPath: path), maxPixelSize: 320) }
    }
}
