import Foundation

/// Current officials, from files bundled with the app, cached on disk, and checked daily.
@Observable
final class LegislatorStore {
    private(set) var senators: [String: [String]] = [:]       // state code → [names]
    private(set) var representatives: [String: String] = [:]   // "CA-12" → name
    private(set) var president: String?
    private(set) var vicePresident: String?
    private(set) var governors: [String: String] = [:]          // state code → name
    /// When every source was last confirmed current; nil until each has succeeded once.
    private(set) var lastRefreshed: Date?
    private(set) var isLoading = false
    private(set) var loadError: String?

    private var publishedSpeaker: OfficeTerm?
    private var feedSpeaker: OfficeTerm?
    private var chiefJustice: OfficeTerm?

    typealias Fetch = @Sendable (URLRequest) async throws -> (Data, URLResponse)

    private static let checkInterval: TimeInterval = 24 * 60 * 60

    @ObservationIgnored private let bundledURL: (String) -> URL?
    @ObservationIgnored private let cacheDirectory: URL?
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let fetch: Fetch
    @ObservationIgnored private let now: () -> Date

    // Single in-flight refresh, so rapid successive callers coalesce onto one
    // download instead of each starting their own.
    @ObservationIgnored private var refreshTask: Task<Void, Never>?
    @ObservationIgnored private var hasLoadedLocal = false
    /// Sources whose cached file is what is showing now, so "not modified" needs no reload.
    @ObservationIgnored private var showingCache: Set<OfficialsSource> = []

    init(
        bundledURL: @escaping (String) -> URL? = { Bundle.main.url(forResource: $0, withExtension: "json") },
        cacheDirectory: URL? = try? FileManager.default.url(for: .cachesDirectory, in: .userDomainMask, appropriateFor: nil, create: true),
        defaults: UserDefaults = .standard,
        fetch: @escaping Fetch = { try await URLSession.shared.data(for: $0) },
        now: @escaping () -> Date = Date.init
    ) {
        self.bundledURL = bundledURL
        self.cacheDirectory = cacheDirectory
        self.defaults = defaults
        self.fetch = fetch
        self.now = now
    }

    // MARK: - Loading

    /// Shows the newer of the bundled and cached copy of each file. No network.
    @MainActor
    func loadLocal() {
        hasLoadedLocal = true
        let today = now().isoDay
        for source in OfficialsSource.allCases {
            let bundled = bundledURL(source.fileName).flatMap { try? Data(contentsOf: $0) }
            let cached = cachedFile(source).flatMap { try? Data(contentsOf: $0) }

            if let cached, cacheIsCurrent(source, cached: cached, bundled: bundled),
               let payload = source.parse(cached, today: today) {
                apply(payload)
                showingCache.insert(source)
            } else if let bundled, let payload = source.parse(bundled, today: today) {
                apply(payload)
                showingCache.remove(source)
            }
        }
        updateLastRefreshed()
    }

    /// Checks every source not confirmed in the last day, or all of them when forced.
    @MainActor
    func refreshIfNeeded(force: Bool = false) async {
        if !hasLoadedLocal { loadLocal() }

        // Join an already-running refresh rather than launching a duplicate.
        if let inFlight = refreshTask {
            await inFlight.value
            return
        }
        let due = OfficialsSource.allCases.filter { force || isDue($0) }
        guard !due.isEmpty else { return }

        let task = Task { @MainActor in
            await performRefresh(due)
        }
        refreshTask = task
        await task.value
        refreshTask = nil
    }

    @MainActor
    private func performRefresh(_ sources: [OfficialsSource]) async {
        isLoading = true
        loadError = nil
        defer { isLoading = false }

        // Side by side and independent: a source that fails keeps its current data and stays
        // due, so it is retried on the next launch or return to the app.
        let failed = await withTaskGroup(of: Bool.self) { group in
            for source in sources {
                group.addTask { @MainActor in
                    do {
                        try await self.check(source)
                        return false
                    } catch {
                        return true
                    }
                }
            }
            return await group.contains(true)
        }
        if failed {
            loadError = "Couldn't check everything for updates. Showing saved data."
        }
        updateLastRefreshed()
    }

