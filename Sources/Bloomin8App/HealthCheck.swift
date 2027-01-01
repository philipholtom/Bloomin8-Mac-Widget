import Bloomin8Core
import Bloomin8Faces
import CoreBluetooth
import SwiftUI

/// One line of the health check.
struct HealthItem: Identifiable {
    enum Level { case ok, warning, problem, note }
    let id = UUID()
    var level: Level
    var title: String
    var detail: String
}

/// Looks at the frame and the app's own settings and says in plain words what's wrong, if anything.
/// It never wakes the frame: an asleep frame is reported, not poked.
@MainActor
enum HealthCheck {
    static func run(settings: AppSettings, controller: PhotoController,
                    contentNext: Date?, sendNext: Date?) async -> [HealthItem] {
        var items: [HealthItem] = []
        let ip = settings.deviceIP

        // Frame over Wi-Fi.
        if ip.isEmpty {
            items.append(.init(level: .problem, title: "Frame address", detail: "No address is set. Enter your frame's IP address in Settings."))
        } else {
            let client = BloominClient()
            if await client.isAwake(ip: ip) {
                items.append(.init(level: .ok, title: "Frame reachable", detail: "Answering at \(ip)."))
                if let info = try? await client.fetchDeviceInfo(ip: ip) { items += frameItems(info) }
                else { items.append(.init(level: .warning, title: "Frame details", detail: "The frame answered but wouldn't give its details. Try again in a moment.")) }
            } else {
                items.append(.init(level: .warning, title: "Frame asleep or unreachable",
                                   detail: "It didn't answer at \(ip). If it's asleep that's normal: press Wake. If it stays silent, check the address, that your Mac is on the same Wi-Fi, and the frame's battery."))
                if let percent = controller.batteryPercent {
                    items.append(.init(level: percent < 20 ? .warning : .note, title: "Last known battery", detail: "\(percent)%."))
                }
            }
        }

        // Bluetooth wake.
        if settings.bleDeviceName.trimmingCharacters(in: .whitespaces).isEmpty {
            items.append(.init(level: .warning, title: "Bluetooth wake", detail: "No Bluetooth name is set for this frame, so the Wake button can't work. Set it in Settings."))
        } else {
            switch CBCentralManager.authorization {
            case .allowedAlways:
                items.append(.init(level: .ok, title: "Bluetooth wake", detail: "Allowed, looking for “\(settings.bleDeviceName)”."))
            case .notDetermined:
                items.append(.init(level: .note, title: "Bluetooth wake", detail: "macOS hasn't been asked yet; it will ask the first time you press Wake."))
            default:
                items.append(.init(level: .problem, title: "Bluetooth wake", detail: "Bluetooth is blocked for this app. Allow it in System Settings → Privacy & Security → Bluetooth."))
            }
        }

        // Schedules.
        if settings.scheduledContent?.isEnabled == true, contentNext == nil {
            items.append(.init(level: .warning, title: "Scheduled picture", detail: "It's switched on but has no next time. Check the days are chosen."))
        }
        if settings.scheduledSend?.isEnabled == true, sendNext == nil {
            items.append(.init(level: .warning, title: "Scheduled send", detail: "It's switched on but has no next time. Check the days are chosen."))
        }
        if QuietHours.isQuiet() {
            items.append(.init(level: .note, title: "Quiet hours", detail: "It's quiet now, so scheduled and automatic changes are paused. Buttons you press still work."))
        }

        // People.
        let people = PeopleModel.shared
        if people.isSupported {
            people.reload()
            if people.photosScanned == 0 {
                items.append(.init(level: .note, title: "People", detail: "No photos have been scanned yet."))
            } else {
                items.append(.init(level: .ok, title: "People", detail: "\(people.photosScanned) photos scanned, \(people.people.count) people found, all on this Mac."))
            }
        } else {
            items.append(.init(level: .note, title: "People", detail: "Face recognition isn't available on this Mac."))
        }

        // Privacy.
        if settings.isGuestMode {
            items.append(.init(level: .note, title: "Guest mode", detail: "On: personal sources are hidden."))
        }
        if settings.localFolderPasswordHash == nil {
            items.append(.init(level: .note, title: "Locks", detail: "No password is set, so nothing is locked. Add one in Settings → Privacy if you want Local Folder and People protected."))
        } else {
            items.append(.init(level: .ok, title: "Locks", detail: "A password is set."))
        }
        return items
    }

