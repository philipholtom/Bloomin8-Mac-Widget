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
    @Published var ignoredCount = 0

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
        ignoredCount = store.ignoredCount()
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

    func ignorePerson(_ id: Int64) {
        try? openStore()?.ignorePerson(id)
        reload()
    }

    func ignore(faces: [Int64]) {
        try? openStore()?.ignore(faceIDs: faces)
        reload()
    }

    func restore(faces: [Int64]) {
        guard let store = openStore() else { return }
        try? store.restore(faceIDs: faces)
        _ = try? FaceGrouper.group(store)
        reload()
    }

    func setCover(person: Int64, face: Int64) {
        try? openStore()?.setCover(person: person, faceID: face)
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
    @State private var showIgnored = false
    @State private var groupToIgnore: PersonSummary?

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            Divider()
            if !model.isSupported {
                unsupported
            } else if showIgnored {
                IgnoredFacesView(model: model, onBack: { showIgnored = false })
            } else if let id = selected, let person = model.people.first(where: { $0.id == id }) {
                PersonDetailView(model: model, controller: controller, person: person, others: model.people.filter { $0.id != id }, onBack: { selected = nil })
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
                    if model.ignoredCount > 0 {
                        Button("Ignored (\(model.ignoredCount))") { selected = nil; showIgnored = true }
                    }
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
        .confirmationDialog("Ignore this group?", isPresented: Binding(get: { groupToIgnore != nil }, set: { if !$0 { groupToIgnore = nil } })) {
            Button("Ignore \(groupToIgnore?.photoCount ?? 0) Photos' Faces", role: .destructive) {
                if let group = groupToIgnore { model.ignorePerson(group.id) }
                groupToIgnore = nil
            }
        } message: {
            Text("\(groupToIgnore?.name.map { "“\($0)” and their name will be removed. " } ?? "")These faces won't be grouped again. You can bring them back from Ignored.")
        }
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
                        .contextMenu {
                            Button("Open") { selected = person.id }
                            Divider()
                            Button("Ignore This Group…", role: .destructive) { groupToIgnore = person }
                        }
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

/// One photo of a person, and which of its faces are theirs.
private struct PersonPhoto: Hashable {
    let path: String
    let faceIDs: [Int64]
}

/// One person: their name, their photos, showing them on the frame, and fixing mistakes.
struct PersonDetailView: View {
    @ObservedObject var model: PeopleModel
    @ObservedObject var controller: PhotoController
    let person: PersonSummary
    let others: [PersonSummary]
    let onBack: () -> Void

    @State private var name = ""
    @State private var photos: [PersonPhoto] = []
    @State private var selectedPath: String?
    @State private var showRandomPicker = false
    @State private var isSending = false
    @State private var confirmIgnore = false

    private var displayName: String { (person.name?.isEmpty == false ? person.name! : "this person") }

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
                Button("Ignore Group…", role: .destructive) { confirmIgnore = true }
            }
            .padding(.horizontal, 16).padding(.top, 12)

            HStack(spacing: 10) {
                Button { showRandomPicker = true } label: { Label("Random Photo of \(person.name ?? "Them")", systemImage: "shuffle") }
                    .buttonStyle(.borderedProminent)
                    .disabled(controller.isBusy || photos.isEmpty)
                Button { sendSelected() } label: { Label("Show Selected on Frame", systemImage: "rectangle.on.rectangle") }
                    .disabled(selectedPath == nil || controller.isBusy || isSending)
                Text("\(person.photoCount) photos").font(.caption).foregroundStyle(.secondary)
                Spacer()
            }
            .padding(.horizontal, 16)
            Text("Click a photo to select it; double-click to open it; right-click to choose the picture, ignore it or say it\u{2019}s not them. A name applies to every photo here, so merge groups of the same person before naming, and use “Not \(displayName)” on any that are wrong.")
                .font(.caption).foregroundStyle(.secondary).padding(.horizontal, 16)

            ScrollView {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 130), spacing: 8)], spacing: 8) {
                    ForEach(photos, id: \.self) { photo in
                        PhotoTile(path: photo.path, isSelected: selectedPath == photo.path)
                            // Tap gestures, not Buttons: Buttons in a lazy grid drop clicks on this SDK.
                            .onTapGesture(count: 2) { NSWorkspace.shared.open(URL(fileURLWithPath: photo.path)) }
                            .onTapGesture { selectedPath = photo.path }
                            .contextMenu {
                                Button("Show on Frame") { send(photo.path) }
                                Button("Reveal in Finder") { NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: photo.path)]) }
                                Button("Use as Picture for \(person.name ?? "This Group")") {
                                    if let face = photo.faceIDs.first { model.setCover(person: person.id, face: face) }
                                }
                                Divider()
                                Button("Not \(displayName)") { reject(photo) }
                                Button("Ignore This Face") { ignore(photo) }
                            }
                    }
                }
                .padding(16)
            }
        }
        .confirmationDialog("Ignore this group?", isPresented: $confirmIgnore) {
            Button("Ignore Group", role: .destructive) { model.ignorePerson(person.id); onBack() }
        } message: {
            Text("These faces won't be grouped again\(person.name == nil ? "" : ", and the name will be removed"). You can bring them back from Ignored.")
        }
        .onAppear { name = person.name ?? ""; loadPhotos() }
        .onChange(of: person.photoCount) { _ in loadPhotos() }
        .sheet(isPresented: $showRandomPicker) {
            LocalFolderCandidatePickerSheet(controller: controller,
                                            source: .people(photos.map { URL(fileURLWithPath: $0.path) }, name: person.name ?? "this person"))
        }
    }

    private func loadPhotos() {
        let faces = model.openStore()?.faces(ofPerson: person.id) ?? []
        let grouped = Dictionary(grouping: faces, by: \.path)
        photos = grouped.map { PersonPhoto(path: $0.key, faceIDs: $0.value.map(\.id)) }.sorted { $0.path < $1.path }
        if let selectedPath, !photos.contains(where: { $0.path == selectedPath }) { self.selectedPath = nil }
    }

    /// Takes the photo's faces out of this person, and puts them with whoever they do match.
    private func reject(_ photo: PersonPhoto) {
        guard let store = model.openStore() else { return }
        try? store.reject(faceIDs: photo.faceIDs, from: person.id)
        _ = try? FaceGrouper.group(store)
        model.reload()
        loadPhotos()
    }

    private func ignore(_ photo: PersonPhoto) {
        model.ignore(faces: photo.faceIDs)
        loadPhotos()
    }

    private func sendSelected() { if let selectedPath { send(selectedPath) } }

    /// The same preview-render-and-send the Browse Files screen uses.
    private func send(_ path: String) {
        guard !isSending else { return }
        isSending = true
        Task {
            controller.prepareBrowsedImage(url: URL(fileURLWithPath: path))
            while controller.localFolderCandidates.isEmpty && controller.isBusy {
                try? await Task.sleep(nanoseconds: 100_000_000)
            }
            if let candidate = controller.localFolderCandidates.first {
                await controller.confirmLocalFolderCandidate(candidate)
                controller.cancelLocalFolderCandidate()
            }
            isSending = false
        }
    }
}