    @MainActor
    private func check(_ source: OfficialsSource) async throws {
        // The system cache would answer "not modified" itself; the ETag is ours to manage.
        var request = URLRequest(url: source.url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 30)
        let cached = cachedFile(source)
        if cached != nil, let etag = defaults.string(forKey: etagKey(source)) {
            request.setValue(etag, forHTTPHeaderField: "If-None-Match")
        }

        let today = now().isoDay
        let (data, response) = try await fetch(request)
        guard let response = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }

        switch response.statusCode {
        case 200:
            guard let payload = await Self.parse(source, data, today: today) else {
                throw URLError(.cannotParseResponse)
            }
            apply(payload)
            showingCache.remove(source)
            // Without an ETag the next check downloads in full, so a failed write heals itself.
            defaults.removeObject(forKey: etagKey(source))
            try writeCache(data, for: source)
            showingCache.insert(source)
            if let etag = response.value(forHTTPHeaderField: "ETag") {
                defaults.set(etag, forKey: etagKey(source))
            }
        case 304:
            if !showingCache.contains(source) {
                guard let cached, let saved = try? Data(contentsOf: cached),
                      let payload = await Self.parse(source, saved, today: today) else {
                    defaults.removeObject(forKey: etagKey(source))
                    throw URLError(.cannotParseResponse)
                }
                apply(payload)
                showingCache.insert(source)
            }
        default:
            throw URLError(.badServerResponse)
        }
        defaults.set(now(), forKey: checkedKey(source))
    }

    /// Off the main actor: the legislator file is over a megabyte.
    private nonisolated static func parse(_ source: OfficialsSource, _ data: Data, today: String) async -> OfficialsSource.Payload? {
        await Task.detached { source.parse(data, today: today) }.value
    }

    @MainActor
    private func apply(_ payload: OfficialsSource.Payload) {
        switch payload {
        case .governors(let names):
            governors = names
        case .federal(let speaker, let justice):
            publishedSpeaker = speaker
            chiefJustice = justice
        case .executive(let newPresident, let newVicePresident):
            president = newPresident
            vicePresident = newVicePresident
        case .legislators(let newSenators, let newRepresentatives, let speaker):
            senators = newSenators
            representatives = newRepresentatives
            feedSpeaker = speaker
        }
    }

    // MARK: - Lookups

    func senatorsForState(_ stateCode: String) -> [String] {
        if let live = senators[stateCode], !live.isEmpty {
            return live
        }
        // Fallback to StatesData
        return statesData.first { $0.id == stateCode }?.senators ?? []
    }

    func governorForState(_ stateCode: String) -> String? {
        if let live = governors[stateCode] { return live }
        return statesData.first { $0.id == stateCode }?.governor
    }

    func representativeForDistrict(state: String, district: Int) -> String? {
        let key = "\(state)-\(district)"
        return representatives[key]
    }

    func allRepresentativesForState(_ state: String) -> [String] {
        representatives
            .filter { $0.key.hasPrefix("\(state)-") }
            .sorted { $0.key < $1.key }
            .map { $0.value }
    }

    func holder(of office: FederalOffice) -> Officeholder {
        // Evaluated on every read, so a term that ends while the app is open stops counting.
        let today = now().isoDay
        switch office {
        case .president: return president.map(Officeholder.named) ?? .unknown
        case .vicePresident: return vicePresident.map(Officeholder.named) ?? .unknown
        case .speakerOfHouse: return .resolve(published: publishedSpeaker, feed: feedSpeaker, today: today)
        case .chiefJustice: return .resolve(published: chiefJustice, today: today)
        }
    }

    func displayName(of office: FederalOffice) -> String {
        switch holder(of: office) {
        case .named(let name): return name
        case .unconfirmed: return "To be confirmed — see uscis.gov/citizenship/testupdates"
        case .unknown:
            switch office {
            case .president: return federalData.president
            case .vicePresident: return federalData.vicePresident
            case .speakerOfHouse: return federalData.speakerOfHouse
            case .chiefJustice: return federalData.chiefJustice
            }
        }
    }

    /// `standard` is the hand-written answer list, which has the variants USCIS accepts. It is
    /// used for as long as it names the person now in office.
    func answers(for office: FederalOffice, standard: [String]) -> [String] {
        guard holder(of: office) != .unknown else { return standard }
        let current = displayName(of: office)
        return standard.contains { Self.nameKey($0) == Self.nameKey(current) } ? standard : [current]
    }

    // "J.D. Vance" and "JD Vance" are one person; "Dusty Johnson" and "Mike Johnson" are not.
    private static func nameKey(_ name: String) -> String {
        name.lowercased().filter { $0.isLetter || $0 == " " }
    }

    // MARK: - Freshness

    private func etagKey(_ source: OfficialsSource) -> String { "officials.\(source.rawValue).etag" }
    private func checkedKey(_ source: OfficialsSource) -> String { "officials.\(source.rawValue).checked" }

    private func isDue(_ source: OfficialsSource) -> Bool {
        guard cachedFile(source) != nil,
              let last = defaults.object(forKey: checkedKey(source)) as? Date else { return true }
        let age = now().timeIntervalSince(last)
        // Negative when the clock was moved back; do not wait for it to catch up.
        return age < 0 || age >= Self.checkInterval
    }

    private func updateLastRefreshed() {
        let dates = OfficialsSource.allCases.compactMap { defaults.object(forKey: checkedKey($0)) as? Date }
        lastRefreshed = dates.count == OfficialsSource.allCases.count ? dates.min() : nil
    }

    /// False when an app update shipped data newer than what an older version had cached.
    private func cacheIsCurrent(_ source: OfficialsSource, cached: Data, bundled: Data?) -> Bool {
        guard let bundled else { return true }
        switch source {
        case .governors, .federal:
            guard let bundledDay = OfficialsSource.updatedDay(in: bundled) else { return true }
            return (OfficialsSource.updatedDay(in: cached) ?? "") >= bundledDay
        case .executive, .legislators:
            // These carry no date. Compare when each copy was last known to match the source.
            guard let snapshot = snapshotDate else { return true }
            guard let confirmed = defaults.object(forKey: checkedKey(source)) as? Date ?? cachedFileDate(source) else {
                return false
            }
            return confirmed >= snapshot
        }
    }

    /// When Tools/snapshots/refresh.py fetched the bundled legislator and executive files.
    private var snapshotDate: Date? {
        struct Snapshots: Decodable { let fetched: Date }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return bundledURL("snapshots")
            .flatMap { try? Data(contentsOf: $0) }
            .flatMap { try? decoder.decode(Snapshots.self, from: $0) }?.fetched
    }

    // MARK: - Disk cache

    private func cacheURL(_ source: OfficialsSource) -> URL? {
        cacheDirectory?.appendingPathComponent("\(source.fileName).json")
    }

    private func cachedFile(_ source: OfficialsSource) -> URL? {
        cacheURL(source).flatMap { FileManager.default.fileExists(atPath: $0.path) ? $0 : nil }
    }

    /// Version 1.3 cached these files without recording when, but the file's own date says.
    private func cachedFileDate(_ source: OfficialsSource) -> Date? {
        cachedFile(source).flatMap {
            try? FileManager.default.attributesOfItem(atPath: $0.path)[.modificationDate] as? Date
        }
    }

    private func writeCache(_ data: Data, for source: OfficialsSource) throws {
        guard let fileURL = cacheURL(source) else { throw CocoaError(.fileNoSuchFile) }
        try data.write(to: fileURL, options: .atomic)
        try FileManager.default.setAttributes(
            [.protectionKey: FileProtectionType.complete],
            ofItemAtPath: fileURL.path
        )
    }
}
