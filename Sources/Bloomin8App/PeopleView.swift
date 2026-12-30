import Bloomin8Core
import Bloomin8Faces
import AppKit
import Combine
import SwiftUI

/// The frame stopped answering partway through a scan.
struct FrameScanStopped: LocalizedError {
    let done: Int, galleryName: String
    var errorDescription: String? {
        "The frame stopped answering (it may have gone to sleep) in “\(galleryName)”. \(done) pictures were fetched and scanned so far. Wake the frame and scan again to carry on from here."
    }
}

/// A run fetched as many pictures as it is allowed to; the rest wait for the next run.
struct FrameScanPaused: LocalizedError {
    let done: Int
    var errorDescription: String? {
        "Fetched and scanned \(done) pictures, then paused to let the frame rest. Choose Fetch More Photos from the Frame again later to carry on."
    }
}

/// A photo opened in the face inspector.
struct InspectTarget: Identifiable {
    let id = UUID()
    let url: URL
    let source: String
}

/// Owns the people catalog and the scans for the People screen. One shared
/// instance, so photos dropped into the app are picked up wherever you are.
@MainActor
final class PeopleModel: ObservableObject {
    static let shared = PeopleModel()

    @Published var people: [PersonSummary] = []
    @Published var suggestions: [MergeSuggestion] = []
    @Published var progress: FaceScanner.Progress?
    @Published var isScanning = false
    @Published var phase = ""
    @Published var message: String?
    @Published var photosScanned = 0
    @Published var ignoredCount = 0

    let isSupported = FaceEngine.isSupportedPlatform
    private var store: PeopleStore?
    private var task: Task<Void, Never>?
    private var pendingScans: [(url: URL, source: String)] = []
    private var drainTask: Task<Void, Never>?

    /// Set once People has been used. Until then the app saves nothing extra and scans nothing.
    private static let enabledKey = "peopleEnabled"
    private var isEnabled: Bool { UserDefaults.standard.bool(forKey: Self.enabledKey) }

    /// A catalog handle for the rendering threads (the store locks internally).
    nonisolated(unsafe) static let captionStore: PeopleStore? = try? PeopleStore()

    func openStore() -> PeopleStore? {
        if let store { return store }
        do {
            store = try PeopleStore()
            store?.setHidden(sources: lastHiddenSources, pathPrefixes: lastHiddenPrefixes)
        } catch {
            message = error.localizedDescription
        }
        return store
    }

    func reload() {
        guard let store = openStore() else { return }
        people = store.people()
        suggestions = store.mergeSuggestions()
        photosScanned = store.scannedPhotoCount()
        ignoredCount = store.ignoredCount()
    }

    private func report(_ update: FaceScanner.Progress) {
        progress = update
        if update.scanned % 25 == 0 || update.finished { reload() }
    }

    /// Runs `work` as the one scan in progress.
    private func run(phase: String, _ work: @escaping (FaceScanner) async throws -> Void) {
        guard !isScanning else { message = "A scan is already running."; return }
        guard let store = openStore(), let resources = FaceEngine.resourcesURL() else { return }
        message = nil
        UserDefaults.standard.set(true, forKey: Self.enabledKey)
        isScanning = true
        progress = nil
        self.phase = phase
        task = Task {
            let scanner = FaceScanner(store: store, resources: resources)
            do { try await work(scanner) } catch { message = error.localizedDescription }
            isScanning = false
            self.phase = ""
            reload()
            drainPending()
        }
    }

    /// Just one folder (a folder inside the local library); nothing else is forgotten.
    func scanFolder(_ url: URL) {
        run(phase: "Scanning “\(url.lastPathComponent)”") { [weak self] scanner in
            try await scanner.scan(folder: url, forgetMissing: false) { update in
                Task { @MainActor in self?.report(update) }
            }
        }
    }

    func scanLocal(folder: String) {
        let trimmed = folder.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { message = "Choose a photo folder in Settings first."; return }
        run(phase: "Scanning the local folder") { [weak self] scanner in
            try await scanner.scan(folder: URL(fileURLWithPath: trimmed, isDirectory: true)) { update in
                Task { @MainActor in self?.report(update) }
            }
        }
    }

