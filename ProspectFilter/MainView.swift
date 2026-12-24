import SwiftUI

/// Runs `operation` for each item with at most `limit` running concurrently,
/// returning results in the same order as `items` regardless of which finishes
/// first. `operation` is expected to handle its own per-item failure (return
/// `nil`, an empty collection, or a sentinel case) — this only bounds how many
/// run at once, so a broad search can't fire an unbounded burst of requests at
/// the MLB Stats API and have most of them silently time out or get rate-limited.
private func mapConcurrently<Item: Sendable, Result: Sendable>(
    _ items: [Item],
    limit: Int,
    operation: @escaping @Sendable (Item) async -> Result
) async -> [Result] {
    guard limit > 0, !items.isEmpty else { return [] }
    var indexed: [(Int, Result)] = []
    indexed.reserveCapacity(items.count)
    var nextIndex = 0
    await withTaskGroup(of: (Int, Result).self) { group in
        func addNext() {
            guard nextIndex < items.count else { return }
            let index = nextIndex
            let item = items[index]
            nextIndex += 1
            group.addTask { (index, await operation(item)) }
        }
        for _ in 0..<min(limit, items.count) { addNext() }
        while let result = await group.next() {
            indexed.append(result)
            addNext()
        }
    }
    return indexed.sorted { $0.0 < $1.0 }.map(\.1)
}

@MainActor
final class MainViewModel: ObservableObject {
    @Published var orgs: [Org] = []
    @Published private(set) var orgsLoadFailed = false
    private var loadingOrgs = false
    @Published var orgId: Int? = nil
    @Published var level: Int? = nil            // nil = every minor league level
    /// nil = the current season. A year only once the user picks an earlier
    /// one, so "current" keeps following the calendar.
    @Published var seasonChoice: Int? = nil
    @Published var maxAge: Int? = nil
    @Published var batterPos: BatterPosition = .any
    @Published var pitcherRole: PitcherRole = .all
    @Published var results: [MatchResult]? = nil
    @Published var searching = false
    @Published var errorMessage: String?
    /// Set when a team's roster or the age lookup failed and was skipped,
    /// rather than silently making the result count look complete.
    @Published var resultsIncomplete = false

    /// The mode the on-screen results were produced with. The list is rendered
    /// against this rather than the live picker, so flipping Batters/Pitchers
    /// can't reinterpret a batter list as pitchers before new results land.
    @Published private(set) var resultsMode: PlayerMode?
    /// The season the on-screen results were built from, so a search made just
    /// before the season rolls over still opens player details on that season.
    @Published private(set) var resultsSeason: Int?

    /// Set by the first Find tap, not when a search finishes, so a change made
    /// while that first search is still running re-runs it with the new settings.
    private var searchRequested = false
    private var debounceTask: Task<Void, Never>?
    private var searchTask: Task<Void, Never>?

    /// A search that is no longer the current one drops its results instead
    /// of publishing them, so a slow search can't land on top of a newer one
    /// — and can't clear `searching` out from under it.
    private var generation = TaskGeneration()

    /// The page a result opens on: the mode and season these results were built
    /// with, not the live pickers (see `resultsMode`).
    func page(for result: MatchResult) -> PickedPlayer {
        PickedPlayer(personId: result.personId, fullName: result.fullName,
                     isPitcher: resultsMode == .pitchers, season: resultsSeason ?? season)
    }

    /// Computed, not stored — a long-lived instance (the app is rarely force-quit)
    /// must still pick up a new season in April instead of freezing at
    /// whatever year it happened to be constructed in.
    var season: Int { seasonChoice ?? currentSeasonYear() }

    /// Earlier seasons a search can cover, newest first. 2021 is when the
    /// minor leagues took their present shape; before it the levels differ.
    static let firstSearchableSeason = 2021
    var pastSeasons: [Int] {
        Array((Self.firstSearchableSeason..<max(Self.firstSearchableSeason, currentSeasonYear())).reversed())
    }

    /// Caps how many roster requests run at once — "All organizations" with
    /// every level reads about 200 team rosters.
    private static let maxConcurrentRequests = 8

