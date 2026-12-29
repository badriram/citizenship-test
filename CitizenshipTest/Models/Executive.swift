import Foundation

struct ExecutiveRecord: Codable {
    let id: ExecutiveId
    let name: ExecutiveName
    let bio: ExecutiveBio
    let terms: [ExecutiveTerm]

    /// The term being served on `today`, else the last one served: the feed can lag a few days
    /// behind a new term. A term that has not started yet never counts.
    func currentTerm(on today: String) -> ExecutiveTerm? {
        let started = terms.filter { $0.start <= today }
        return started.last { $0.end > today } ?? started.last
    }

    var displayName: String {
        name.officialFull ?? {
            var parts = [name.first]
            if let middle = name.middle { parts.append(middle) }
            parts.append(name.last)
            return parts.joined(separator: " ")
        }()
    }
}

struct ExecutiveId: Codable {
    let bioguide: String?
    let govtrack: Int?
}

struct ExecutiveName: Codable {
    let first: String
    let last: String
    let officialFull: String?
    let middle: String?
    let nickname: String?

    enum CodingKeys: String, CodingKey {
        case first, last, middle, nickname
        case officialFull = "official_full"
    }
}

struct ExecutiveBio: Codable {
    let birthday: String?
    let gender: String?
}

struct ExecutiveTerm: Codable {
    let type: String
    let start: String
    let end: String
    let party: String?
    let how: String?

    var isPresident: Bool { type == "prez" }
    var isVicePresident: Bool { type == "viceprez" }
}