    /// Photos on the active frame, a gallery at a time (all of them, or just `galleries`). Each
    /// picture is fetched once and kept as an upright copy; each batch is scanned as soon as it
    /// arrives, so people appear early and stopping loses nothing.
    func scanFrame(controller: PhotoController, galleries only: [String]? = nil) {
        let profile = controller.settings.activeFrameProfileID
        guard !controller.settings.deviceIP.trimmingCharacters(in: .whitespaces).isEmpty else {
            message = "Set the frame's IP address first."
            return
        }
        run(phase: "Looking at the frame") { [weak self] scanner in
            let source = FaceScanner.frameSource(profile: profile)
            func show(_ update: FaceScanner.Progress) { Task { @MainActor in self?.report(update) } }

            // Pictures fetched in an earlier run are scanned first; that needs no frame.
            let alreadyHere = FramePhotoCache.files(profile: profile).filter { file in
                guard let only, let location = FramePhotoCache.frameLocation(ofCachePath: file.path) else { return true }
                return only.contains(Self.galleryOf(location.devicePath))
            }
            await MainActor.run { self?.phase = "Scanning pictures already fetched" }
            try await scanner.scan(files: alreadyHere, source: source, progress: show)

            let names: [String]
            if let only { names = only } else { names = try await controller.frameGalleryNames() }
            var expected = Set<String>()
            var failures = 0, fetchedTotal = 0
            for gallery in names {
                try Task.checkCancellation()
                await MainActor.run { self?.phase = "Gallery “\(gallery)”: listing"; self?.progress = nil }
                let paths = try await controller.galleryImagePaths(gallery)
                let wanted = paths.map { (name: ($0 as NSString).lastPathComponent, devicePath: $0) }
                for item in wanted { expected.insert(FramePhotoCache.fileURL(profile: profile, gallery: gallery, filename: item.name).path) }
                let missing = wanted.filter { !FileManager.default.fileExists(atPath: FramePhotoCache.fileURL(profile: profile, gallery: gallery, filename: $0.name).path) }

                var batch: [URL] = []
                var fetched = 0
                func flush() async throws {
                    guard !batch.isEmpty else { return }
                    let files = batch; batch = []
                    let base = fetched - files.count
                    await MainActor.run { self?.phase = "Gallery “\(gallery)”: finding faces" }
                    try await scanner.scan(files: files, source: source) { update in
                        show(FaceScanner.Progress(scanned: base + update.scanned, total: missing.count, faces: update.faces, current: update.current, finished: false))
                    }
                }
                for item in missing {
                    try Task.checkCancellation()
                    // A limit per run, and a pause between pictures: the frame is a small battery device.
                    if fetchedTotal >= Self.maxFramePicturesPerRun {
                        try await flush()
                        throw FrameScanPaused(done: fetchedTotal)
                    }
                    try await Task.sleep(nanoseconds: 400_000_000)
                    await MainActor.run {
                        self?.phase = "Gallery “\(gallery)”: fetching"
                        self?.progress = FaceScanner.Progress(scanned: fetched, total: missing.count, faces: self?.progress?.faces ?? 0, current: item.name, finished: false)
                    }
                    if let data = try? await controller.frameImageData(devicePath: item.devicePath),
                       let image = frameDisplayImage(data: data, path: item.devicePath, maxPixelSize: 1400),
                       let jpeg = ImageCanvas.jpegData(image, quality: 0.85) {
                        let url = FramePhotoCache.fileURL(profile: profile, gallery: gallery, filename: item.name)
                        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                        try? jpeg.write(to: url)
                        batch.append(url); fetched += 1; fetchedTotal += 1; failures = 0
                        if batch.count >= 20 { try await flush() }
                    } else {
                        // Several misses in a row means the frame has gone to sleep or off: stop and say so.
                        failures += 1
                        if failures >= 3 {
                            try await flush()
                            throw FrameScanStopped(done: fetchedTotal, galleryName: gallery)
                        }
                    }
                }
                try await flush()
            }
            // Forget pictures deleted from the frame, but only after looking at every gallery.
            if only == nil {
                for file in FramePhotoCache.files(profile: profile) where !expected.contains(file.path) {
                    try? FileManager.default.removeItem(at: file)
                }
                await MainActor.run { self?.store?.prune(source: source, keeping: expected) }
            }
        }
    }

    private static let maxFramePicturesPerRun = 150

    private static func galleryOf(_ devicePath: String) -> String { PhotoController.galleryName(fromDevicePath: devicePath) ?? "" }

    // MARK: Looking at one photo

    /// The photo as the inspector needs it: which file, and which source it belongs to.
    func target(for url: URL, settings: AppSettings) -> InspectTarget {
        let root = settings.randomFolderPath.trimmingCharacters(in: .whitespaces)
        let local = !root.isEmpty && url.path.hasPrefix(root)
        return InspectTarget(url: url, source: local ? FaceScanner.localSource : FaceScanner.droppedSource)
    }

    /// A picture on the frame, fetched (once) into the cache so it can be looked at.
    func frameTarget(devicePath: String, controller: PhotoController) async -> InspectTarget? {
        guard let gallery = PhotoController.galleryName(fromDevicePath: devicePath) else { return nil }
        let profile = controller.settings.activeFrameProfileID
        let url = FramePhotoCache.fileURL(profile: profile, gallery: gallery, filename: (devicePath as NSString).lastPathComponent)
        if !FileManager.default.fileExists(atPath: url.path) {
            guard let data = try? await controller.frameImageData(devicePath: devicePath),
                  let image = frameDisplayImage(data: data, path: devicePath, maxPixelSize: 1400),
                  let jpeg = ImageCanvas.jpegData(image, quality: 0.85) else { return nil }
            try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? jpeg.write(to: url)
        }
        return InspectTarget(url: url, source: FaceScanner.frameSource(profile: profile))
    }

    /// Makes sure the photo has been scanned, so its faces can be listed.
    func ensureScanned(_ target: InspectTarget) async throws {
        guard let store = openStore(), let resources = FaceEngine.resourcesURL() else { throw FaceError.failed("People isn't available") }
        try await FaceScanner(store: store, resources: resources, workers: 1).scan(files: [target.url], source: target.source) { _ in }
        reload()
    }

    private var regionClient: FaceWorkerClient?