private struct PhotoTile: View {
    let path: String
    var isSelected = false
    @State private var image: NSImage?
    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 6).fill(Color.gray.opacity(0.12))
            if let image { Image(nsImage: image).resizable().aspectRatio(contentMode: .fill) }
        }
        .frame(height: 130)
        .clipShape(RoundedRectangle(cornerRadius: 6))
        .overlay(RoundedRectangle(cornerRadius: 6).stroke(Color.accentColor, lineWidth: isSelected ? 3 : 0))
        .contentShape(Rectangle())
        .task { image = await ThumbnailStore.shared.thumbnail(for: URL(fileURLWithPath: path), maxPixelSize: 320) }
    }
}

/// Faces set aside: strangers, wrong detections, anything not wanted. Restore to bring any back.
struct IgnoredFacesView: View {
    @ObservedObject var model: PeopleModel
    let onBack: () -> Void
    @State private var faces: [StoredFace] = []
    @State private var selection: Set<Int64> = []

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Button { onBack() } label: { Label("People", systemImage: "chevron.left") }
                Text("Ignored faces").font(.headline)
                Spacer()
                Button("Select All") { selection = Set(faces.map(\.id)) }.disabled(faces.isEmpty)
                Button("Restore \(selection.isEmpty ? "" : "\(selection.count) ")Selected") {
                    model.restore(faces: Array(selection))
                    selection = []
                    load()
                    if faces.isEmpty { onBack() }
                }
                .buttonStyle(.borderedProminent).disabled(selection.isEmpty)
            }
            .padding(.horizontal, 16).padding(.top, 12)
            Text("These faces are left out of every group. Click to select, then Restore to put them back in.")
                .font(.caption).foregroundStyle(.secondary).padding(.horizontal, 16)
            ScrollView {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 90), spacing: 10)], spacing: 10) {
                    ForEach(faces) { face in
                        FaceCircle(model: model, faceID: face.id, size: 80)
                            .overlay(Circle().stroke(Color.accentColor, lineWidth: selection.contains(face.id) ? 4 : 0))
                            .contentShape(Circle())
                            .onTapGesture {
                                if selection.contains(face.id) { selection.remove(face.id) } else { selection.insert(face.id) }
                            }
                    }
                }
                .padding(16)
            }
        }
        .onAppear { load() }
    }

    private func load() { faces = model.openStore()?.ignoredFaces() ?? [] }
}
