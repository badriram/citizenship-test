import XCTest
@testable import US_Civics_Ready

/// Answers requests from canned responses and records what was asked.
private final class FakeServer: @unchecked Sendable {
    struct Reply { var status = 200; var body = Data(); var etag: String? }
    private let lock = NSLock()
    private var replies: [String: Reply] = [:]
    private var log: [URLRequest] = []

    func set(_ source: OfficialsSource, _ reply: Reply?) {
        lock.withLock { replies[source.url.absoluteString] = reply }
    }

    var requests: [URLRequest] { lock.withLock { log } }
    func clearLog() { lock.withLock { log = [] } }

    func respond(_ request: URLRequest) throws -> (Data, URLResponse) {
        try lock.withLock {
            log.append(request)
            guard let reply = replies[request.url!.absoluteString] else { throw URLError(.notConnectedToInternet) }
            let unchanged = reply.etag != nil && request.value(forHTTPHeaderField: "If-None-Match") == reply.etag
            let response = HTTPURLResponse(
                url: request.url!, statusCode: unchanged ? 304 : reply.status, httpVersion: nil,
                headerFields: reply.etag.map { ["ETag": $0] } ?? [:])!
            return (unchanged ? Data() : reply.body, response)
        }
    }
}

@MainActor
final class LegislatorStoreTests: XCTestCase {
    private var root: URL!
    private var bundle: URL { root.appendingPathComponent("bundle") }
    private var cache: URL { root.appendingPathComponent("cache") }
    private var defaults: UserDefaults!
    private var suite = ""
    private var server: FakeServer!
    private var clock = Date()