    /// A close look at an area the user marked, to add a face the scan missed. Nil if none found.
    func addFace(in target: InspectTarget, region: [Double]) async throws -> Int64? {
        guard let store = openStore(), let resources = FaceEngine.resourcesURL() else { throw FaceError.failed("People isn't available") }
        if regionClient == nil {
            let client = FaceWorkerClient(workerURL: FaceWorkerClient.bundledWorkerURL, resources: resources)
            try client.start()
            regionClient = client
        }
        let response = try await regionClient!.analyze(path: target.url.path, region: region)
        guard response.ok else { throw FaceError.failed(response.error ?? "the close look failed") }
        guard let face = response.faces.first else { return nil }
        let id = try store.addFace(inPhoto: target.url.path, face: face)
        _ = try FaceGrouper.group(store)
        reload()
        return id
    }

    func releaseRegionWorker() {
        regionClient?.stop()
        regionClient = nil
    }

    /// Photos dropped on or opened with the app. Scanned in the background, but only once
    /// People has been used, so the app never runs face detection nobody asked for.
    func enqueueDropped(_ urls: [URL]) {
        guard isSupported, isEnabled else { return }
        enqueue(urls.map { ($0, FaceScanner.droppedSource) })
    }

    /// Photos dragged onto a person: each is scanned (unless it already was), and its biggest
    /// face is put with that person, even if it was in another group or on its own.
    func addPhotos(_ urls: [URL], to personID: Int64) {
        guard isSupported, let store = openStore(), let resources = FaceEngine.resourcesURL() else {
            message = "People isn't available."
            return
        }
        guard !isScanning else { message = "A scan is running — try again when it's done."; return }
        let images = urls.filter { ["jpg", "jpeg", "png", "heic", "heif", "tif", "tiff", "webp"].contains($0.pathExtension.lowercased()) }
        guard !images.isEmpty else { message = "Drop photo files onto a person."; return }
        let name = displayName(of: personID) ?? "this person"
        message = "Adding \(images.count) photo\(images.count == 1 ? "" : "s") to \(name)…"
        Task { [weak self] in
            var added = 0, noFace = 0
            do {
                let fresh = images.filter { !store.hasPath($0.path) }
                if !fresh.isEmpty {
                    try await FaceScanner(store: store, resources: resources, workers: 1).scan(files: fresh, source: FaceScanner.droppedSource) { _ in }
                }
                self?.remember("Add Photo")
                for url in images {
                    let faces = store.faces(inPhoto: url.path).filter { !$0.ignored }
                    guard let biggest = faces.max(by: { $0.box[2] * $0.box[3] < $1.box[2] * $1.box[3] }) else { noFace += 1; continue }
                    try store.assign(faceIDs: [biggest.id], to: personID)
                    added += 1
                }
                _ = try? FaceGrouper.group(store)
            } catch {
                await MainActor.run { self?.message = error.localizedDescription }
                return
            }
            await MainActor.run {
                guard let self else { return }
                self.reload()
                self.message = added == 0 ? "No face found in the dropped photo\(images.count == 1 ? "" : "s")."
                    : "Added \(added) photo\(added == 1 ? "" : "s") to \(name)." + (noFace > 0 ? " \(noFace) had no face." : "")
            }
        }
    }

    private var lockWatchers: [AnyCancellable] = []

    /// Hides photos that are behind a lock (the Local Folder, a locked gallery, or everything
    /// while People itself is locked) from People, and shows them again once unlocked.
    func trackLocks(settings: AppSettings, controller: PhotoController) {
        guard lockWatchers.isEmpty else { return }
        let refresh = { [weak self, weak settings, weak controller] in
            // objectWillChange fires before the value changes, so look one turn later.
            DispatchQueue.main.async {
                guard let self, let settings, let controller else { return }
                self.applyLocks(settings: settings, controller: controller)
            }
        }
        lockWatchers = [
            settings.objectWillChange.sink { _ in refresh() },
            controller.objectWillChange.sink { _ in refresh() },
        ]
        applyLocks(settings: settings, controller: controller)
    }

    private var lastHidden = ""
    private var lastHiddenSources = Set<String>()
    private var lastHiddenPrefixes: [String] = []

    private func applyLocks(settings: AppSettings, controller: PhotoController) {
        var sources = Set<String>()
        var prefixes: [String] = []
        let folderLocked = settings.isSourceLocked("localFolder") && !controller.isLocalFolderUnlocked
        let peopleLocked = settings.isSourceLocked("people") && !controller.isLocalFolderUnlocked
        if folderLocked || peopleLocked { sources.insert(FaceScanner.localSource) }
        if peopleLocked {
            sources.insert(FaceScanner.droppedSource)
            prefixes.append(FramePhotoCache.root.path + "/")
        } else {
            for profile in settings.frameProfiles {
                for tab in profile.tabs where tab.isLocked && !controller.unlockedTabIDs.contains(tab.id) {
                    for gallery in tab.galleryNames {
                        prefixes.append(FramePhotoCache.directory(profile: profile.id).path + "/" + gallery + "/")
                    }
                }
            }
        }
        let signature = sources.sorted().joined(separator: ",") + "|" + prefixes.sorted().joined(separator: ",")
        guard signature != lastHidden else { return }
        lastHidden = signature
        lastHiddenSources = sources
        lastHiddenPrefixes = prefixes
        Self.captionStore?.setHidden(sources: sources, pathPrefixes: prefixes)
        store?.setHidden(sources: sources, pathPrefixes: prefixes)
        reload()
    }

