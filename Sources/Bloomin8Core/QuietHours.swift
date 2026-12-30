import Foundation

/// A stretch of the day (say 22:00–07:00) when nothing runs by itself: scheduled sends,
/// scheduled content and the automatic random photo wait it out, so the frame doesn't wake
/// at night. Pressing a button yourself always works. Shared by both products.
public enum QuietHours {
    private static let onKey = "quietHoursOn", startKey = "quietHoursStart", endKey = "quietHoursEnd"
    private static var defaults: UserDefaults { UserDefaults(suiteName: AppSettings.suiteName) ?? .standard }

    public static var isOn: Bool {
        get { defaults.bool(forKey: onKey) }
        set { defaults.set(newValue, forKey: onKey) }
    }
    /// Minutes after midnight. Default 22:00.
    public static var startMinute: Int {
        get { defaults.object(forKey: startKey) as? Int ?? 22 * 60 }
        set { defaults.set(newValue, forKey: startKey) }
    }
    /// Minutes after midnight. Default 07:00.
    public static var endMinute: Int {
        get { defaults.object(forKey: endKey) as? Int ?? 7 * 60 }
        set { defaults.set(newValue, forKey: endKey) }
    }

    public static func isQuiet(at date: Date = Date()) -> Bool {
        guard isOn else { return false }
        return contains(date, start: startMinute, end: endMinute)
    }

    /// Whether `date`'s time of day is inside [start, end); a window that runs past midnight is fine.
    /// Equal start and end means no quiet time.
    public static func contains(_ date: Date, start: Int, end: Int) -> Bool {
        guard start != end else { return false }
        let parts = Calendar.current.dateComponents([.hour, .minute], from: date)
        let minute = (parts.hour ?? 0) * 60 + (parts.minute ?? 0)
        return start < end ? (minute >= start && minute < end) : (minute >= start || minute < end)
    }
}
