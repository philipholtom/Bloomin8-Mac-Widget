import Bloomin8Core
import SwiftUI

/// Starts and ends Guest mode: every personal source (Local Folder, Apple Photos, Favourites,
/// People and so on) is hidden and can't be unlocked, and scheduled pictures of people or dates
/// are swapped for something impersonal, until the time you pick. Ending it early needs the
/// password, so a guest can't just switch it off.
struct GuestModeSheet: View {
    @ObservedObject var settings: AppSettings
    @ObservedObject var controller: PhotoController
    @Environment(\.dismiss) private var dismiss

    private enum Length: String, CaseIterable, Identifiable {
        case twoHours = "2 hours", fourHours = "4 hours", tomorrow = "Until tomorrow morning", manual = "Until I turn it off"
        var id: String { rawValue }
        var end: Date {
            let cal = Calendar.current
            switch self {
            case .twoHours: return Date().addingTimeInterval(2 * 3600)
            case .fourHours: return Date().addingTimeInterval(4 * 3600)
            case .tomorrow:
                let morning = cal.date(bySettingHour: 7, minute: 0, second: 0, of: Date()) ?? Date()
                return morning > Date() ? morning : (cal.date(byAdding: .day, value: 1, to: morning) ?? morning)
            case .manual: return .distantFuture
            }
        }
    }

    @State private var length: Length = .fourHours
    @State private var password = ""
    @State private var wrong = false

    /// Pictures that are safe to show to anyone.
    private var fallbackChoices: [ContentSource] {
        ContentSources.all.filter { !ScheduledContentManager.isPersonal($0.id) }
    }

    private var needsPassword: Bool { settings.localFolderLocked && settings.localFolderPasswordHash != nil }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Label("Guest Mode", systemImage: "person.2.fill").font(.headline)
            if settings.isGuestMode { onView } else { offView }
        }
        .padding(20)
        .frame(width: 420)
    }

    private var offView: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("For when visitors are around. Local Folder, Browse Files, Museum Cards, Favourites, Apple Photos and People are hidden and can't be unlocked. Scheduled pictures of people, favourites, your calendar or your countdowns show something impersonal instead.")
                .font(.callout).foregroundStyle(.secondary)
            Picker("Stay on for", selection: $length) {
                ForEach(Length.allCases) { Text($0.rawValue).tag($0) }
            }
            Picker("Show instead", selection: $settings.guestFallbackSourceID) {
                ForEach(fallbackChoices, id: \.id) { Text($0.displayName).tag($0.id) }
            }
            if !needsPassword {
                Label("No password is set, so anyone can end Guest mode. Set one in Settings → Privacy to protect it.", systemImage: "exclamationmark.triangle")
                    .font(.caption).foregroundStyle(.orange)
            }
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }
                Button("Start Guest Mode") {
                    controller.setGuestMode(until: length.end)
                    dismiss()
                }
                .buttonStyle(.borderedProminent)
            }
        }
    }

    private var onView: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let until = settings.guestModeUntil {
                Text(until == .distantFuture ? "Guest mode is on until you turn it off." : "Guest mode is on until \(until.formatted(date: .omitted, time: .shortened)).")
                    .font(.callout)
            }
            if needsPassword {
                SecureField("Password to end it", text: $password)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit(end)
                if wrong { Text("Incorrect password.").font(.caption).foregroundStyle(.red) }
            }
            HStack {
                Spacer()
                Button("Close") { dismiss() }
                if needsPassword && BiometricAuth.isAvailable() && settings.useTouchIDForLocks {
                    Button("Use Touch ID") {
                        Task { if await BiometricAuth.authenticate(reason: "end Guest mode") { finish() } }
                    }
                }
                Button("End Guest Mode", action: end)
                    .buttonStyle(.borderedProminent)
                    .disabled(needsPassword && password.isEmpty)
            }
        }
    }

    private func end() {
        if needsPassword, let hash = settings.localFolderPasswordHash {
            guard PasswordHasher.verify(password, against: hash).matched else { wrong = true; return }
        }
        finish()
    }

    private func finish() {
        controller.setGuestMode(until: nil)
        dismiss()
    }
}
