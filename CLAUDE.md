# Citizenship Test App

iOS app to study for the US citizenship naturalization test. 128 USCIS civics questions with flashcards, practice tests, and progress tracking.

## Build & Run

```bash
# Regenerate Xcode project from project.yml (requires xcodegen)
xcodegen generate

# Build
xcodebuild -project CitizenshipTest.xcodeproj -scheme CitizenshipTest -destination 'platform=iOS Simulator,name=iPhone 17' build

# Unit tests
make test

# Before a release: refresh the bundled legislator and executive files
make snapshots
```

- Requires Xcode 16+ with iOS 17+ SDK
- No external dependencies — uses only Apple frameworks (SwiftUI, SwiftData, NaturalLanguage, CoreLocation)
- CloudKit/iCloud sync is enabled via entitlements

## Architecture

**Pattern:** MVVM with `@Observable` and SwiftData. No third-party packages.

### Directory Structure

```
CitizenshipTest/
├── CitizenshipTestApp.swift     # Entry point, injects LegislatorStore via .environment()
├── ContentView.swift            # NavigationStack with AppDestination routing
├── Models/
│   ├── Question.swift           # Question struct + StateAnswerKey enum + answersForState overloads
│   ├── UserSettings.swift       # @Model — selectedStateId, selectedDistrict, districtResolutionMethod
│   ├── QuestionProgress.swift   # @Model — study progress per question (status, streak, etc.)
│   ├── Category.swift           # QuestionCategory enum (10 categories)
│   ├── StateInfo.swift          # State struct (id, name, capital, governor, senators)
│   ├── FederalInfo.swift        # Federal officials struct
│   ├── Legislator.swift         # Codable structs for congress-legislators JSON
│   ├── Executive.swift          # Codable structs for executive.json
│   └── OfficeTerm.swift         # Dated office terms; resolves who is Speaker / Chief Justice
├── Data/
│   ├── QuestionsData.swift      # 128 hardcoded USCIS questions
│   ├── StatesData.swift         # 50 states + DC with governors, capitals, senators (fallback data)
│   └── FederalData.swift        # President, VP, speaker, chief justice (last fallback only)
├── Services/
│   ├── LegislatorStore.swift    # @Observable — loads/caches/refreshes officials, one source at a time
│   ├── OfficialsSource.swift    # The four source files: URL, validation, parsing
│   ├── DistrictResolver.swift   # @Observable — CoreLocation + Census Geocoder API for district lookup
│   ├── AnswerMatcher.swift      # Fuzzy answer matching (stop words, stem matching, abbreviations)
│   ├── SemanticMatcher.swift    # NLEmbedding cosine similarity matching (threshold 0.70)
│   ├── QuizEngine.swift         # @Observable — 20-question practice test engine
│   └── ProgressTracker.swift    # SwiftData CRUD for QuestionProgress
├── Views/
│   ├── Home/
│   │   ├── HomeView.swift       # Main screen — location, officials, study mode buttons
│   │   ├── DistrictSelectorView.swift  # (unused — inlined into HomeView)
│   │   ├── StateSelectorView.swift     # (unused — inlined into HomeView)
│   │   └── ProgressSummaryView.swift   # Studied/Mastered/Review counts via @Query
│   ├── Flashcards/              # Flashcard study mode with flip animation
│   ├── PracticeTest/            # 20-question timed test with results review
│   ├── Review/                  # Browse all 128 questions by category
│   └── Components/              # CategoryFilterView, InfoCardView
├── Extensions/
│   └── String+FuzzyMatch.swift  # normalized(), words(), levenshteinDistance(), extractCapitalizedNames()
└── Resources/
    ├── Assets.xcassets
    ├── legislators-current.json # Bundled snapshot from congress-legislators 
    ├── executive.json           # Bundled snapshot from congress-legislators
    └── snapshots.json           # When those two were fetched; written by make snapshots
```

## Key Design Decisions

