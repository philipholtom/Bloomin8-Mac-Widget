import Bloomin8Core
import Bloomin8Faces
import SwiftUI

/// Everything that's going on, on one page: the frame, what's scheduled next, People, and what's locked.
struct StatusView: View {
    @ObservedObject var settings: AppSettings
    @ObservedObject var controller: PhotoController
    @ObservedObject var scheduledContentManager: ScheduledContentManager
    @ObservedObject var scheduledSendManager: ScheduledSendManager
    @ObservedObject private var people = PeopleModel.shared
    @State private var visiblePhotos: Int?

    private var frameName: String {
        settings.frameProfiles.first(where: { $0.id == settings.activeFrameProfileID })?.name ?? "Frame"
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                Text("Status").font(.title2.bold())
                HealthCheckBox(settings: settings, controller: controller,
                               contentNext: scheduledContentManager.nextFireDate, sendNext: scheduledSendManager.nextFireDate)
                frameBox
                scheduleBox
                if people.isSupported { peopleBox }
                privacyBox
                picksBox
            }
            .padding(20)
            .frame(maxWidth: 640, alignment: .leading)
        }
        .onAppear { refresh() }
        .onChange(of: controller.isLocalFolderUnlocked) { _ in refresh() }
        .onChange(of: controller.unlockedTabIDs) { _ in refresh() }
    }

    private func refresh() {
        people.reload()
        visiblePhotos = people.openStore()?.visiblePhotoCount()
    }

    private func line(_ title: String, _ value: String, symbol: String? = nil) -> some View {
        HStack(alignment: .firstTextBaseline) {
            if let symbol { Image(systemName: symbol).frame(width: 18).foregroundStyle(.secondary) }
            Text(title)
            Spacer()
            Text(value).foregroundStyle(.secondary).multilineTextAlignment(.trailing)
        }
        .font(.callout)
    }

    private static func when(_ date: Date) -> String {
        Calendar.current.isDateInToday(date) ? "Today " + date.formatted(date: .omitted, time: .shortened)
            : date.formatted(date: .abbreviated, time: .shortened)
    }

    // MARK: Frame

    private var frameBox: some View {
        GroupBox("Frame · \(frameName)") {
            VStack(spacing: 6) {
                line("Address", settings.deviceIP.isEmpty ? "Not set" : settings.deviceIP, symbol: "wifi")
                if settings.isGuestMode { line("Guest mode", settings.guestModeUntil == .distantFuture ? "On" : "Until " + (settings.guestModeUntil?.formatted(date: .omitted, time: .shortened) ?? ""), symbol: "person.2.fill") }
                line("Awake", controller.isDeviceAwake.map { $0 ? "Yes" : "Asleep" } ?? "Unknown", symbol: "moon.zzz")
                if let percent = controller.batteryPercent {
                    line("Battery", "\(percent)%", symbol: "battery.75percent")
                }
                if let days = BatteryHistory.daysRemaining(samples: controller.batterySamples) {
                    line("Estimated battery left", days > 99 ? "99+ days" : "about \(Int(days.rounded())) days", symbol: "hourglass")
                }
                if !controller.statusText.isEmpty { line("Last message", controller.statusText, symbol: "text.bubble") }
            }
            .padding(6)
        }
    }

    // MARK: Schedules

    private var scheduleBox: some View {
        GroupBox("Coming up") {
            VStack(spacing: 6) {
                if let content = settings.scheduledContent, content.isEnabled, let next = scheduledContentManager.nextFireDate {
                    line("Scheduled picture", Self.when(next), symbol: "sparkles")
                }
                if let send = settings.scheduledSend, send.isEnabled, let next = scheduledSendManager.nextFireDate {
                    line("Scheduled send", Self.when(next), symbol: "clock")
                }
                if settings.autoRandomEnabled, let next = controller.nextAutoRandomFireDate {
                    line("Automatic random photo", Self.when(next), symbol: "arrow.triangle.2.circlepath")
                }
                if !(settings.scheduledContent?.isEnabled ?? false) && !(settings.scheduledSend?.isEnabled ?? false) && !settings.autoRandomEnabled {
                    Text("Nothing is scheduled.").font(.callout).foregroundStyle(.secondary).frame(maxWidth: .infinity, alignment: .leading)
                }
                if QuietHours.isOn {
                    line("Quiet hours", "\(Self.clock(QuietHours.startMinute))–\(Self.clock(QuietHours.endMinute))" + (QuietHours.isQuiet() ? " · quiet now" : ""), symbol: "moon")
                }
            }
            .padding(6)
        }
    }

    private static func clock(_ minutes: Int) -> String { String(format: "%02d:%02d", minutes / 60, minutes % 60) }

    // MARK: People

    private var peopleBox: some View {
        GroupBox("People") {
            VStack(spacing: 6) {
                if people.isScanning {
                    line("Scanning", people.progress.map { "\($0.scanned) of \($0.total)" } ?? "…", symbol: "person.crop.rectangle.stack")
                }
                line("Photos scanned", "\(people.photosScanned)", symbol: "photo.stack")
                if let visible = visiblePhotos, visible != people.photosScanned {
                    line("Hidden by a lock right now", "\(people.photosScanned - visible)", symbol: "lock")
                }
                if let today = people.personOfTheDay()?.name { line("Person of the day", today, symbol: "calendar") }
                line("People found", "\(people.people.count) (\(people.people.filter { $0.name != nil }.count) named)", symbol: "person.2")
                if !people.suggestions.isEmpty { line("Suggestions waiting", "\(people.suggestions.count)", symbol: "questionmark.circle") }
                let privateCount = people.people.filter(\.isPrivate).count
                if privateCount > 0 { line("Private", "\(privateCount)", symbol: "eye.slash") }
                if people.ignoredCount > 0 { line("Ignored faces", "\(people.ignoredCount)", symbol: "person.crop.circle.badge.xmark") }
            }
            .padding(6)
        }
    }

    // MARK: Privacy

    private var privacyBox: some View {
        GroupBox("Locks") {
            VStack(spacing: 6) {
                let hasPassword = settings.localFolderLocked
                if !hasPassword {
                    Text("No password is set, so nothing is locked.").font(.callout).foregroundStyle(.secondary).frame(maxWidth: .infinity, alignment: .leading)
                } else {
                    ForEach(LibrarySource.lockableSources, id: \.self) { source in
                        if let key = source.lockKey, settings.isSourceLocked(key) {
                            line(source.title, controller.isLocalFolderUnlocked ? "Unlocked" : "Locked", symbol: controller.isLocalFolderUnlocked ? "lock.open" : "lock")
                        }
                    }
                }
                let lockedTabs = settings.tabs.filter(\.isLocked)
                if !lockedTabs.isEmpty {
                    line("Locked gallery groups", "\(lockedTabs.filter { controller.unlockedTabIDs.contains($0.id) }.count) of \(lockedTabs.count) unlocked", symbol: "lock.rectangle.stack")
                }
            }
            .padding(6)
        }
    }

    // MARK: Random picks

    private var picksBox: some View {
        GroupBox("Random picks") {
            VStack(spacing: 6) {
                line("Avoid recent photos", RecentPicks.isOn ? "On · remembering \(RecentPicks.count)" : "Off", symbol: "shuffle")
                line("Favourites", "\(settings.favoriteImagePaths.count)", symbol: "star")
            }
            .padding(6)
        }
    }
}
