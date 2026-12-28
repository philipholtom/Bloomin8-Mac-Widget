import Foundation

/// Photos with a private person in them, supplied by the app (the people catalog lives outside this module).
public enum PrivatePeople {
    nonisolated(unsafe) public static var paths: (() -> Set<String>)?
}

/// Remembers which photos random picks showed lately, so the next pick prefers ones that
/// haven't come up. Shared by both products; off in Settings if you'd rather it be pure chance.
public enum RecentPicks {
    private static let listKey = "recentRandomPicks"
    private static let onKey = "avoidRepeatPicks"
    private static let limit = 300

    private static var defaults: UserDefaults { UserDefaults(suiteName: AppSettings.suiteName) ?? .standard }

    /// On unless switched off.
    public static var isOn: Bool {
        get { defaults.object(forKey: onKey) as? Bool ?? true }
        set { defaults.set(newValue, forKey: onKey) }
    }

    /// `urls` without the recently shown ones — unless that would leave fewer than
    /// `needed` (a small pool), in which case everything stays in play.
    public static func fresh(_ urls: [URL], needed: Int = 3, includePrivate: Bool = false) -> [URL] {
        var urls = urls
        if !includePrivate, let hidden = PrivatePeople.paths?(), !hidden.isEmpty {
            let kept = urls.filter { !hidden.contains($0.path) }
            if !kept.isEmpty { urls = kept }
        }
        guard isOn else { return urls }
        let recent = Set(defaults.stringArray(forKey: listKey) ?? [])
        let unseen = urls.filter { !recent.contains($0.path) }
        return unseen.count >= min(needed, urls.count) ? unseen : urls
    }

    public static func note(_ urls: [URL]) {
        guard isOn else { return }
        var list = defaults.stringArray(forKey: listKey) ?? []
        for url in urls where !list.contains(url.path) { list.append(url.path) }
        if list.count > limit { list.removeFirst(list.count - limit) }
        defaults.set(list, forKey: listKey)
    }

    public static func clear() { defaults.removeObject(forKey: listKey) }
    public static var count: Int { defaults.stringArray(forKey: listKey)?.count ?? 0 }
}
