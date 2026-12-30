import Bloomin8Core
import Bloomin8Faces
import AppKit
import SwiftUI

/// One photo with the faces found in it. Each can be given to a person, ignored or deleted,
/// and a face the scan missed can be added by drawing a box around it.
struct InspectFacesSheet: View {
    let target: InspectTarget
    @ObservedObject private var model = PeopleModel.shared
    @Environment(\.dismiss) private var dismiss

    @State private var image: NSImage?
    @State private var faces: [StoredFace] = []
    @State private var people: [PersonSummary] = []
    @State private var status = "Looking for faces…"
    @State private var working = true
    @State private var adding = false
    @State private var dragStart: CGPoint?
    @State private var dragNow: CGPoint?
    @State private var selected: Int64?
    @State private var newPersonFace: Int64?
    @State private var newName = ""

    var body: some View {
        HStack(spacing: 0) {
            photoPane
            Divider()
            sidebar.frame(width: 320)
        }
        .frame(minWidth: 860, minHeight: 580)
        .task { await load() }
        .onDisappear { model.releaseRegionWorker() }
        .alert("New person", isPresented: Binding(get: { newPersonFace != nil }, set: { if !$0 { newPersonFace = nil } })) {
            TextField("Name", text: $newName)
            Button("Create") {
                if let id = newPersonFace { createPerson(for: id, name: newName) }
                newPersonFace = nil
            }
            Button("Cancel", role: .cancel) { newPersonFace = nil }
        } message: {
            Text("Name the person this face belongs to. You can leave it blank and name them later.")
        }
    }

    // MARK: Photo

    private func fit(_ container: CGSize) -> CGRect {
        guard let image, image.size.width > 0, image.size.height > 0 else { return .zero }
        let scale = min(container.width / image.size.width, container.height / image.size.height)
        let size = CGSize(width: image.size.width * scale, height: image.size.height * scale)
        return CGRect(x: (container.width - size.width) / 2, y: (container.height - size.height) / 2, width: size.width, height: size.height)
    }