    override func setUp() async throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: bundle, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: cache, withIntermediateDirectories: true)
        suite = "LegislatorStoreTests.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suite)
        server = FakeServer()
        clock = day("2026-12-29")

        try write(governors("Bundled Governor", updated: "2026-12-29"), "governors", in: bundle)
        try write(federal(speaker: "Mike Johnson"), "federal", in: bundle)
        try write(executive(), "executive", in: bundle)
        try write(legislators(senator: "Bundled Senator"), "legislators-current", in: bundle)
        try write(["fetched": "2026-12-29T00:00:00Z"], "snapshots", in: bundle)
    }

    override func tearDown() async throws {
        defaults.removePersistentDomain(forName: suite)
        try FileManager.default.removeItem(at: root)
    }

    // MARK: - When to check

    func testChecksAgainOnlyAfterADay() async throws {
        try serveAll()
        let store = makeStore()
        await store.refreshIfNeeded()
        XCTAssertEqual(server.requests.count, 4)

        clock += 23 * 3600
        await store.refreshIfNeeded()
        XCTAssertEqual(server.requests.count, 4)

        // The same running app, as when it returns to the foreground.
        clock += 2 * 3600
        await store.refreshIfNeeded()
        XCTAssertEqual(server.requests.count, 8)
    }

    func testForcedCheckIgnoresTheInterval() async throws {
        try serveAll()
        let store = makeStore()
        await store.refreshIfNeeded()
        await store.refreshIfNeeded(force: true)
        XCTAssertEqual(server.requests.count, 8)
    }

    func testClockMovedBackStillChecks() async throws {
        try serveAll()
        let store = makeStore()
        await store.refreshIfNeeded()
        clock -= 40 * 86400
        await store.refreshIfNeeded()
        XCTAssertEqual(server.requests.count, 8)
    }

    func testUnchangedFileIsNotDownloadedAgain() async throws {
        try serveAll()
        await makeStore().refreshIfNeeded()
        clock += 2 * 86400
        server.clearLog()

        let relaunched = makeStore()
        await relaunched.refreshIfNeeded()
        XCTAssertEqual(server.requests.compactMap { $0.value(forHTTPHeaderField: "If-None-Match") }.count, 4)
        XCTAssertEqual(relaunched.governors["AK"], "Live Governor")
        XCTAssertEqual(relaunched.lastRefreshed, clock)

        // "Not modified" counts as checked.
        await relaunched.refreshIfNeeded()
        XCTAssertEqual(server.requests.count, 4)
    }

    func testOneFailureDoesNotHoldBackTheOthersAndIsRetriedSoon() async throws {
        try serveAll()
        server.set(.legislators, .init(status: 503))
        let store = makeStore()
        await store.refreshIfNeeded()
        XCTAssertEqual(store.governors["AK"], "Live Governor")
        XCTAssertEqual(store.senatorsForState("OH"), ["Bundled Senator"])
        XCTAssertNotNil(store.loadError)

        server.clearLog()
        server.set(.legislators, .init(body: try json(legislators(senator: "Live Senator"))))
        clock += 60
        await store.refreshIfNeeded()
        XCTAssertEqual(server.requests.map(\.url), [OfficialsSource.legislators.url])
        XCTAssertEqual(store.senatorsForState("OH"), ["Live Senator"])
        XCTAssertNil(store.loadError)
    }

    func testOfflineShowsBundledData() async {
        let store = makeStore()
        await store.refreshIfNeeded()
        XCTAssertEqual(store.governors["AK"], "Bundled Governor")
        XCTAssertEqual(store.displayName(of: .speakerOfHouse), "Mike Johnson")
        XCTAssertNil(store.lastRefreshed)
    }

    // MARK: - Validation

    func testBadDownloadsNeverReplaceGoodData() async throws {
        try serveAll()
        let store = makeStore()
        await store.refreshIfNeeded()

        var partial = governors("Wrong", updated: "2027-01-01")
        partial["governors"] = ["AK": "Wrong"]
        let truncated = try json(legislators(senator: "Wrong")).dropLast(100)
        server.set(.governors, .init(body: try json(partial)))
        server.set(.legislators, .init(body: Data(truncated)))
        server.set(.executive, .init(body: Data("<html>Sign in to Wi-Fi</html>".utf8)))
        server.set(.federal, .init(body: Data("{}".utf8)))
        await store.refreshIfNeeded(force: true)

        for current in [store, makeStore(loaded: true)] {
            XCTAssertEqual(current.governors["AK"], "Live Governor")
            XCTAssertEqual(current.senatorsForState("OH"), ["Live Senator"])
            XCTAssertEqual(current.president, "Pat President")
            XCTAssertEqual(current.displayName(of: .speakerOfHouse), "Mike Johnson")
        }
    }

    func testValidationRejectsShortOrBlankFiles() throws {
        var blank = governors("Name", updated: "2026-12-29")
        blank["governors"] = Dictionary(uniqueKeysWithValues: statesData.map { ($0.id, $0.id == "TX" ? " " : "Name") })
        XCTAssertNil(OfficialsSource.governors.parse(try json(blank), today: "2026-12-29"))

        let few = Array(legislators(senator: "S").prefix(200))
        XCTAssertNil(OfficialsSource.legislators.parse(try json(few), today: "2026-12-29"))
        XCTAssertNil(OfficialsSource.executive.parse(Data("[]".utf8), today: "2026-12-29"))
    }

    // MARK: - Load order

    func testCachedDataIsShownOnRelaunch() async throws {
        try serveAll()
        await makeStore().refreshIfNeeded()
        let relaunched = makeStore(loaded: true)
        XCTAssertEqual(relaunched.governors["AK"], "Live Governor")
        XCTAssertEqual(relaunched.senatorsForState("OH"), ["Live Senator"])
    }

    func testOlderCacheDoesNotOverrideNewerBundle() async throws {
        // What version 1.3 leaves behind: files with no record of when they were checked.
        try write(governors("Old Governor", updated: "2026-11-11"), "governors", in: cache)
        try write(legislators(senator: "Old Senator"), "legislators-current", in: cache)
        try setModified("legislators-current", "2026-12-20")
        let store = makeStore()
        await store.refreshIfNeeded() // offline: the failed check must not bring the old file back
        XCTAssertEqual(store.governors["AK"], "Bundled Governor")
        XCTAssertEqual(store.senatorsForState("OH"), ["Bundled Senator"])

        try setModified("legislators-current", "2026-12-30")
        XCTAssertEqual(makeStore(loaded: true).senatorsForState("OH"), ["Old Senator"])
    }

    func testCorruptCacheFallsBackToBundle() throws {
        try Data("{\"updated\":\"2027-01-01\"".utf8).write(to: cache.appendingPathComponent("governors.json"))
        XCTAssertEqual(makeStore(loaded: true).governors["AK"], "Bundled Governor")
    }

    // MARK: - Speaker

    func testSpeakerComesFromTheSourceThatChangedLast() {
        let johnson = OfficeTerm(name: "Mike Johnson", start: "2025-01-03", end: "2027-01-03")
        let next = OfficeTerm(name: "New Speaker", start: "2027-01-03", end: "2029-01-03")
        func resolve(_ published: OfficeTerm?, _ feed: OfficeTerm?, _ today: String) -> Officeholder {
            .resolve(published: published, feed: feed, today: today)
        }
        XCTAssertEqual(resolve(johnson, johnson, "2027-01-02"), .named("Mike Johnson"))
        XCTAssertEqual(resolve(johnson, johnson, "2027-01-03"), .unconfirmed)
        XCTAssertEqual(resolve(next, johnson, "2027-01-04"), .named("New Speaker"))
        XCTAssertEqual(resolve(johnson, next, "2027-01-04"), .named("New Speaker"))
        // Entered early: not in office yet.
        XCTAssertEqual(resolve(johnson, next, "2027-01-02"), .named("Mike Johnson"))
        // Left mid-term, recorded by either source.
        let leftEarly = OfficeTerm(name: "Mike Johnson", start: "2025-01-03", end: "2026-06-01")
        XCTAssertEqual(resolve(johnson, leftEarly, "2026-07-01"), .unconfirmed)
        XCTAssertEqual(resolve(OfficeTerm(name: nil, start: "2026-06-01", end: nil), johnson, "2026-07-01"), .unconfirmed)
        XCTAssertEqual(resolve(nil, nil, "2026-07-01"), .unknown)
    }

    func testFeedSpeakerWithoutEndDateLapsesWithTheCongress() throws {
        let records = try JSONDecoder().decode([LegislatorRecord].self, from: json([
            person("Mike Johnson", term("rep", "LA", 4, "2025-01-03", "2027-01-03"),
                   roles: [["title": "Speaker of the House", "chamber": "house", "start": "2023-10-25", "end": "2025-01-03"],
                           ["title": "Speaker of the House", "chamber": "house", "start": "2025-01-03"]]),
        ]))
        XCTAssertEqual(OfficialsSource.latestSpeaker(in: records, today: "2026-12-29"),
                       OfficeTerm(name: "Mike Johnson", start: "2025-01-03", end: "2027-01-03"))
    }

    func testAnswersFollowTheOfficeholder() async throws {
        let question = questionsData.first { $0.federalOffice == .speakerOfHouse }!
        let store = makeStore(loaded: true)
        XCTAssertEqual(question.answersForState(nil, legislators: store, district: nil), ["Mike Johnson"])

        clock = day("2027-01-04")
        XCTAssertEqual(store.holder(of: .speakerOfHouse), .unconfirmed)
        XCTAssertFalse(question.answersForState(nil, legislators: store, district: nil).contains("Mike Johnson"))
        for _ in 0..<20 {
            XCTAssertFalse(QuizEngine(state: nil, legislatorStore: store).questions.contains(question))
        }

        // Same surname, different person.
        server.set(.federal, .init(body: try json(federal(speaker: "Dusty Johnson", start: "2027-01-03", end: "2029-01-03"))))
        await store.refreshIfNeeded()
        XCTAssertEqual(question.answersForState(nil, legislators: store, district: nil), ["Dusty Johnson"])
    }

    func testAnswerVariantsSurviveWhileTheSamePersonServes() {
        let store = makeStore(loaded: true)
        XCTAssertEqual(store.answers(for: .chiefJustice, standard: ["John G. Roberts, Jr.", "John Roberts"]),
                       ["John G. Roberts, Jr.", "John Roberts"])
        XCTAssertEqual(store.answers(for: .vicePresident, standard: ["JD Vance", "James David Vance"]),
                       ["JD Vance", "James David Vance"])
        XCTAssertEqual(store.answers(for: .president, standard: ["Someone Else"]), ["Pat President"])
    }

    func testTermThatHasNotStartedIsIgnored() throws {
        let record = try JSONDecoder().decode(LegislatorRecord.self, from: json(
            person("New Member", term("rep", "OH", 1, "2027-01-03", "2029-01-03"))))
        XCTAssertNil(record.currentTerm(on: "2027-01-02"))
        XCTAssertNotNil(record.currentTerm(on: "2027-01-03"))
    }

    // MARK: - The files that ship

    func testBundledFilesAreValidAndMatchTheFallbacks() throws {
        // As of the day federal.json was last edited, so this does not start failing on its own.
        let federalFile = try XCTUnwrap(Bundle.main.url(forResource: "federal", withExtension: "json"))
        let edited = try XCTUnwrap(OfficialsSource.updatedDay(in: Data(contentsOf: federalFile)))
        let store = LegislatorStore(cacheDirectory: nil, defaults: defaults, now: { self.day(edited) })
        store.loadLocal()
        XCTAssertNotNil(Bundle.main.url(forResource: "snapshots", withExtension: "json"))
        XCTAssertEqual(store.governors.count, 56)
        XCTAssertEqual(store.holder(of: .speakerOfHouse), .named(federalData.speakerOfHouse))
        XCTAssertEqual(store.holder(of: .chiefJustice), .named(federalData.chiefJustice))
        for state in statesData where state.id != "DC" {
            XCTAssertEqual(store.governors[state.id], state.governor)
            XCTAssertEqual(Set(store.senators[state.id] ?? []), Set(state.senators), state.id)
        }
    }

    // MARK: - Fixtures

    private func makeStore(loaded: Bool = false) -> LegislatorStore {
        let server = server!, bundle = bundle
        let store = LegislatorStore(
            bundledURL: { bundle.appendingPathComponent("\($0).json") }, cacheDirectory: cache, defaults: defaults,
            fetch: { try server.respond($0) }, now: { self.clock })
        if loaded { store.loadLocal() }
        return store
    }

    private func serveAll() throws {
        server.set(.governors, .init(body: try json(governors("Live Governor", updated: "2026-12-30")), etag: "g"))
        server.set(.federal, .init(body: try json(federal(speaker: "Mike Johnson")), etag: "f"))
        server.set(.executive, .init(body: try json(executive()), etag: "e"))
        server.set(.legislators, .init(body: try json(legislators(senator: "Live Senator")), etag: "l"))
    }

    private func day(_ iso: String) -> Date { ISO8601DateFormatter().date(from: "\(iso)T17:00:00Z")! }
    private func json(_ value: Any) throws -> Data { try JSONSerialization.data(withJSONObject: value) }

    private func write(_ value: Any, _ name: String, in directory: URL) throws {
        try json(value).write(to: directory.appendingPathComponent("\(name).json"))
    }

    private func setModified(_ name: String, _ iso: String) throws {
        try FileManager.default.setAttributes(
            [.modificationDate: day(iso)], ofItemAtPath: cache.appendingPathComponent("\(name).json").path)
    }

    private func governors(_ name: String, updated: String) -> [String: Any] {
        ["updated": updated, "governors": Dictionary(uniqueKeysWithValues: statesData.map { ($0.id, name) })]
    }

    private func federal(speaker: String, start: String = "2025-01-03", end: String = "2027-01-03") -> [String: Any] {
        ["updated": "2026-12-29",
         "speakerOfHouse": ["name": speaker, "start": start, "end": end],
         "chiefJustice": ["name": "John G. Roberts, Jr.", "start": "2005-09-29", "end": NSNull()]]
    }

    private func executive() -> [[String: Any]] {
        [person("Pat President", ["type": "prez", "start": "2025-01-20", "end": "2029-01-20"]),
         person("J.D. Vance", ["type": "viceprez", "start": "2025-01-20", "end": "2029-01-20"])]
    }

    private func legislators(senator: String) -> [[String: Any]] {
        statesData.filter { $0.id != "DC" }.map { person(senator, term("sen", $0.id, nil, "2025-01-03", "2031-01-03")) }
            + (1...435).map { person("Rep \($0)", term("rep", "OH", $0, "2025-01-03", "2027-01-03")) }
    }

    private func term(_ type: String, _ state: String, _ district: Int?, _ start: String, _ end: String) -> [String: Any] {
        var term: [String: Any] = ["type": type, "state": state, "start": start, "end": end]
        term["district"] = district
        return term
    }

    private func person(_ name: String, _ term: [String: Any], roles: [[String: Any]]? = nil) -> [String: Any] {
        var record: [String: Any] = [
            "id": ["bioguide": "X"], "name": ["first": "F", "last": "L", "official_full": name],
            "bio": [String: String](), "terms": [term]]
        record["leadership_roles"] = roles
        return record
    }
}