    /// Keeps a bigger copy of every picture the app fetches from the frame anyway (when you
    /// open a gallery), and scans it later. The frame is never asked for anything extra.
    func installFrameHook(settings: AppSettings) {
        // Names under Polaroid / Gallery captions come from the catalog, only in this app.
        PrivatePeople.paths = { Self.captionStore?.privatePhotoPaths() ?? [] }
        FaceFocus.provider = { path in Self.captionStore?.faceCentre(inPhoto: path) }
        FrameCaption.namesProvider = { path in
            guard let store = Self.captionStore else { return [] }
            return store.personNames(inPhoto: path)
        }
        DeviceThumbnailStore.onFullPictureFetched = { [weak settings] ip, path, data in
            guard UserDefaults.standard.bool(forKey: "peopleEnabled"), FaceEngine.isSupportedPlatform else { return }
            Task.detached(priority: .utility) {
                let profile = await MainActor.run { settings?.frameProfiles.first { $0.deviceIP == ip }?.id }
                let parts = path.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
                guard let profile, parts.count >= 3, parts[0] == "gallerys" else { return }
                let gallery = parts[1]
                let url = FramePhotoCache.fileURL(profile: profile, gallery: gallery, filename: (path as NSString).lastPathComponent)
                guard !FileManager.default.fileExists(atPath: url.path),
                      let image = frameDisplayImage(data: data, path: path, maxPixelSize: 1400),
                      let jpeg = ImageCanvas.jpegData(image, quality: 0.85) else { return }
                try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                guard (try? jpeg.write(to: url)) != nil else { return }
                await MainActor.run { PeopleModel.shared.enqueue([(url, FaceScanner.frameSource(profile: profile))]) }
            }
        }
    }

    /// Queues pictures and scans them a few seconds later, in one go, so a run of them
    /// arriving while you scroll a gallery becomes one scan rather than many.
    private func enqueue(_ items: [(url: URL, source: String)]) {
        pendingScans += items
        guard drainTask == nil else { return }
        drainTask = Task {
            try? await Task.sleep(nanoseconds: 5_000_000_000)
            drainTask = nil
            drainPending()
        }
    }

    private func drainPending() {
        guard !isScanning, !pendingScans.isEmpty else { return }
        let items = pendingScans
        pendingScans = []
        let fresh = items.filter { openStore()?.hasPath($0.url.path) != true }
        guard !fresh.isEmpty else { return }
        run(phase: "Scanning new photos") { [weak self] scanner in
            for source in Set(fresh.map(\.source)) {
                try await scanner.scan(files: fresh.filter { $0.source == source }.map(\.url), source: source) { update in
                    Task { @MainActor in self?.report(update) }
                }
            }
        }
    }

    /// Scans the pictures already saved from the frame, without contacting the frame at all.
    func scanSavedFramePictures(controller: PhotoController) {
        let profile = controller.settings.activeFrameProfileID
        run(phase: "Scanning pictures saved from the frame") { [weak self] scanner in
            let files = FramePhotoCache.files(profile: profile)
            try await scanner.scan(files: files, source: FaceScanner.frameSource(profile: profile)) { update in
                Task { @MainActor in self?.report(update) }
            }
        }
    }

    /// Shows a random photo of this person on the active frame. Pictures from this frame are
    /// shown as they are; photos on this Mac are rendered and sent like any other photo.
    /// Returns false (with a message in the controller's status line) if it couldn't.
    @discardableResult
    func showRandomPhoto(of personID: Int64, together otherID: Int64? = nil, controller: PhotoController) async -> Bool {
        guard let store = openStore() else { return false }
        let active = controller.settings.activeFrameProfileID
        enum Pick { case frame(String, copy: String), local(URL) }
        var pool: [Pick] = []
        if let otherID {
            for path in store.photoPaths(withAll: [personID, otherID]) where FileManager.default.fileExists(atPath: path) {
                if let location = FramePhotoCache.frameLocation(ofCachePath: path) {
                    if location.profile == active { pool.append(.frame(location.devicePath, copy: path)) }
                } else {
                    pool.append(.local(URL(fileURLWithPath: path)))
                }
            }
        } else {
            let photos = store.photos(ofPerson: personID)
            pool = photos.frame.filter { $0.profile == active }.map { .frame($0.devicePath, copy: $0.copy.path) }
            pool += photos.local.map { .local($0) }
        }
        // Photos that also have a private person in them are left out, unless that person was asked for.
        let hidden = store.privatePhotoPaths(allowing: [personID] + (otherID.map { [$0] } ?? []))
        if !hidden.isEmpty {
            pool = pool.filter {
                switch $0 {
                case .frame(_, let copy): return !hidden.contains(copy)
                case .local(let url): return !hidden.contains(url.path)
                }
            }
        }
        guard !pool.isEmpty else {
            controller.statusText = otherID == nil ? "No photos of that person are available." : "No photos with both of them are available."
            return false
        }
        // Prefer photos not shown lately.
        let freshLocal = Set(RecentPicks.fresh(pool.compactMap { if case .local(let u) = $0 { return u } else { return nil } }, needed: 1, includePrivate: true).map(\.path))
        let ordered = pool.filter { if case .local(let u) = $0 { return freshLocal.contains(u.path) } else { return true } }
        for pick in (ordered.isEmpty ? pool : ordered).shuffled().prefix(5) {
            switch pick {
            case .frame(let devicePath, _):
                await controller.showImageAtPath(devicePath)
                return true
            case .local(let url):
                controller.prepareBrowsedImage(url: url)
                while controller.localFolderCandidates.isEmpty && controller.isBusy {
                    try? await Task.sleep(nanoseconds: 100_000_000)
                }
                if let candidate = controller.localFolderCandidates.first {
                    RecentPicks.note([url])
                    await controller.confirmLocalFolderCandidate(candidate)
                    controller.cancelLocalFolderCandidate()
                    return true
                }
            }
        }
        controller.statusText = "Couldn't read any photo of that person."
        return false
    }

