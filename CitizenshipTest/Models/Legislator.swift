import Foundation

struct LegislatorRecord: Codable {
    let id: LegislatorId
    let name: LegislatorName
    let bio: LegislatorBio
    let terms: [LegislatorTerm]
    let leadershipRoles: [LeadershipRole]?

    enum CodingKeys: String, CodingKey {
        case id, name, bio, terms
        case leadershipRoles = "leadership_roles"
    }

    /// The term being served on `today`, else the last one served: the feed can lag a few days
    /// behind a new term. A term that has not started yet never counts.
    func currentTerm(on today: String) -> LegislatorTerm? {
        let started = terms.filter { $0.start <= today }
        return started.last { $0.end > today } ?? started.last
    }

    var displayName: String {
        name.officialFull ?? "\(name.first) \(name.last)"
    }
}

struct LegislatorId: Codable {
    let bioguide: String
}

struct LegislatorName: Codable {
    let first: String
    let last: String
    let officialFull: String?
    let middle: String?
    let suffix: String?
    let nickname: String?

    enum CodingKeys: String, CodingKey {
        case first, last, middle, suffix, nickname
        case officialFull = "official_full"
    }
}

struct LegislatorBio: Codable {
    let birthday: String?
    let gender: String?
}

struct LegislatorTerm: Codable {
    let type: String
    let start: String
    let end: String
    let state: String?
    let district: Int?
    let party: String?
    let senateClass: Int?
    let stateRank: String?

    enum CodingKeys: String, CodingKey {
        case type, start, end, state, district, party
        case senateClass = "class"
        case stateRank = "state_rank"
    }

    var isSenator: Bool { type == "sen" }
    var isRepresentative: Bool { type == "rep" }
}

struct LeadershipRole: Codable {
    let title: String?
    let start: String?
    let end: String?
}
