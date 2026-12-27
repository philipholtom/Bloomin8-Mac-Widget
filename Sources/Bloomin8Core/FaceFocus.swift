import Foundation

/// Where the people are in a photo, so a crop that has to cut part of it can keep
/// them in view instead of cutting from the middle. The windowed app, which owns the
/// face catalog, fills in `provider`; without it (the widget) crops stay centred.
public enum FaceFocus {
    /// The centre of the faces in the photo at this path, 0...1 across and down it, or
    /// nil when no faces are known.
    public nonisolated(unsafe) static var provider: (@Sendable (_ path: String) -> (x: Double, y: Double)?)?

    private static let defaultsKey = "faceAwareCrop"

    /// On unless switched off in Settings.
    public static var isOn: Bool {
        get {
            let defaults = UserDefaults(suiteName: AppSettings.suiteName) ?? .standard
            return defaults.object(forKey: defaultsKey) as? Bool ?? true
        }
        set { (UserDefaults(suiteName: AppSettings.suiteName) ?? .standard).set(newValue, forKey: defaultsKey) }
    }

    /// The crop that keeps this photo's faces in view, if the feature is on and faces are known.
    public static func region(forPath path: String?) -> CropRegion? {
        guard isOn, let path, let provider, let focus = provider(path) else { return nil }
        return CropRegion(centerX: focus.x, centerY: focus.y, zoom: 1)
    }
}