    private var photoPane: some View {
        GeometryReader { geo in
            let frame = fit(geo.size)
            ZStack(alignment: .topLeading) {
                Color.black.opacity(0.06)
                if let image {
                    Image(nsImage: image).resizable().frame(width: frame.width, height: frame.height)
                        .position(x: frame.midX, y: frame.midY)
                }
                ForEach(Array(faces.enumerated()), id: \.element.id) { index, face in
                    let rect = CGRect(x: frame.minX + face.box[0] * frame.width, y: frame.minY + face.box[1] * frame.height,
                                      width: face.box[2] * frame.width, height: face.box[3] * frame.height)
                    Rectangle()
                        .stroke(color(for: face), lineWidth: selected == face.id ? 4 : 2)
                        .frame(width: rect.width, height: rect.height)
                        .overlay(alignment: .topLeading) {
                            Text("\(index + 1)").font(.caption.bold()).foregroundStyle(.white)
                                .padding(.horizontal, 5).background(color(for: face)).offset(y: -18)
                        }
                        .contentShape(Rectangle())
                        .onTapGesture { selected = face.id }
                        .allowsHitTesting(!adding)
                        .position(x: rect.midX, y: rect.midY)
                }
                if let a = dragStart, let b = dragNow {
                    let rect = CGRect(x: min(a.x, b.x), y: min(a.y, b.y), width: abs(a.x - b.x), height: abs(a.y - b.y))
                    Rectangle().stroke(Color.accentColor, style: StrokeStyle(lineWidth: 2, dash: [6, 4]))
                        .frame(width: rect.width, height: rect.height).position(x: rect.midX, y: rect.midY)
                }
            }
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 6)
                .onChanged { value in
                    guard adding else { return }
                    dragStart = dragStart ?? value.startLocation
                    dragNow = value.location
                }
                .onEnded { value in
                    guard adding, let start = dragStart else { return }
                    finishDrag(from: start, to: value.location, in: frame)
                    dragStart = nil; dragNow = nil
                })
        }
        .padding(12)
    }

    private func color(for face: StoredFace) -> Color {
        if face.ignored { return .gray }
        return face.personID == nil ? .orange : .green
    }

    private func finishDrag(from a: CGPoint, to b: CGPoint, in frame: CGRect) {
        guard frame.width > 0, frame.height > 0 else { return }
        func clamp(_ v: Double) -> Double { min(max(v, 0), 1) }
        let x0 = clamp((min(a.x, b.x) - frame.minX) / frame.width), x1 = clamp((max(a.x, b.x) - frame.minX) / frame.width)
        let y0 = clamp((min(a.y, b.y) - frame.minY) / frame.height), y1 = clamp((max(a.y, b.y) - frame.minY) / frame.height)
        guard x1 - x0 > 0.01, y1 - y0 > 0.01 else { return }
        working = true
        status = "Taking a close look…"
        Task {
            do {
                if let id = try await model.addFace(in: target, region: [x0, y0, x1 - x0, y1 - y0]) {
                    refresh(); selected = id
                    status = "Added. Choose who it is on the right."
                    adding = false
                } else {
                    status = "No face found there. Draw the box around the whole face with a little room."
                }
            } catch {
                status = error.localizedDescription
            }
            working = false
        }
    }

    // MARK: Sidebar

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(target.url.lastPathComponent).font(.headline).lineLimit(1)
            HStack(spacing: 6) {
                if working { ProgressView().controlSize(.small) }
                Text(status).font(.caption).foregroundStyle(.secondary)
            }
            Toggle(isOn: $adding) { Label("Add a missed face", systemImage: "plus.viewfinder") }
                .toggleStyle(.button).disabled(working)
            if adding {
                Text("Drag a box around the face in the photo.").font(.caption).foregroundStyle(.secondary)
            }
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(Array(faces.enumerated()), id: \.element.id) { index, face in row(index, face) }
                }
            }
            Spacer(minLength: 0)
            HStack { Spacer(); Button("Done") { dismiss() }.keyboardShortcut(.defaultAction) }
        }
        .padding(14)
    }

    private func personName(_ id: Int64?) -> String? {
        guard let id, let person = people.first(where: { $0.id == id }) else { return nil }
        return person.name ?? "Unnamed"
    }

    private func row(_ index: Int, _ face: StoredFace) -> some View {
        HStack(spacing: 10) {
            Text("\(index + 1)").font(.caption.bold()).frame(width: 16)
            FaceCircle(model: model, faceID: face.id, size: 44)
            VStack(alignment: .leading, spacing: 2) {
                Text(face.ignored ? "Ignored" : (personName(face.personID) ?? "Not grouped"))
                    .font(.callout.weight(.medium))
                    .foregroundStyle(face.personID == nil ? .secondary : .primary)
                Text("\(Int(face.pixelSize)) px").font(.caption2).foregroundStyle(.tertiary)
            }
            Spacer()
            Menu {
                Section("This is…") {
                    ForEach(people.prefix(60)) { person in
                        Button(person.name ?? "Unnamed · \(person.photoCount) photos") { assign(face, to: person.id) }
                    }
                }
                Button("New Person…") { newName = ""; newPersonFace = face.id }
                Divider()
                if let id = face.personID, let name = personName(id) {
                    Button("Not \(name)") { act { try $0.reject(faceIDs: [face.id], from: id) } }
                    Button("Remove from This Person") { act { try $0.unassign(faceID: face.id) } }
                }
                if face.ignored {
                    Button("Stop Ignoring") { act { try $0.restore(faceIDs: [face.id]) } }
                } else {
                    Button("Ignore This Face") { act { try $0.ignore(faceIDs: [face.id]) } }
                }
                Button("Delete (Not a Face)", role: .destructive) { act { try $0.deleteFace(face.id) } }
            } label: { Image(systemName: "ellipsis.circle") }
            .menuStyle(.borderlessButton).fixedSize()
        }
        .padding(6)
        .background(RoundedRectangle(cornerRadius: 8).fill(selected == face.id ? Color.accentColor.opacity(0.18) : Color.clear))
        .contentShape(Rectangle())
        .onTapGesture { selected = face.id }
    }

    // MARK: Actions

    private func load() async {
        let loaded = await Task.detached(priority: .userInitiated) { loadUprightCGImage(at: target.url, maxPixelSize: 1800) }.value
        if let loaded { image = NSImage(cgImage: loaded, size: NSSize(width: loaded.width, height: loaded.height)) }
        do {
            try await model.ensureScanned(target)
            refresh()
            status = faces.isEmpty ? "No faces were found. Use “Add a missed face” if there is one." : "\(faces.count) face\(faces.count == 1 ? "" : "s") found."
        } catch {
            status = error.localizedDescription
        }
        working = false
    }

    private func refresh() {
        guard let store = model.openStore() else { return }
        faces = store.faces(inPhoto: target.url.path)
        people = store.people(minFaces: 1)
    }

    /// Runs a change on the catalog, regroups what's now unplaced, and redraws.
    private func act(_ change: (PeopleStore) throws -> Void) {
        guard let store = model.openStore() else { return }
        model.remember("Face Change")
        try? change(store)
        _ = try? FaceGrouper.group(store)
        model.reload()
        refresh()
    }

    private func assign(_ face: StoredFace, to person: Int64) {
        act { store in
            if face.ignored { try store.restore(faceIDs: [face.id]) }
            try store.assign(faceIDs: [face.id], to: person)
        }
    }

    private func createPerson(for faceID: Int64, name: String) {
        act { store in
            let person = try store.createPerson(name: name.trimmingCharacters(in: .whitespaces).isEmpty ? nil : name)
            if faces.first(where: { $0.id == faceID })?.ignored == true { try store.restore(faceIDs: [faceID]) }
            try store.assign(faceIDs: [faceID], to: person)
        }
    }
}