    /// Start a search, cancelling whatever was already in flight. The single
    /// entry point for both the button and the debounced auto-search, so there
    /// is only ever one live search.
    func startSearch(filters: FilterSet, mode: PlayerMode) {
        // Also cancels any pending debounced auto-search — otherwise a
        // filter edit's 700ms timer can still fire after this manual search
        // completes, re-running a stale duplicate search the user never asked for.
        debounceTask?.cancel()
        searchTask?.cancel()
        searchRequested = true
        if orgs.isEmpty { Task { await loadOrgs() } }
        // Bump here, not inside `search`: the cancelled search is superseded the
        // moment this returns, so it can't publish in the gap before the new
        // search's first resume.
        let token = generation.next()
        searchTask = Task { [weak self] in
            await self?.search(filters: filters, mode: mode, token: token)
        }
    }

    func scheduleAutoSearch(filters: FilterSet, mode: PlayerMode) {
        // Auto-search only after the user has run one search explicitly. A
        // search already running is NOT a reason to skip: it gets cancelled and
        // replaced below, otherwise a change made mid-search is dropped for good.
        guard searchRequested else { return }
        debounceTask?.cancel()
        debounceTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(700))
            guard !Task.isCancelled else { return }
            self?.startSearch(filters: filters, mode: mode)
        }
    }

    func loadOrgs() async {
        guard orgs.isEmpty, !loadingOrgs else { return }
        loadingOrgs = true; orgsLoadFailed = false
        defer { loadingOrgs = false }
        do {
            // Always this season's clubs, whichever season is being searched.
            let loaded = try await MLBClient.orgs(season: currentSeasonYear())
            orgs = loaded
            orgsLoadFailed = loaded.isEmpty
        } catch {
            if !Self.isCancellation(error) { orgsLoadFailed = true }
        }
    }

    // MARK: - Search

    private func search(filters: FilterSet, mode: PlayerMode, token mine: Int) async {
        guard generation.isCurrent(mine) else { return }
        searching = true; errorMessage = nil; results = nil; resultsMode = nil; resultsSeason = nil; resultsIncomplete = false
        // Only the current search may hand the UI back: a superseded one leaves
        // the spinner to the search that replaced it.
        defer { if generation.isCurrent(mine) { searching = false } }
        let lvl = level, org = orgId, mx = maxAge, ssn = season
        let bPos = batterPos, pRole = pitcherRole
        // IL badges, level notes and "released" all describe today, so they
        // belong only on the season in progress (or the one just finished).
        let isCurrentSeason = ssn == currentSeasonYear()

        do {
            // 1. The cohort's teams, then their rosters and every stat line at
            // the level(s), read side by side. All of it is remembered for a
            // few minutes (see MLBClient), so re-running after a filter tweak
            // gets here without touching the network.
            let teams = try await cohortTeams(orgId: org, level: lvl, season: ssn)
            let levels = lvl.map { [$0] } ?? Level.searchable
            async let tablesLoad = Self.loadTables(mode: mode, levels: levels, season: ssn)
            let (roster, rosterIncomplete, rosterStatus) = try await buildRoster(teams: teams, season: ssn)
            let tables = try await tablesLoad

            // 2. Mode filter. `isBatter`/`isPitcher` aren't opposites — a
            // two-way player is both, and should turn up in either search.
            let modeFiltered = roster.filter { p in
                mode == .batters ? p.isBatter : p.isPitcher
            }

            // 3. Position filter (pitchers' SP/RP split is applied on their stats)
            let posFiltered = mode == .batters ? modeFiltered.filter { bPos.matches($0.position) } : modeFiltered

            // 4. Age filter — map reused for display
            var ageMap: [Int: Int] = [:]
            var ageFetchIncomplete = false
            let candidates: [RosterPlayer]
            if let mx {
                let (ages, incomplete) = await MLBClient.seasonAges(personIds: posFiltered.map(\.personId), season: ssn)
                ageMap = ages
                ageFetchIncomplete = incomplete
                candidates = posFiltered.filter { p in
                    guard let a = ageMap[p.personId] else { return false }
                    return a <= mx
                }
            } else {
                candidates = posFiltered
            }

            // 5. Judge each candidate on the lines already in hand.
            var matched = candidates.compactMap { player in
                Self.evaluatePlayer(player, tables: tables, level: lvl, filters: filters,
                                    pitcherRole: pRole, age: ageMap[player.personId],
                                    showsStatus: isCurrentSeason)
            }

            // 6. Where each match stands today. A failure here (e.g. a timeout
            // on the extra lookups) must not discard results that steps 1-5
            // already found and filtered correctly.
            if isCurrentSeason {
                if let resolved = try? await resolveStatus(matched: matched, season: ssn, orgId: org, known: rosterStatus) {
                    matched = resolved
                } else if org != nil {
                    // Current clubs couldn't be checked: still leave out anyone
                    // this organization's own rosters list as released or gone.
                    matched = matched.filter { $0.departure == nil }
                }
            }

            // ≥ metrics (OBP, SB...) are better higher, so sort descending. ≤
            // metrics (ERA, K%...) are better lower — sorting descending for
            // those would put the worst still-qualifying value first.
            let firstComparator = mode == .batters
                ? filters.batterFilters.first?.comparator
                : filters.pitcherFilters.first?.comparator
            let sorted = matched.sorted { a, b in
                if let av = a.filterValues.first?.sortValue,
                   let bv = b.filterValues.first?.sortValue,
                   av != bv {
                    return firstComparator == .atMost ? av < bv : av > bv
                }
                return a.fullName < b.fullName
            }
            guard generation.isCurrent(mine) else { return }   // superseded
            results = sorted
            resultsMode = mode
            resultsSeason = ssn
            resultsIncomplete = rosterIncomplete || ageFetchIncomplete

        } catch {
            // A cancelled search was replaced on purpose — not something to report.
            guard generation.isCurrent(mine), !Self.isCancellation(error) else { return }
            // Nobody was checked, so there is no result list to show: an empty
            // one would read as "No players match".
            errorMessage = MLBClient.friendlyMessage(for: error)
        }
    }

    private static func isCancellation(_ error: Error) -> Bool {
        error is CancellationError || (error as? URLError)?.code == .cancelled
    }

    // MARK: - Cohort

    /// The minor league teams the cohort covers, highest level first. Team id
    /// settles the order within a level: a player listed by two teams keeps
    /// the first one's details, so the order must not depend on how the API
    /// happens to list the teams.
    private func cohortTeams(orgId: Int?, level: Int?, season: Int) async throws -> [Team] {
        try await MLBClient.teams(season: season)
            .filter { team in
                guard Level.searchable.contains(team.level) else { return false }
                if let level, team.level != level { return false }
                if let orgId, team.orgId != orgId { return false }
                return true
            }
            .sorted { ($0.level == $1.level) ? $0.id < $1.id : Level.order($0.level) < Level.order($1.level) }
    }

    /// Returns the candidate roster, whether any team's roster failed to load,
    /// and each team's personId → standing (reused when checking where the
    /// matches are today). `incomplete` is reported back rather than published
    /// directly — this runs inside a search that might already be superseded by
    /// the time it finishes, and only the caller knows whether it still is.
    private func buildRoster(teams: [Team], season: Int) async throws
        -> (roster: [RosterPlayer], incomplete: Bool, status: [Int: [Int: RosterStatus]]) {
        let loads: [Swift.Result<[RosterPlayer], Error>] = await mapConcurrently(teams, limit: Self.maxConcurrentRequests) { team in
            do {
                return .success(try await MLBClient.rosterPlayers(team: team, season: season))
            } catch {
                return .failure(error)
            }
        }

        var incomplete = false
        var firstFailure: Error?
        var kept: [Int: RosterPlayer] = [:]
        var order: [Int] = []
        var status: [Int: [Int: RosterStatus]] = [:]
        for (team, load) in zip(teams, loads) {
            switch load {
            case .failure(let error):
                incomplete = true
                if firstFailure == nil { firstFailure = error }
            case .success(let players):
                status[team.id] = Dictionary(players.map { ($0.personId, $0.status) }, uniquingKeysWith: { first, _ in first })
                for player in players {
                    if let earlier = kept[player.personId] {
                        // Listed by more than one team: the highest level is
                        // kept, except that a club that still has him beats
                        // one that has let him go.
                        if earlier.departure != nil, player.departure == nil { kept[player.personId] = player }
                    } else {
                        kept[player.personId] = player
                        order.append(player.personId)
                    }
                }
            }
        }
        // Every roster failing is a failed search, not a search nobody matched.
        if let firstFailure, status.isEmpty { throw firstFailure }
        return (order.compactMap { kept[$0] }, incomplete, status)
    }

    // MARK: - Stat lines

    /// level → player → season line, for the mode being searched.
    enum StatTables: Sendable {
        case batters([Int: [Int: BatterCounts]])
        case pitchers([Int: [Int: PitcherCounts]])
    }

    /// Loads the levels together. A level that fails to load fails the search:
    /// judging a combined line on the levels that did load would be wrong.
    nonisolated static func loadTables(mode: PlayerMode, levels: [Int], season: Int) async throws -> StatTables {
        switch mode {
        case .batters:
            return .batters(try await tables(levels: levels) { try await MLBClient.batterTable(level: $0, season: season) })
        case .pitchers:
            return .pitchers(try await tables(levels: levels) { try await MLBClient.pitcherTable(level: $0, season: season) })
        }
    }

    private nonisolated static func tables<Counts: Sendable>(
        levels: [Int], load: @escaping @Sendable (Int) async throws -> [Int: Counts]
    ) async throws -> [Int: [Int: Counts]] {
        try await withThrowingTaskGroup(of: (Int, [Int: Counts]).self) { group in
            for level in levels {
                group.addTask { (level, try await load(level)) }
            }
            var out: [Int: [Int: Counts]] = [:]
            for try await (level, table) in group { out[level] = table }
            return out
        }
    }

    // MARK: - Per-player evaluation

    nonisolated static func evaluatePlayer(
        _ player: RosterPlayer,
        tables: StatTables,
        level: Int?,          // selected level; nil = combined
        filters: FilterSet,
        pitcherRole: PitcherRole,
        age: Int?,
        showsStatus: Bool
    ) -> MatchResult? {
        switch tables {
        case .batters(let byLevel):
            return evaluate(
                player: player, level: level, age: age, showsStatus: showsStatus, tables: byLevel,
                zero: BatterCounts(),
                add: { $0 + $1 },
                hasActivity: { $0.pa > 0 },
                qualifies: { $0.pa >= filters.minPA },
                filters: filters.batterFilters,
                passes: { f, c in Metrics.passes(f, counts: c) },
                filterValue: { f, c in
                    let v = Metrics.compute(f.metric, from: c) ?? 0
                    return FilterValue(label: f.metric.rawValue, formatted: Metrics.format(f.metric, v), sortValue: v)
                })
        case .pitchers(let byLevel):
            return evaluate(
                player: player, level: level, age: age, showsStatus: showsStatus, tables: byLevel,
                zero: PitcherCounts(),
                add: { $0 + $1 },
                hasActivity: { $0.bf > 0 },
                qualifies: { c in
                    guard Metrics.outsToIP(c.outs) >= filters.minIP else { return false }
                    switch pitcherRole {
                    case .sp: return c.isStarter
                    case .rp: return !c.isStarter
                    case .all: return true
                    }
                },
                filters: filters.pitcherFilters,
                passes: { f, c in Metrics.passes(f, counts: c) },
                filterValue: { f, c in
                    let v = Metrics.compute(f.metric, from: c) ?? 0
                    return FilterValue(label: f.metric.rawValue, formatted: Metrics.format(f.metric, v), sortValue: v)
                })
        }
    }

    /// Shared look-up → qualify → filter → build-result shape for both modes.
    /// BatterCounts/PitcherCounts and BatterFilter/PitcherFilter don't share
    /// a protocol, so each mode supplies its own behavior via closures rather
    /// than this needing new conformances bolted onto those types.
    private nonisolated static func evaluate<Counts, Filter>(
        player: RosterPlayer,
        level: Int?,
        age: Int?,
        showsStatus: Bool,
        tables: [Int: [Int: Counts]],
        zero: Counts,
        add: (Counts, Counts) -> Counts,
        hasActivity: (Counts) -> Bool,
        qualifies: (Counts) -> Bool,
        filters: [Filter],
        passes: (Filter, Counts) -> Bool,
        filterValue: (Filter, Counts) -> FilterValue
    ) -> MatchResult? {
        let counts: Counts
        let matchedLevel: String
        let referenceLevel: Int

        if let level {
            guard let line = tables[level]?[player.personId] else { return nil }
            counts = line
            matchedLevel = Level.abbrev(level)
            referenceLevel = level
        } else {
            // Level.searchable runs highest first, so the first level with a
            // line is the highest one he played at: the reference level.
            let lines = Level.searchable.compactMap { lvl in
                tables[lvl]?[player.personId].map { (level: lvl, counts: $0) }
            }
            guard let highest = lines.first else { return nil }
            let total = lines.reduce(zero) { add($0, $1.counts) }
            guard hasActivity(total) else { return nil }
            counts = total
            matchedLevel = "Combined"
            referenceLevel = highest.level
        }

        guard qualifies(counts), filters.allSatisfy({ passes($0, counts) }) else { return nil }

        return MatchResult(
            personId: player.personId, fullName: player.fullName,
            position: player.position, teamName: player.teamName,
            matchedLevel: matchedLevel, referenceLevel: referenceLevel,
            age: age,
            onIL: showsStatus && player.onIL,
            departure: showsStatus ? player.departure : nil,
            levelChangeNote: nil,
            filterValues: filters.map { filterValue($0, counts) })
    }

    // MARK: - Where the matches are today

    /// Checks each match against the club he is with now: drops anyone who has
    /// left the searched organization, marks the released and the injured, and
    /// notes a change of level. Only called for the current season.
    private func resolveStatus(matched: [MatchResult], season: Int, orgId: Int?,
                               known: [Int: [Int: RosterStatus]]) async throws -> [MatchResult] {
        guard !matched.isEmpty else { return [] }

        // Current team for every match, and today's team list to place those
        // teams (a failure there only loses the level notes and the
        // organization check).
        async let teamsLoad = try? MLBClient.teams(season: nil)
        let currentTeams = try await MLBClient.currentTeamIds(personIds: matched.map(\.personId))
        var teamsNow: [Int: Team] = [:]
        for team in await teamsLoad ?? [] { teamsNow[team.id] = team }

        // A player's standing comes from his current team's roster. Rosters
        // this search already read are reused; the rest (MLB clubs, levels
        // outside the cohort) are fetched once and remembered.
        let teamIds = Set(currentTeams.values)
        var status = known.filter { teamIds.contains($0.key) }
        let missing = teamIds.filter { status[$0] == nil }
        let fetched: [(Int, [Int: RosterStatus]?)] = await mapConcurrently(Array(missing), limit: Self.maxConcurrentRequests) { teamId in
            (teamId, try? await MLBClient.rosterStatus(teamId: teamId, season: season))
        }
        for (teamId, map) in fetched {
            if let map { status[teamId] = map }
        }

        return matched.compactMap { r in
            let teamId = currentTeams[r.personId]
            // nil when his team is outside the majors and affiliated minors (winter ball, abroad)
            let team = teamId.flatMap { teamsNow[$0] }
            let roster = teamId.flatMap { status[$0] }

            // With another organization now, so no longer one of this club's players.
            if let orgId, let team, team.orgId != orgId { return nil }

            // Released, retired, traded away? A released player keeps the team
            // that released him as his current team, and its roster says so.
            // With no affiliated club (or no roster) to check, go by the
            // rosters this search read.
            let departure: String?
            if team != nil, let roster {
                departure = roster[r.personId]?.departure
            } else {
                departure = r.departure
            }
            // Gone from the organization being searched; in an all-organizations
            // search he stays, marked.
            if orgId != nil, departure != nil { return nil }

            let onIL = departure == nil && (roster?[r.personId]?.onIL ?? r.onIL)

            var levelNote: String? = nil
            if departure == nil, let current = team?.level, current != r.referenceLevel,
               current != Level.mlb || isDuringSeason() {
                let label = Level.abbrev(current)
                levelNote = Level.order(current) < Level.order(r.referenceLevel)
                    ? "now promoted to \(label)"
                    : "now demoted to \(label)"
            }

            return MatchResult(
                personId: r.personId, fullName: r.fullName,
                position: r.position, teamName: r.teamName,
                matchedLevel: r.matchedLevel, referenceLevel: r.referenceLevel,
                age: r.age, onIL: onIL, departure: departure,
                levelChangeNote: levelNote, filterValues: r.filterValues)
        }
    }
}

