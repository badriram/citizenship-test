import Foundation

/// One person's time in a federal office. Dates are "yyyy-MM-dd", which compare correctly as
/// strings and, unlike DateFormatter, do not depend on the device's calendar setting.
struct OfficeTerm: Codable, Equatable {
    /// nil while the office is vacant.
    let name: String?
    let start: String
    let end: String?
}

/// Who holds an office, as far as our data can tell.
enum Officeholder: Equatable {
    case named(String)
    /// The office is vacant, or the last known term is over and no successor is in the data.
    case unconfirmed
    /// No data at all: callers use the hardcoded value.
    case unknown

    /// Picks between our own published file and the congress-legislators feed. The later start
    /// wins, so whichever source records a change first is used. On a tie ours wins, except
    /// that the feed may still report the same person leaving early.
    static func resolve(published: OfficeTerm?, feed: OfficeTerm? = nil, today: String) -> Officeholder {
        let published = published.flatMap { $0.start <= today ? $0 : nil }
        let feed = feed.flatMap { $0.start <= today ? $0 : nil }
        guard var term = published ?? feed else { return .unknown }

        if let feed, let published {
            if feed.start > published.start {
                term = feed
            } else if feed.start == published.start, feed.name == published.name {
                term = OfficeTerm(name: term.name, start: term.start,
                                  end: [published.end, feed.end].compactMap { $0 }.min())
            }
        }

        guard let name = term.name, !name.isBlank else { return .unconfirmed }
        if let end = term.end, end <= today { return .unconfirmed }
        return .named(name)
    }
}

enum FederalOffice {
    case president, vicePresident, speakerOfHouse, chiefJustice
}

extension Date {
    /// Today's date in Washington, D.C., where these terms begin and end.
    var isoDay: String {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "America/New_York") ?? .gmt
        let parts = calendar.dateComponents([.year, .month, .day], from: self)
        return String(format: "%04d-%02d-%02d", parts.year ?? 0, parts.month ?? 0, parts.day ?? 0)
    }
}

extension String {
    var isBlank: Bool { trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    var isISODay: Bool {
        range(of: "^[0-9]{4}-[0-9]{2}-[0-9]{2}$", options: .regularExpression) != nil
    }
}