    private static func frameItems(_ info: DeviceInfo) -> [HealthItem] {
        var items: [HealthItem] = []
        if let battery = info.battery {
            let level: HealthItem.Level = battery < 15 ? .problem : battery < 30 ? .warning : .ok
            let detail = battery < 30 ? "\(battery)%. Charge it soon." : "\(battery)%."
            items.append(.init(level: level, title: "Battery", detail: detail))
        }
        if let free = info.freeSize, let total = info.totalSize, total > 0 {
            let percent = Double(free) / Double(total) * 100
            let level: HealthItem.Level = percent < 5 ? .problem : percent < 10 ? .warning : .ok
            let gb = Double(free) / 1_073_741_824
            items.append(.init(level: level, title: "Storage", detail: String(format: "%.1f GB free (%.0f%%).", gb, percent) + (level == .ok ? "" : " Delete some galleries to make room.")))
        }
        if let net = info.networkType, net == 0 {
            items.append(.init(level: .problem, title: "Wi-Fi", detail: "The frame says it isn't connected to Wi-Fi."))
        } else if let rssi = info.staRSSI {
            let level: HealthItem.Level = rssi < -80 ? .problem : rssi < -70 ? .warning : .ok
            let word = rssi < -80 ? "Very weak" : rssi < -70 ? "Weak" : "Good"
            items.append(.init(level: level, title: "Wi-Fi signal", detail: "\(word) (\(rssi) dBm)" + (info.staSSID.map { " on “\($0)”." } ?? ".")
                + (level == .ok ? "" : " Moving the frame or router closer will make uploads faster and more reliable.")))
        }
        if let version = info.version { items.append(.init(level: .note, title: "Frame software", detail: version)) }
        return items
    }
}

/// The Status page's health check box.
struct HealthCheckBox: View {
    @ObservedObject var settings: AppSettings
    @ObservedObject var controller: PhotoController
    var contentNext: Date?
    var sendNext: Date?
    @State private var items: [HealthItem] = []
    @State private var running = false
    @State private var ranAt: Date?

    private var problems: Int { items.filter { $0.level == .problem || $0.level == .warning }.count }

    var body: some View {
        GroupBox("Health check") {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    if running { ProgressView().controlSize(.small) }
                    Text(summary).font(.callout).foregroundStyle(.secondary)
                    Spacer()
                    Button(items.isEmpty ? "Run Health Check" : "Run Again") { run() }.disabled(running)
                }
                ForEach(items) { item in
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Image(systemName: symbol(item.level)).foregroundStyle(color(item.level)).frame(width: 18)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(item.title).font(.callout.weight(.medium))
                            Text(item.detail).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }
            }
            .padding(6)
        }
    }

    private var summary: String {
        if running { return "Checking…" }
        guard let ranAt else { return "Checks the frame, Bluetooth, schedules and privacy. It never wakes the frame." }
        let when = ranAt.formatted(date: .omitted, time: .shortened)
        return problems == 0 ? "Everything looks fine (\(when))." : "\(problems) thing\(problems == 1 ? "" : "s") to look at (\(when))."
    }

    private func run() {
        running = true
        Task {
            items = await HealthCheck.run(settings: settings, controller: controller, contentNext: contentNext, sendNext: sendNext)
            ranAt = Date()
            running = false
        }
    }

    private func symbol(_ level: HealthItem.Level) -> String {
        switch level {
        case .ok: return "checkmark.circle.fill"
        case .warning: return "exclamationmark.triangle.fill"
        case .problem: return "xmark.octagon.fill"
        case .note: return "info.circle"
        }
    }

    private func color(_ level: HealthItem.Level) -> Color {
        switch level {
        case .ok: return .green
        case .warning: return .orange
        case .problem: return .red
        case .note: return .secondary
        }
    }
}