// MARK: - View

struct MainView: View {
    @ObservedObject var vm: MainViewModel
    /// The person ID of the result whose page is showing.
    @Binding var selection: Int?
    /// False on a phone, where a row leads to its page and has the arrow to say so.
    let isBesidePage: Bool
    @EnvironmentObject private var filterStore: FilterStore
    @AppStorage("playerMode") private var modeRaw: String = PlayerMode.batters.rawValue

    private var mode: PlayerMode { PlayerMode(rawValue: modeRaw) ?? .batters }

    private let levels: [(String, Int)] = Level.searchable.map { (Level.abbrev($0), $0) }

    var body: some View {
        List(selection: $selection) {
                // Find Players at top so it's always visible
                Section {
                    Button {
                        vm.startSearch(filters: filterStore.filters, mode: mode)
                    } label: {
                        HStack {
                            if vm.searching { ProgressView().padding(.trailing, 4) }
                            Text(vm.searching ? "Searching…" : "Find Players")
                                .frame(maxWidth: .infinity)
                        }
                    }
                    .disabled(vm.searching)
                } header: {
                    AppTitle()
                } footer: {
                    filterSummary
                }

                Section {
                    Picker("Mode", selection: $modeRaw) {
                        ForEach(PlayerMode.allCases) { Text($0.rawValue).tag($0.rawValue) }
                    }
                    .pickerStyle(.segmented)
                }

                Section {
                    Picker("Season", selection: $vm.seasonChoice) {
                        Text(String(currentSeasonYear())).tag(Int?.none)
                        ForEach(vm.pastSeasons, id: \.self) { Text(String($0)).tag(Int?.some($0)) }
                    }

                    Picker("Organization", selection: $vm.orgId) {
                        Text("All organizations").tag(Int?.none)
                        ForEach(vm.orgs) { Text($0.name).tag(Int?.some($0.id)) }
                    }
                    if vm.orgsLoadFailed && vm.orgs.isEmpty {
                        HStack {
                            Text("Couldn't load organizations.")
                                .font(.footnote)
                                .foregroundStyle(.red)
                            Spacer()
                            Button("Retry") { Task { await vm.loadOrgs() } }
                                .font(.footnote)
                        }
                    }

                    Picker("Level", selection: $vm.level) {
                        Text("All MiLB").tag(Int?.none)
                        ForEach(levels, id: \.1) { Text($0.0).tag(Int?.some($0.1)) }
                    }

                    Picker("Max age", selection: $vm.maxAge) {
                        Text("Any").tag(Int?.none)
                        ForEach(Array(16...40), id: \.self) { Text("\($0)").tag(Int?.some($0)) }
                    }

                    if mode == .batters {
                        Picker("Position", selection: $vm.batterPos) {
                            ForEach(BatterPosition.allCases) { Text($0.rawValue).tag($0) }
                        }
                    } else {
                        Picker("Role", selection: $vm.pitcherRole) {
                            ForEach(PitcherRole.allCases) { Text($0.rawValue).tag($0) }
                        }
                    }
                } header: {
                    TabSectionHeader(title: "Cohort", color: .green)
                }

                if let error = vm.errorMessage {
                    Section { Text(error).foregroundStyle(.red) }
                }

                if let results = vm.results {
                    Section {
                        ForEach(results) { r in
                            // Tagged, not a NavigationLink: a tap can then only set
                            // `selection`, where a link might instead be answered by
                            // the stack Help slides over, which has no page for it.
                            HStack {
                                resultRow(r)
                                if !isBesidePage {
                                    Spacer()
                                    Image(systemName: "chevron.forward")
                                        .font(.footnote.weight(.semibold))
                                        .foregroundStyle(Color(.tertiaryLabel))
                                        .accessibilityHidden(true)
                                }
                            }
                            .accessibilityElement(children: .combine)
                            .accessibilityAddTraits(.isButton)
                            .tag(r.personId)
                        }
                    } header: {
                        TabSectionHeader(
                            title: results.isEmpty
                                ? "No players match"
                                : "\(results.count) player\(results.count == 1 ? "" : "s")",
                            color: .green
                        )
                    } footer: {
                        if vm.resultsIncomplete {
                            Text("Some teams or players couldn't be checked due to a network issue — this list may be incomplete. Try searching again.")
                                .foregroundStyle(.orange)
                        }
                    }
                }
            }
        // What Form gives; a List here because only a List has a selection
        .listStyle(.insetGrouped)
        .tint(.green)
        .task { await vm.loadOrgs() }
        .onReceive(filterStore.$filters) { newFilters in
            vm.scheduleAutoSearch(filters: newFilters, mode: mode)
        }
        .onChange(of: vm.seasonChoice) { _, _ in vm.scheduleAutoSearch(filters: filterStore.filters, mode: mode) }
        .onChange(of: vm.maxAge)      { _, _ in vm.scheduleAutoSearch(filters: filterStore.filters, mode: mode) }
        .onChange(of: vm.level)       { _, _ in vm.scheduleAutoSearch(filters: filterStore.filters, mode: mode) }
        .onChange(of: vm.orgId)       { _, _ in vm.scheduleAutoSearch(filters: filterStore.filters, mode: mode) }
        .onChange(of: vm.batterPos)   { _, _ in vm.scheduleAutoSearch(filters: filterStore.filters, mode: mode) }
        .onChange(of: vm.pitcherRole) { _, _ in vm.scheduleAutoSearch(filters: filterStore.filters, mode: mode) }
        .onChange(of: modeRaw)        { _, _ in vm.scheduleAutoSearch(filters: filterStore.filters, mode: mode) }
    }

