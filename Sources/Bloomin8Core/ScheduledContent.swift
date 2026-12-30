import Foundation

/// A generated picture (NASA Photo of the Day, Fortune, Moon Phase, …) shown
/// on the frame automatically at a fixed time on chosen days — e.g. today's
/// NASA picture every morning. Unlike `ScheduledSend`, which re-displays a
/// photo already on the frame, this makes a fresh one each time it fires.
public struct ScheduledContent: Codable, Equatable {
    /// Not a `ContentSource`: a photo from the user's Photos library taken on
    /// this day in an earlier year. Handled by the windowed app, which owns
    /// the Photos access.
    public static let onThisDayPhotosSourceID = "photos.onThisDay"
    /// Also not a `ContentSource`: a random photo of one person from the People catalog.
    /// Handled by the windowed app, which owns the face catalog.
    /// A random photo from this frame's Favourites (handled by the windowed app).
    public static let favoritesSourceID = "favorites.random"
    public static let personPhotoSourceID = "people.person"
    /// A random photo of today's person: rotates daily through the named, non-private people.
    public static let personOfTheDaySourceID = "people.ofTheDay"

    public var isEnabled: Bool
    /// `ContentSource.id` — see `ContentSources.all`.
    public var sourceID: String
    /// Minutes since midnight, local time — same convention as
    /// `ScheduledSend.timeMinutes`.
    public var timeMinutes: Int
    public var days: Set<Weekday>
    /// For a source that has a "today" item (`TodayContentSource` — NASA's
    /// actual picture of the day), show that rather than a random one.
    public var useToday: Bool
    /// Which person, when `sourceID` is `personPhotoSourceID` (an ID in the People catalog).
    public var personID: Int64?
    /// A second person who must be in the same photo.
    public var otherPersonID: Int64?

    public init(
        isEnabled: Bool = true,
        sourceID: String = "apod",
        timeMinutes: Int = 7 * 60,
        days: Set<Weekday> = Set(Weekday.allCases),
        useToday: Bool = true,
        personID: Int64? = nil,
        otherPersonID: Int64? = nil
    ) {
        self.isEnabled = isEnabled
        self.sourceID = sourceID
        self.timeMinutes = timeMinutes
        self.days = days
        self.useToday = useToday
        self.personID = personID
        self.otherPersonID = otherPersonID
    }
}
