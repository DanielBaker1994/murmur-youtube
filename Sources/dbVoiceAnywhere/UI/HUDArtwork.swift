import AppKit

/// The photo sitting behind the dictation HUD.
///
/// `Resources/HUDArtwork/` is copied into the app bundle by the Makefile, one file per
/// picture, and the one shown is picked at launch. That is the whole scheme — no stored
/// date, no timer: the calendar day number modulo the number of pictures. A machine that
/// was off for a week lands on the right picture the moment it starts, and dropping a new
/// file into the folder (in filename order) adds it to the rotation.
///
/// Loaded on the main actor because `NSImage` is not `Sendable` and every caller is a view.
@MainActor
enum HUDArtwork {
    private static let folderName = "HUDArtwork"

    /// Sorted by filename so the rotation follows the numeric prefixes, not directory order.
    private static let urls: [URL] = {
        guard let root = Bundle.main.resourceURL else { return [] }
        let folder = root.appendingPathComponent(folderName, isDirectory: true)
        let files = (try? FileManager.default.contentsOfDirectory(
            at: folder,
            includingPropertiesForKeys: nil
        )) ?? []
        let photos = files
            .filter { $0.pathExtension.lowercased() == "jpg" }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }

        if photos.isEmpty {
            Log.app.notice("no HUD artwork in bundle; using plain backdrop")
        }
        return photos
    }()

    /// Resolved once per process — i.e. once per launch. Restarting on a new day is all it
    /// takes to get a new picture; the HUD does not change under you mid-dictation.
    static let image: NSImage? = {
        guard !urls.isEmpty else { return nil }
        let url = urls[dayNumber(for: .now) % urls.count]
        guard let image = NSImage(contentsOf: url), image.isValid else {
            Log.app.error("HUD artwork at \(url.lastPathComponent, privacy: .public) could not be decoded")
            return nil
        }
        Log.app.info("HUD artwork: \(url.lastPathComponent, privacy: .public)")
        return image
    }()

    /// One integer per local calendar day: the local year/month/day re-read as a UTC date.
    /// Going through the components rather than `startOfDay` keeps it a steady +1 per day
    /// across DST changes, where local midnight moves relative to UTC and a whole-day
    /// division would skip or repeat a picture.
    private static func dayNumber(for date: Date, calendar: Calendar = .current) -> Int {
        let parts = calendar.dateComponents([.year, .month, .day], from: date)
        var utc = Calendar(identifier: .gregorian)
        utc.timeZone = TimeZone(identifier: "UTC")!
        let day = utc.date(from: parts) ?? date
        return Int((day.timeIntervalSinceReferenceDate / 86_400).rounded(.down))
    }
}