    @ViewBuilder
    private var filterSummary: some View {
        let fs = filterStore.filters
        let filters = mode == .batters ? fs.batterFilters.map(filterDesc) : fs.pitcherFilters.map(filterDesc)
        let qual = mode == .batters ? "≥\(Int(fs.minPA)) PA" : "≥\(Int(fs.minIP)) IP"
        let parts = [qual] + filters
        Text(parts.joined(separator: " · "))
            .font(.caption)
    }

    private func filterDesc(_ f: BatterFilter) -> String {
        "\(f.metric.rawValue) \(f.comparator.rawValue) \(Metrics.format(f.metric, f.value))"
    }

    private func filterDesc(_ f: PitcherFilter) -> String {
        "\(f.metric.rawValue) \(f.comparator.rawValue) \(Metrics.format(f.metric, f.value))"
    }

    @ViewBuilder
    private func resultRow(_ r: MatchResult) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Text(r.fullName).font(.headline)
                if let departure = r.departure {
                    badge(departure, color: .gray)
                } else if r.onIL {
                    badge("IL", color: .orange)
                }
                if let note = r.levelChangeNote {
                    Text(note).font(.caption.weight(.semibold)).foregroundStyle(.blue)
                }
            }
            HStack(spacing: 4) {
                Text(r.position.isEmpty ? "—" : r.position)
                if let age = r.age { Text("· age \(age)") }
                Text("· \(r.matchedLevel)")
            }
            .font(.caption)
            .foregroundStyle(.secondary)
            if !r.filterValues.isEmpty {
                // Wraps whole values onto further lines; a plain row squeezed
                // some of them into two-line fragments once there were four.
                WrappingRow(spacing: 12, lineSpacing: 2) {
                    ForEach(Array(r.filterValues.enumerated()), id: \.offset) { _, fv in
                        Text("\(fv.label): \(fv.formatted)")
                            .monospacedDigit()
                            .lineLimit(1)
                    }
                }
                .font(.subheadline.weight(.semibold))
            }
        }
        .padding(.vertical, 2)
    }

    private func badge(_ text: String, color: Color) -> some View {
        Text(text).font(.caption.weight(.bold))
            .padding(.horizontal, 5).padding(.vertical, 2)
            .background(color.opacity(0.2), in: RoundedRectangle(cornerRadius: 4))
            .foregroundStyle(color)
    }
}