### Live Legislator Data
- **Offline-first**: The newer of the bundled and cached copy of each file loads at launch. The network check is async and never blocks.
- **Fallback chain**: Network → newer of disk cache (Caches/) and bundle → StatesData.swift / FederalData.swift (hardcoded)
- **Cache vs bundle**: `governors.json` and `federal.json` compare their `updated` dates; the congress-legislators files carry no date, so the cache's last successful check is compared with `snapshots.json`. An app update can ship newer data than an old cache.
- **Checks**: Each source is checked when its last success is over a day old, at launch and on every return to the foreground. The refresh button always checks. Requests send the stored ETag, so an unchanged file costs a 304. A failed source keeps its data and is retried at the next launch or foreground.
- **Validation**: `OfficialsSource.parse` must accept a download before it replaces anything
- **Sources**: `unitedstates.github.io/congress-legislators/legislators-current.json` and `executive.json`; `data/governors.json` and `data/federal.json` in this repo
- **Governors**: `data/governors.json` in this repo (not in congress-legislators), fetched from raw.githubusercontent.com on `main` by both the iOS app and the vericall-platform web study page, and bundled in the app. Hand-maintained; `.github/workflows/governors-check.yml` watches for changes. Edit the file and bump `updated` when one is sworn in.
- **Speaker/Chief Justice**: `data/federal.json`, hand-maintained and fetched live like the governors file. congress-legislators also lists the Speaker (`leadership_roles`), but it added the role eight months late in 2025, so it only wins when its start date is later than ours. A Speaker's term ends with the Congress (January 3 of odd years): **add the new one, with start and end dates, as soon as the House elects them.** Until then the app says "To be confirmed" and leaves the question out of practice tests. Use a null name for a vacancy.
- **Federal questions**: `Question.federalOffice` marks the President, VP, Speaker and Chief Justice questions. The hand-written answers are used while they still name the officeholder; otherwise the live name replaces them.
- **Capitals**: Stay hardcoded

### Answer Matching (OR logic)
Answers are accepted if EITHER matcher succeeds:
1. **Fuzzy matcher** (fast) — stop-word-filtered content word overlap, stem-aware prefix matching (5+ chars), abbreviation expansion, name extraction
2. **Semantic matcher** (NLEmbedding) — `NLEmbedding.sentenceEmbedding` cosine similarity ≥ 0.70, skips short/numeric answers

### District Resolution
- Primary: CoreLocation → Census Geocoder coordinate API (`geocoding.geo.census.gov`)
- Fallback: ZIP code → CLGeocoder → coordinates → Census API
- Census API returns district key dynamically (e.g. "119th Congressional Districts") — parser finds key by substring match
- Auto-sets state from resolved location

### State-Specific Questions
Questions with `stateSpecific` key (`.senators`, `.governor`, `.capital`, `.representative`) resolve answers via:
- `answersForState(_:legislators:district:)` — prefers live LegislatorStore data, falls back to StatesData

### Governor check
`.github/workflows/governors-check.yml` runs daily (23:17 UTC). `Tools/governors/check.py` compares every state, DC and Puerto Rico in `data/governors.json` with Open States, using Wikidata as a second opinion and as the only check for AS, GU, MP and VI. `Tools/governors/publish.sh` then opens or updates one pull request (branch `governors-update`) for governors already in office, and one issue for anything unsettled. A person merges.
- Tests: `pip install -r Tools/governors/requirements.txt` in a venv, then `python3 Tools/governors/test_check.py` (needs `jq`)
- Opening pull requests needs the repo setting "Allow GitHub Actions to create and approve pull requests"; without it the issue links to the pushed branch
- Upstream names are untrusted: they must pass `valid_name()` and never go into a shell command

## Things to Watch

- `DistrictSelectorView.swift` and `StateSelectorView.swift` exist as files but are unused (their functionality is inlined into HomeView)
- `UserSettings` is a SwiftData `@Model` with CloudKit sync — schema changes need migration consideration
- Census Geocoder API is free/no-key but the congressional district key name changes each Congress session (handled by dynamic key lookup)
- `NLEmbedding.sentenceEmbedding(for: .english)` returns nil on some simulators — semantic matcher gracefully returns false, fuzzy still works
- `project.yml` excludes `Resources/*.json` from the main source glob and re-adds each JSON as a source with `buildPhase: resources`. XcodeGen has no target-level `resources:` key; one existed until 1.3 and was silently ignored, so the bundled JSON never shipped
