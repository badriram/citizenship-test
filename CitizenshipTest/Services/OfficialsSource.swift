import Foundation

/// The files the app reads officials from. Each is checked, cached and retried on its own.
enum OfficialsSource: String, CaseIterable, Sendable {
    case governors
    case federal
    case executive
    case legislators

    var fileName: String {
        self == .legislators ? "legislators-current" : rawValue
    }

    var url: URL {
        switch self {
        case .legislators, .executive:
            return URL(string: "https://unitedstates.github.io/congress-legislators/\(fileName).json")!
        case .governors, .federal:
            // Not in congress-legislators, or not kept current there; maintained in the app's own repo.
            return URL(string: "https://raw.githubusercontent.com/badriram/citizenship-test/main/data/\(fileName).json")!
        }
    }

    enum Payload {
        case governors([String: String])
        case federal(speaker: OfficeTerm, chiefJustice: OfficeTerm)
        case executive(president: String?, vicePresident: String?)
        case legislators(senators: [String: [String]], representatives: [String: String], speaker: OfficeTerm?)
    }

    /// Decodes a file, returning nil unless it is complete enough to replace good data.
    func parse(_ data: Data, today: String) -> Payload? {
        switch self {
        case .governors: return Self.parseGovernors(data)
        case .federal: return Self.parseFederal(data)
        case .executive: return Self.parseExecutive(data, today: today)
        case .legislators: return Self.parseLegislators(data, today: today)
        }
    }

    /// The `updated` date inside the hand-maintained files.
    static func updatedDay(in data: Data) -> String? {
        struct Header: Decodable { let updated: String }
        return (try? JSONDecoder().decode(Header.self, from: data))?.updated
    }

    // MARK: - Parsers

    private static func parseGovernors(_ data: Data) -> Payload? {
        struct File: Decodable { let updated: String; let governors: [String: String] }
        guard let file = try? JSONDecoder().decode(File.self, from: data), file.updated.isISODay else { return nil }
        let names = file.governors.filter { isPlausibleName($0.value) }
        guard statesData.allSatisfy({ names[$0.id] != nil }) else { return nil }
        return .governors(names)
    }

    private static func parseFederal(_ data: Data) -> Payload? {
        struct File: Decodable { let updated: String; let speakerOfHouse: OfficeTerm; let chiefJustice: OfficeTerm }
        guard let file = try? JSONDecoder().decode(File.self, from: data), file.updated.isISODay else { return nil }
        for term in [file.speakerOfHouse, file.chiefJustice] {
            guard term.start.isISODay, term.end?.isISODay ?? true,
                  term.name.map(isPlausibleName) ?? true else { return nil }
        }
        return .federal(speaker: file.speakerOfHouse, chiefJustice: file.chiefJustice)
    }

    private static func parseExecutive(_ data: Data, today: String) -> Payload? {
        guard let records = try? JSONDecoder().decode([ExecutiveRecord].self, from: data) else { return nil }
        let terms = records.flatMap(\.terms)
        guard terms.contains(where: \.isPresident), terms.contains(where: \.isVicePresident) else { return nil }

        var president: String?
        var vicePresident: String?
        for record in records {
            guard let term = record.currentTerm(on: today), term.end > today else { continue }
            if term.isPresident {
                president = record.displayName
            } else if term.isVicePresident {
                vicePresident = record.displayName
            }
        }
        return .executive(president: president, vicePresident: vicePresident)
    }

    private static func parseLegislators(_ data: Data, today: String) -> Payload? {
        guard let records = try? JSONDecoder().decode([LegislatorRecord].self, from: data) else { return nil }

        var senators: [String: [String]] = [:]
        var representatives: [String: String] = [:]
        for record in records {
            guard let term = record.currentTerm(on: today), let state = term.state,
                  isPlausibleName(record.displayName) else { continue }
            if term.isSenator {
                senators[state, default: []].append(record.displayName)
            } else if term.isRepresentative {
                representatives["\(state)-\(term.district ?? 0)"] = record.displayName
            }
        }
        // Vacancies are normal; a truncated or reshaped file is not.
        guard senators.count == 50, representatives.count >= 400 else { return nil }
        return .legislators(senators: senators, representatives: representatives,
                            speaker: latestSpeaker(in: records, today: today))
    }

    /// The most recent Speaker role in the feed. Roles are often published without an end date,
    /// but a Speaker never outlasts the Congress that elected them.
    static func latestSpeaker(in records: [LegislatorRecord], today: String) -> OfficeTerm? {
        records.flatMap { record in
            (record.leadershipRoles ?? []).compactMap { role -> OfficeTerm? in
                guard role.title == "Speaker of the House", let start = role.start,
                      start.isISODay, start <= today else { return nil }
                let congressEnd = record.terms.last {
                    $0.isRepresentative && $0.start <= start && start < $0.end
                }?.end
                return OfficeTerm(name: record.displayName, start: start,
                                  end: [role.end, congressEnd].compactMap { $0 }.min())
            }
        }
        .max { $0.start < $1.start }
    }

    private static func isPlausibleName(_ name: String) -> Bool {
        !name.isBlank && name.count <= 80 && !name.contains(where: \.isNewline)
    }
}