/// Lays its children out left to right and starts a new line when the next one
/// doesn't fit, so each child stays in one piece.
private struct WrappingRow: Layout {
    var spacing: CGFloat
    var lineSpacing: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = proposal.width ?? .infinity
        let frames = arrange(subviews, in: width)
        let usedWidth = frames.map(\.maxX).max() ?? 0
        return CGSize(width: width.isFinite ? width : usedWidth, height: frames.map(\.maxY).max() ?? 0)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let frames = arrange(subviews, in: bounds.width)
        for (subview, frame) in zip(subviews, frames) {
            subview.place(at: CGPoint(x: bounds.minX + frame.minX, y: bounds.minY + frame.minY),
                          proposal: ProposedViewSize(frame.size))
        }
    }

    private func arrange(_ subviews: Subviews, in width: CGFloat) -> [CGRect] {
        var frames: [CGRect] = []
        var x: CGFloat = 0, y: CGFloat = 0, lineHeight: CGFloat = 0
        for subview in subviews {
            var size = subview.sizeThatFits(.unspecified)
            // Wider than the row on its own (very large text): give it the row and let it truncate.
            if size.width > width { size = subview.sizeThatFits(ProposedViewSize(width: width, height: nil)) }
            if x > 0, x + size.width > width {
                x = 0
                y += lineHeight + lineSpacing
                lineHeight = 0
            }
            frames.append(CGRect(origin: CGPoint(x: x, y: y), size: size))
            x += size.width + spacing
            lineHeight = max(lineHeight, size.height)
        }
        return frames
    }
}
