import AppKit
import SwiftUI

/// Today's photo: the faint picture behind the HUD, the windows and the menu bar panel.
///
/// The set and the day rule are the Ghostty terminal's (`~/.dotfiles/ghostty/rotate-bg.sh`),
/// so the app and the terminal show the same picture on the same day. Both halves have to
/// match for that to hold:
/// - **The set.** `Resources/DailyPhoto/` is a downscaled copy of
///   `~/.dotfiles/ghostty/images/japan/` with the filenames unchanged — the names' sort order
///   *is* the rotation order. Add or remove a photo in both places or they drift apart.
/// - **The rule.** The calendar date in New York, as whole days since 1970, modulo the count.
///   The day therefore turns over at New York midnight wherever the Mac is.
///
/// Resolved once per launch, not on a timer: running past midnight keeps yesterday's photo
/// until the app restarts, and nothing ever changes under you mid-dictation.
///
/// Loaded on the main actor because `NSImage` is not `Sendable` and every caller is a view.
@MainActor
enum DailyPhoto {
    private static let folderName = "DailyPhoto"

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
            Log.app.notice("no daily photos in bundle; using plain backdrops")
        }
        return photos
    }()

    static let image: NSImage? = {
        guard !urls.isEmpty else { return nil }
        let url = urls[index(for: .now, count: urls.count)]
        guard let image = NSImage(contentsOf: url), image.isValid else {
            Log.app.error("daily photo \(url.lastPathComponent, privacy: .public) could not be decoded")
            return nil
        }
        Log.app.info("daily photo: \(url.lastPathComponent, privacy: .public)")
        return image
    }()

    /// The rotation index for `date`, exactly as `rotate-bg.sh` computes it.
    ///
    /// The script takes New York's `YYYY-MM-DD`, reads that date back as UTC midnight, and
    /// divides the Unix time by 86 400. Going through the date components rather than
    /// adding a UTC offset keeps it a steady +1 per day across DST changes.
    nonisolated static func index(for date: Date, count: Int) -> Int {
        guard count > 0 else { return 0 }
        var newYork = Calendar(identifier: .gregorian)
        newYork.timeZone = TimeZone(identifier: "America/New_York")!
        let parts = newYork.dateComponents([.year, .month, .day], from: date)

        var utc = Calendar(identifier: .gregorian)
        utc.timeZone = TimeZone(identifier: "UTC")!
        let midnight = utc.date(from: parts) ?? date
        let days = Int((midnight.timeIntervalSince1970 / 86_400).rounded(.down))
        return ((days % count) + count) % count
    }
}

/// Today's photo laid over a whole surface, faintly, the way Ghostty lays it over the
/// terminal: over the background but so faint that text on top stays fully readable.
///
/// Over the content, not behind it. Every surface in this app is built from opaque panels,
/// so a photo underneath would only show through the gaps between them. It never takes a
/// click.
struct DailyPhotoLayer: View {
    var opacity: Double = DS.Material.windowPhotoOpacity

    var body: some View {
        if let image = DailyPhoto.image {
            Image(nsImage: image)
                .resizable()
                .aspectRatio(contentMode: .fill)
                // Fill-aspect reports a size larger than the surface; keep it from growing
                // the layout, then crop to the surface exactly.
                .frame(minWidth: 0, maxWidth: .infinity, minHeight: 0, maxHeight: .infinity)
                .clipped()
                .opacity(opacity)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
    }
}

extension View {
    /// Lays today's photo faintly over this surface. See `DailyPhotoLayer`.
    func dailyPhoto(opacity: Double = DS.Material.windowPhotoOpacity) -> some View {
        overlay { DailyPhotoLayer(opacity: opacity).ignoresSafeArea() }
    }
}
