import Foundation
import KnotCore

/// A string of KnotUI's catalog (docs/product-spec.md §13: the interface is in English, and its
/// strings live in a catalog so that other languages can follow).
func localized(_ key: String.LocalizationValue) -> String {
    String(localized: key, bundle: .module)
}

/// How KnotUI writes a length of time: `0:42`, `12:05`, `1:02:03`.
public enum ClockText {
    public static func of(_ duration: Duration) -> String {
        let total = max(0, Int(duration.components.seconds))
        let hours = total / 3600
        let minutes = (total % 3600) / 60
        let seconds = total % 60
        let twoDigits = { (value: Int) in value < 10 ? "0\(value)" : "\(value)" }
        if hours > 0 { return "\(hours):\(twoDigits(minutes)):\(twoDigits(seconds))" }
        return "\(minutes):\(twoDigits(seconds))"
    }
}

extension VisibleState {
    /// The name a person reads, from KnotUI's catalog. The names are KnotCore's, so the app,
    /// the command line and the agent use the same words (docs/product-spec.md §5).
    public var label: String {
        switch self {
        case .savedOnWatch: localized("Saved on the Watch")
        case .savedTextOnItsWay: localized("Saved, text on its way")
        case .savedTextBeingMadeElsewhere: localized("Saved, text being made elsewhere")
        case .ready: localized("Ready")
        case .needsYou: localized("Needs you")
        case .keptNoText: localized("Kept, no text")
        case .madeByNewerKnot: localized("Made by a newer Knot. Update Knot to see it.")
        case .watchRecordingDamaged: localized("Watch recording damaged. Keep your Watch nearby to retry.")
        }
    }

    /// True while the segment's work is unfinished, which the pending marker shows.
    public var isPendingMark: Bool {
        self == .savedOnWatch || self == .savedTextOnItsWay || self == .savedTextBeingMadeElsewhere
    }
}

extension Segment {
    var holdingLabel: String {
        if isDamagedWatchDelivery { return localized("Watch recording damaged") }
        return kind.holding(duration: duration)
    }
}

extension SegmentKind {
    /// What a segment of this kind holds, for a note that has no text yet: "Recording, 0:42" or
    /// "Sketch" (docs/product-spec.md §7).
    func holding(duration: Duration?) -> String {
        switch self {
        case .typed: localized("Text")
        case .voice:
            if let duration { localized("Recording, \(ClockText.of(duration))") } else { localized("Recording") }
        case .ink: localized("Sketch")
        case .unknown: localized("Made by a newer Knot")
        }
    }

    /// The kind's name, for the row's list of kinds and for VoiceOver.
    public var label: String {
        switch self {
        case .typed: localized("Typed")
        case .voice: localized("Recording")
        case .ink: localized("Sketch")
        case .unknown: localized("Unknown")
        }
    }
}

extension RecordingEndReason {
    /// Why the recording stopped, in words shared by the capture notice and the segment.
    var explanation: String? {
        switch self {
        case .limitReached: localized("Recording reached the 30-minute limit.")
        case .interrupted: localized("Recording was interrupted.")
        case .inputLost: localized("Recording stopped because the microphone became unavailable.")
        case .diskFull: localized("Recording stopped because storage was full.")
        case .writeFailed: localized("Recording stopped because Knot couldn’t write more audio.")
        case .recovered: localized("Recording was recovered after Knot closed unexpectedly.")
        case .unknown: nil
        }
    }
}

/// The append caption uses the region’s clock without a day period.
func appendCaptionTime(_ date: Date, calendar: Calendar, locale: Locale) -> String {
    let formatter = DateFormatter()
    formatter.locale = locale
    formatter.calendar = calendar
    formatter.timeZone = calendar.timeZone
    formatter.setLocalizedDateFormatFromTemplate("Jm")
    return formatter.string(from: date)
}

/// Today uses the local clock. Earlier days use the shortest calendar label that distinguishes them.
func compactStreamTime(_ date: Date, now: Date, calendar: Calendar, locale: Locale) -> String {
    if calendar.isDate(date, inSameDayAs: now) {
        return appendCaptionTime(date, calendar: calendar, locale: locale)
    }
    if let yesterday = calendar.date(byAdding: .day, value: -1, to: now),
        calendar.isDate(date, inSameDayAs: yesterday)
    {
        return localized("Yesterday")
    }
    let format = Date.FormatStyle(locale: locale, calendar: calendar, timeZone: calendar.timeZone)
    if date < now, let week = calendar.dateInterval(of: .weekOfYear, for: now), week.contains(date) {
        return date.formatted(format.weekday(.abbreviated))
    }
    return date.formatted(format.day().month(.abbreviated))
}