    /// Today's person: everyone named and not private takes a turn, one per day, in a fixed order.
    func personOfTheDay(on date: Date = Date()) -> PersonSummary? {
        let eligible = people.filter { $0.name != nil && !$0.isPrivate }.sorted { $0.id < $1.id }
        guard !eligible.isEmpty else { return nil }
        let day = Calendar.current.ordinality(of: .day, in: .era, for: date) ?? 0
        return eligible[day % eligible.count]
    }

    /// Names for choosing a person in a menu.
    func displayName(of id: Int64?) -> String? {
        guard let id else { return nil }
        return people.first { $0.id == id }?.name
    }

    func cancel() { task?.cancel() }

    /// What Undo would take back, shown on the button.
    @Published var undoLabel: String?

    /// Call just before an edit to the groups, so Undo can take it back.
    func remember(_ label: String) {
        guard let store = openStore() else { return }
        store.rememberForUndo(label)
        undoLabel = store.undoLabel
    }

    func undo() {
        guard let store = openStore() else { return }
        store.undo()
        undoLabel = store.undoLabel
        reload()
    }

    func rename(_ id: Int64, to name: String) {
        remember("Rename")
        try? openStore()?.rename(person: id, to: name)
        reload()
    }

    /// The name of the named person this unnamed group most resembles, if any.
    func nameGuess(for id: Int64) -> String? {
        suggestions.first { $0.suggestedName?.for.id == id }?.suggestedName?.name
    }

    func keepApart(_ a: Int64, _ b: Int64) {
        remember("Keep Apart")
        try? openStore()?.keepApart(a, b)
        reload()
    }

    /// Accepts a suggestion: the unnamed group (or the smaller) joins the one to keep.
    func accept(_ suggestion: MergeSuggestion) {
        remember("Merge")
        try? openStore()?.merge(suggestion.other.id, into: suggestion.keep.id)
        reload()
    }

    func merge(_ from: Int64, into: Int64) {
        remember("Merge")
        try? openStore()?.merge(from, into: into)
        reload()
    }

    func setPrivate(_ id: Int64, _ on: Bool) {
        remember("Private")
        try? openStore()?.setPrivate(person: id, on)
        reload()
    }

    func ignorePerson(_ id: Int64) {
        remember("Ignore Group")
        try? openStore()?.ignorePerson(id)
        reload()
    }

    func ignore(faces: [Int64]) {
        remember("Ignore Face")
        try? openStore()?.ignore(faceIDs: faces)
        reload()
    }

    func restore(faces: [Int64]) {
        remember("Restore Face")
        guard let store = openStore() else { return }
        try? store.restore(faceIDs: faces)
        _ = try? FaceGrouper.group(store)
        reload()
    }

    func setCover(person: Int64, face: Int64) {
        remember("Cover Photo")
        try? openStore()?.setCover(person: person, faceID: face)
        reload()
    }

    func deleteAll() {
        try? openStore()?.deleteAll()
        undoLabel = nil
        FramePhotoCache.removeAll()
        reload()
    }
}

/// People found in the photos, grouped by face. Everything is worked out on
/// this Mac; a separate helper process does the face work and is shut out of
/// the network by the system before it starts.
struct PeopleView: View {
    @ObservedObject var settings: AppSettings
    @ObservedObject var controller: PhotoController
    @ObservedObject private var model = PeopleModel.shared
    @State private var selected: Int64?
    @State private var confirmDelete = false
    @State private var showIgnored = false
    @State private var showSuggestions = false
    @State private var groupToIgnore: PersonSummary?

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            Divider()
            if !model.isSupported {
                unsupported
            } else if showIgnored {
                IgnoredFacesView(model: model, onBack: { showIgnored = false })
            } else if showSuggestions {
                SuggestionsView(model: model, onBack: { showSuggestions = false })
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
                    Menu {
                        Button("Local Folder") { model.scanLocal(folder: settings.randomFolderPath) }
                        Button("Pictures Already Saved from the Frame") { model.scanSavedFramePictures(controller: controller) }
                        Divider()
                        Button("Fetch More Photos from the Frame…") { model.scanFrame(controller: controller) }
                    } label: {
                        Label(model.photosScanned == 0 ? "Scan Photos" : "Scan for New Photos", systemImage: "person.crop.rectangle.stack")
                    }
                    .menuStyle(.borderedButton).fixedSize()
                    .disabled(!model.isSupported)
                    if let label = model.undoLabel {
                        Button { selected = nil; model.undo() } label: { Label("Undo \(label)", systemImage: "arrow.uturn.backward") }
                            .help("Takes back your latest change to the groups: merging, naming, ignoring and so on.")
                    }
                    if !model.suggestions.isEmpty {
                        Button("Suggestions (\(model.suggestions.count))") { selected = nil; showSuggestions = true }
                    }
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
                Text("\(model.phase): \(progress.scanned) of \(progress.total) photos\(progress.faces > 0 ? " · \(progress.faces) faces found" : "")")
                    .font(.caption).foregroundStyle(.secondary)
            } else if model.isScanning {
                ProgressView().controlSize(.small)
                Text(model.phase + "…").font(.caption).foregroundStyle(.secondary)
            } else {
                Text(model.photosScanned == 0
                     ? "Finds the faces in your photos (the local folder, the photos on the frame, and photos you drop into the app) and groups them by person, then you name each one. Nothing leaves this Mac."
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
                            HStack(spacing: 4) {
                                if person.isPrivate { Image(systemName: "eye.slash").font(.caption2) }
                                Text("\(person.photoCount) photos").font(.caption)
                            }
                            .foregroundStyle(.secondary)
                            if person.name == nil, let guess = model.nameGuess(for: person.id) {
                                Text("Maybe \(guess)?").font(.caption2).foregroundStyle(.tint)
                            }
                        }
                        .contentShape(Rectangle())
                        // A plain tap gesture, not a Button: Buttons in a lazy grid drop clicks on this SDK.
                        .onTapGesture { selected = person.id }
                        .onDrop(of: [.fileURL], isTargeted: nil) { providers in
                            var urls: [URL] = []
                            let group = DispatchGroup()
                            for provider in providers {
                                group.enter()
                                _ = provider.loadObject(ofClass: URL.self) { url, _ in
                                    if let url { urls.append(url) }
                                    group.leave()
                                }
                            }
                            group.notify(queue: .main) { model.addPhotos(urls, to: person.id) }
                            return true
                        }
                        .contextMenu {
                            Button("Open") { selected = person.id }
                            Divider()
                            Button(person.isPrivate ? "Make Not Private" : "Make Private") { model.setPrivate(person.id, !person.isPrivate) }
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
    @State private var previewURL: URL?
    @State private var confirmIgnore = false
    @State private var showPlaylist = false

    private func favouriteAll() {
        let paths = (model.openStore()?.photos(ofPerson: person.id).local ?? []).map(\.path)
        var favourites = controller.settings.favoriteImagePaths
        let added = paths.filter { !favourites.contains($0) }
        favourites.append(contentsOf: added)
        controller.settings.favoriteImagePaths = favourites
        controller.statusText = added.isEmpty ? "Those photos are already in Favourites." : "Added \(added.count) photo\(added.count == 1 ? "" : "s") to Favourites."
    }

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
                Button { model.setPrivate(person.id, !person.isPrivate) } label: {
                    Label(person.isPrivate ? "Private" : "Make Private", systemImage: person.isPrivate ? "eye.slash.fill" : "eye.slash")
                }
                .help("A private person's name is never shown on the frame, and photos they're in are never picked at random.")
                Button("Ignore Group…", role: .destructive) { confirmIgnore = true }
            }
            .padding(.horizontal, 16).padding(.top, 12)

            HStack(spacing: 10) {
                Button { randomPhoto() } label: { Label("Random Photo of \(person.name ?? "Them")", systemImage: "shuffle") }
                    .buttonStyle(.borderedProminent)
                    .disabled(controller.isBusy || photos.isEmpty)
                Button { sendSelected() } label: { Label("Show Selected on Frame", systemImage: "rectangle.on.rectangle") }
                    .disabled(selectedPath == nil || controller.isBusy || isSending)
                Button { previewSelected() } label: { Label("Preview…", systemImage: "eye") }
                    .help("See exactly how the picture will look on the frame — with your frame style and names — and move the crop before sending. For photos on this Mac.")
                    .disabled(selectedPath == nil || controller.isBusy || isSending || (selectedPath.map { FramePhotoCache.frameLocation(ofCachePath: $0) != nil } ?? true))
                Menu {
                    ForEach(others.filter { $0.name != nil }.prefix(40)) { other in
                        Button(other.name ?? "") {
                            Task { await model.showRandomPhoto(of: person.id, together: other.id, controller: controller) }
                        }
                    }
                } label: { Label("Random Photo Together With…", systemImage: "person.2") }
                    .menuStyle(.borderlessButton).fixedSize()
                    .disabled(controller.isBusy || photos.isEmpty || !others.contains { $0.name != nil })
                Button { favouriteAll() } label: { Label("Add Photos to Favourites", systemImage: "star") }
                    .help("Adds every photo of them that's on this Mac to Favourites")
                    .disabled(photos.isEmpty)
                Button { showPlaylist = true } label: { Label("Make Frame Playlist…", systemImage: "play.rectangle.on.rectangle") }
                    .disabled(controller.isBusy || photos.isEmpty)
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
                                if FramePhotoCache.frameLocation(ofCachePath: photo.path) == nil {
                                    Button("Reveal in Finder") { NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: photo.path)]) }
                                }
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
        .sheet(isPresented: Binding(get: { previewURL != nil }, set: { if !$0 { previewURL = nil } })) {
            if let url = previewURL {
                LocalFolderCandidatePickerSheet(controller: controller, source: .people([url], name: person.name ?? "this person"))
            }
        }
        .confirmationDialog("Ignore this group?", isPresented: $confirmIgnore) {
            Button("Ignore Group", role: .destructive) { model.ignorePerson(person.id); onBack() }
        } message: {
            Text("These faces won't be grouped again\(person.name == nil ? "" : ", and the name will be removed"). You can bring them back from Ignored.")
        }
        .onAppear { name = person.name ?? ""; loadPhotos() }
        .onChange(of: person.photoCount) { _ in loadPhotos() }
        .sheet(isPresented: $showPlaylist) {
            PersonPlaylistSheet(person: person, controller: controller, model: model)
        }
        .sheet(isPresented: $showRandomPicker) {
            LocalFolderCandidatePickerSheet(controller: controller,
                                            source: .people(localPhotos, name: person.name ?? "this person"))
        }
    }

    private var localPhotos: [URL] {
        photos.filter { FramePhotoCache.frameLocation(ofCachePath: $0.path) == nil }.map { URL(fileURLWithPath: $0.path) }
    }

    /// Three photos of them to choose from; if every photo of them came from the frame, one of those is shown directly.
    private func randomPhoto() {
        if !localPhotos.isEmpty { showRandomPicker = true } else if let pick = photos.randomElement() { send(pick.path) }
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
        model.remember("Not This Person")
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

    private func previewSelected() {
        guard let selectedPath, FramePhotoCache.frameLocation(ofCachePath: selectedPath) == nil else { return }
        previewURL = URL(fileURLWithPath: selectedPath)
    }

    /// The same preview-render-and-send the Browse Files screen uses.
    private func send(_ path: String) {
        guard !isSending else { return }
        isSending = true
        // A picture that came from the frame is already there: show it as it is.
        if let location = FramePhotoCache.frameLocation(ofCachePath: path) {
            Task {
                if location.profile == controller.settings.activeFrameProfileID {
                    await controller.showImageAtPath(location.devicePath)
                } else {
                    controller.statusText = "That picture is on a different frame. Switch to it first."
                }
                isSending = false
            }
            return
        }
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

/// Chooses who the scheduled "photo of a person" shows.
struct SchedulePersonPicker: View {
    @ObservedObject var settings: AppSettings
    @ObservedObject var controller: PhotoController
    @ObservedObject private var model = PeopleModel.shared
    @State private var playlistFor: (PersonSummary, PersonSummary?)?

    private var named: [PersonSummary] { model.people.filter { $0.name != nil } }

    var body: some View {
        Group {
            if named.isEmpty {
                Text("Name someone on the People screen first, then choose them here.")
                    .font(.caption).foregroundStyle(.secondary)
            } else {
                Picker("Who", selection: Binding(
                    get: { settings.scheduledContent?.personID ?? -1 },
                    set: { settings.scheduledContent?.personID = $0 == -1 ? nil : $0 }
                )) {
                    Text("Choose…").tag(Int64(-1))
                    ForEach(named) { person in Text(person.name ?? "").tag(person.id) }
                }
                Picker("Together with", selection: Binding(
                    get: { settings.scheduledContent?.otherPersonID ?? -1 },
                    set: { settings.scheduledContent?.otherPersonID = $0 == -1 ? nil : $0 }
                )) {
                    Text("Nobody in particular").tag(Int64(-1))
                    ForEach(named.filter { $0.id != settings.scheduledContent?.personID }) { person in Text(person.name ?? "").tag(person.id) }
                }
                if let who = named.first(where: { $0.id == settings.scheduledContent?.personID }) {
                    let other = named.first { $0.id == settings.scheduledContent?.otherPersonID }
                    Button("Make a Frame Playlist from This…") { playlistFor = (who, other) }
                    Text("A playlist runs on the frame itself, so it keeps going even when this Mac is off.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
        }
        .sheet(isPresented: Binding(get: { playlistFor != nil }, set: { if !$0 { playlistFor = nil } })) {
            if let pair = playlistFor {
                PersonPlaylistSheet(person: pair.0, together: pair.1, controller: controller, model: model)
            }
        }
        .onAppear { model.reload() }
    }
}

/// Makes a playlist on the frame from someone's photos.
struct PersonPlaylistSheet: View {
    let person: PersonSummary
    /// When set, only pictures with both people in them.
    var together: PersonSummary? = nil
    @ObservedObject var controller: PhotoController
    @ObservedObject var model: PeopleModel
    @Environment(\.dismiss) private var dismiss

    @State private var name = ""
    @State private var seconds = 300
    @State private var maxCount = 30
    @State private var uploadLocal = false
    @State private var playNow = true
    @State private var working = false
    @State private var message: String?

    private var peopleIDs: [Int64] { [person.id] + (together.map { [$0.id] } ?? []) }
    private var photos: PersonPhotos { model.openStore()?.photos(ofAll: peopleIDs) ?? PersonPhotos() }
    private var onFrame: Int { photos.frame.filter { $0.profile == controller.settings.activeFrameProfileID }.count }

    var body: some View {
        let counts = photos
        VStack(alignment: .leading, spacing: 14) {
            Text("Frame playlist of \(person.name ?? "this person")\(together.flatMap(\.name).map { " and \($0)" } ?? "")").font(.headline)
            Text("A playlist runs on the frame by itself, one picture after another.")
                .font(.caption).foregroundStyle(.secondary)
            TextField("Playlist name", text: $name).textFieldStyle(.roundedBorder)
            Picker("Each picture for", selection: $seconds) {
                Text("1 minute").tag(60); Text("5 minutes").tag(300); Text("15 minutes").tag(900)
                Text("30 minutes").tag(1800); Text("1 hour").tag(3600)
            }
            Stepper("Up to \(maxCount) pictures", value: $maxCount, in: 5...100, step: 5)
            Divider()
            Text("\(onFrame) of their pictures are already on this frame.").font(.callout)
            if !counts.local.isEmpty {
                Toggle("Also upload \(counts.local.count) from this Mac", isOn: $uploadLocal)
                Text("Uploads take 10–40 seconds each and use the frame's battery. They go into a gallery called “People – \(name)”.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Toggle("Start playing it now", isOn: $playNow)
            if let message { Text(message).font(.caption).foregroundStyle(.orange) }
            HStack {
                if working { ProgressView().controlSize(.small); Text(controller.statusText).font(.caption).lineLimit(1) }
                Spacer()
                Button("Cancel") { dismiss() }.disabled(working)
                Button("Create Playlist") { Task { await create() } }
                    .buttonStyle(.borderedProminent)
                    .disabled(working || name.trimmingCharacters(in: .whitespaces).isEmpty || (onFrame == 0 && !uploadLocal))
            }
        }
        .padding(20)
        .frame(width: 440)
        .onAppear { if name.isEmpty { name = [person.name, together?.name].compactMap { $0 }.joined(separator: " & ") } }
    }

    private func create() async {
        guard let store = model.openStore() else { return }
        working = true
        defer { working = false }
        let listing = store.photos(ofAll: peopleIDs)
        let active = controller.settings.activeFrameProfileID
        var paths = listing.frame.filter { $0.profile == active }.map(\.devicePath).shuffled()
        let playlistName = name.trimmingCharacters(in: .whitespaces)

        if uploadLocal, !listing.local.isEmpty {
            let gallery = "People – \(playlistName)"
            let room = max(0, maxCount - min(paths.count, maxCount))
            let sample = Array(listing.local.shuffled().prefix(max(room, 5)))
            await controller.uploadPhotos(urls: sample, gallery: gallery, deterministicNames: true)
            if let uploaded = try? await controller.galleryImagePaths(gallery) { paths += uploaded }
        }
        paths = Array(Array(Set(paths)).shuffled().prefix(maxCount))
        guard !paths.isEmpty else { message = "There was nothing to put in the playlist."; return }
        let items = paths.map { BloominClient.PlaylistItem(path: $0, durationSeconds: seconds) }
        guard await controller.savePlaylist(name: playlistName, items: items) else {
            message = "The frame didn't accept the playlist: \(controller.statusText)"
            return
        }
        if playNow { await controller.playPlaylist(playlistName) }
        dismiss()
    }
}


/// Groups that may be the same person: say yes (they merge) or no (they're never suggested again).
struct SuggestionsView: View {
    @ObservedObject var model: PeopleModel
    let onBack: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Button { onBack() } label: { Label("People", systemImage: "chevron.left") }
                Text("Suggestions").font(.title3.bold())
                Spacer()
            }
            .padding(.horizontal, 16).padding(.top, 12)
            Text("These groups look alike. “Same Person” joins them; “Different People” stops them being suggested again.")
                .font(.caption).foregroundStyle(.secondary).padding(.horizontal, 16)
            if model.suggestions.isEmpty {
                Text("Nothing to suggest right now.").foregroundStyle(.secondary).frame(maxWidth: .infinity).padding(40)
            }
            ScrollView {
                VStack(spacing: 10) {
                    ForEach(model.suggestions) { suggestion in
                        HStack(spacing: 14) {
                            personBlock(suggestion.a)
                            Image(systemName: "questionmark").foregroundStyle(.secondary)
                            personBlock(suggestion.b)
                            Spacer()
                            VStack(alignment: .trailing, spacing: 6) {
                                Text(Self.strength(suggestion.similarity)).font(.caption).foregroundStyle(.secondary)
                                HStack {
                                    Button("Same Person") { model.accept(suggestion) }.buttonStyle(.borderedProminent)
                                    Button("Different People") { model.keepApart(suggestion.a.id, suggestion.b.id) }
                                }
                                if let note = suggestion.suggestedName {
                                    Text("Joins as “\(note.name)”").font(.caption2).foregroundStyle(.secondary)
                                }
                            }
                        }
                        .padding(10)
                        .background(RoundedRectangle(cornerRadius: 8).fill(Color.gray.opacity(0.08)))
                    }
                }
                .padding(16)
            }
        }
        .onAppear { model.reload() }
    }

    private func personBlock(_ person: PersonSummary) -> some View {
        VStack(spacing: 4) {
            FaceCircle(model: model, faceID: person.coverFaceID, size: 72)
            Text(person.name ?? "Unnamed").font(.caption.weight(.medium)).lineLimit(1)
            Text("\(person.photoCount) photos").font(.caption2).foregroundStyle(.secondary)
        }
        .frame(width: 100)
    }

    static func strength(_ similarity: Float) -> String {
        similarity >= 0.48 ? "Very alike" : (similarity >= 0.43 ? "Alike" : "Possibly")
    }
}
