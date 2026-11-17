import Foundation

/// Talks to the free MLB Stats API (statsapi.mlb.com).
enum MLBClient {

    static let base = "https://statsapi.mlb.com/api/v1"

    enum ClientError: LocalizedError {
        case badResponse
        var errorDescription: String? { "The MLB data service returned an unexpected response." }
    }

    /// A message safe to show a user — raw `DecodingError`/`URLError` text
    /// (e.g. "The data couldn't be read because it is missing.") stays out
    /// of the UI; only our own already-friendly `ClientError` passes through.
    static func friendlyMessage(for error: Error) -> String {
        if let clientError = error as? ClientError {
            return clientError.errorDescription ?? "Something went wrong."
        }
        if error is URLError {
            return "Couldn't reach the MLB data service. Check your connection and try again."
        }
        return "Couldn't load data right now. Please try again."
    }

    // MARK: - Networking core

    /// Caps how many requests are in flight to the MLB Stats API at once,
    /// no matter how many call sites — nested or sibling — try to fire
    /// concurrently. This is the actual concurrency backstop for the whole
    /// app: every request funnels through `get`, so gating it here bounds
    /// real network concurrency regardless of how deeply a caller's own
    /// fan-out is nested (e.g. a per-player loop that itself triggers a
    /// per-level fan-out).
    private actor RequestGate {
        private let limit: Int
        private var active = 0
        private var waiters: [CheckedContinuation<Void, Never>] = []
        init(limit: Int) { self.limit = limit }

        func acquire() async {
            if active < limit {
                active += 1
                return
            }
            await withCheckedContinuation { waiters.append($0) }
        }

        func release() {
            if waiters.isEmpty {
                active -= 1
            } else {
                waiters.removeFirst().resume()
                // A waiter takes the freed slot directly, so `active` is unchanged.
            }
        }
    }

    private static let gate = RequestGate(limit: 8)

    private static func get<T: Decodable>(_ path: String, _ query: [String: String]) async throws -> T {
        await gate.acquire()
        defer { Task { await gate.release() } }
        var comps = URLComponents(string: "\(base)/\(path)")!
        comps.queryItems = query.map { URLQueryItem(name: $0.key, value: $0.value) }
        var req = URLRequest(url: comps.url!)
        req.setValue("ProspectFilter/1.0", forHTTPHeaderField: "User-Agent")
        req.timeoutInterval = 30
        let (data, resp) = try await URLSession.shared.data(for: req)
        guard let http = resp as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            throw ClientError.badResponse
        }
        return try JSONDecoder().decode(T.self, from: data)
    }

    // MARK: - Short-term memory

    /// MLB marks its stats as fresh for five minutes. They are kept here that
    /// long, so a changed filter or cohort setting re-uses what the last search
    /// fetched instead of downloading it all again.
    static let dataLifetime: TimeInterval = 300

    private actor Shelf<Key: Hashable & Sendable, Value: Sendable> {
        private var items: [Key: (value: Value, stored: Date)] = [:]
        private let lifetime: TimeInterval
        init(lifetime: TimeInterval) { self.lifetime = lifetime }

        func value(for key: Key) -> Value? {
            guard let item = items[key], Date().timeIntervalSince(item.stored) < lifetime else { return nil }
            return item.value
        }

        func values(for keys: [Key]) -> [Key: Value] {
            var out: [Key: Value] = [:]
            for key in keys { out[key] = value(for: key) }
            return out
        }

        func store(_ value: Value, for key: Key) { items[key] = (value, Date()) }

        func store(_ values: [Key: Value]) {
            let now = Date()
            for (key, value) in values { items[key] = (value, now) }
        }
    }

    /// Splits ids into the 100-at-a-time groups the people endpoint takes.
    private static func chunks(_ ids: [Int]) -> [[Int]] {
        stride(from: 0, to: ids.count, by: 100).map { Array(ids[$0..<min($0 + 100, ids.count)]) }
    }

    // MARK: - Teams

    private static let teamShelf = Shelf<Int, [Team]>(lifetime: .infinity)

    /// Every MLB club and affiliate for a season. `nil` means right now, which
    /// is what a player's current team is matched against. Kept for the
    /// session: a team's level and parent club don't change while the app is open.
    static func teams(season: Int?) async throws -> [Team] {
        if let held = await teamShelf.value(for: season ?? 0) { return held }
        var query = ["sportIds": Level.sportIds.map(String.init).joined(separator: ","),
                     "fields": "teams,id,name,parentOrgId,active,sport,id,league,id"]
        if let season { query["season"] = "\(season)" }
        let resp: TeamsResponse = try await get("teams", query)
        let teams = resp.teams.compactMap { t -> Team? in
            guard let sportId = t.sport?.id else { return nil }
            return Team(id: t.id, name: t.name, orgId: t.parentOrgId ?? t.id,
                        sportId: sportId, leagueId: t.league?.id, isActive: t.active ?? true)
        }
        if !teams.isEmpty { await teamShelf.store(teams, for: season ?? 0) }
        return teams
    }

    static func orgs(season: Int) async throws -> [Org] {
        try await teams(season: season)
            .filter { $0.sportId == Level.mlb && $0.isActive }
            .map { Org(id: $0.id, name: $0.name) }
            .sorted { $0.name < $1.name }
    }

    // MARK: - Rosters

    private struct RosterKey: Hashable, Sendable { let teamId: Int; let season: Int }
    private struct RosterEntry: Sendable {
        let personId: Int
        let fullName: String
        let position: String
        let isPitcher: Bool
        let isBatter: Bool
        let status: RosterStatus
    }
    private static let rosterShelf = Shelf<RosterKey, [RosterEntry]>(lifetime: dataLifetime)

    /// A team's full-season roster: everyone who was on it at some point in
    /// the season, each with the status he last had there. That includes
    /// players the club has since released or traded — see `RosterStatus`.
    private static func roster(teamId: Int, season: Int) async throws -> [RosterEntry] {
        let key = RosterKey(teamId: teamId, season: season)
        if let held = await rosterShelf.value(for: key) { return held }
        let resp: RosterResponse = try await get(
            "teams/\(teamId)/roster",
            ["rosterType": "fullSeason", "season": "\(season)",
             "fields": "roster,person,id,fullName,position,abbreviation,type,status,description"])
        let entries = (resp.roster ?? []).compactMap { e -> RosterEntry? in
            // A roster slot with no usable person record (missing id/name)
            // is skipped rather than failing the whole team's decode.
            guard let personId = e.person.id, let fullName = e.person.fullName else { return nil }
            // A two-way player (position abbreviation "TWP") pitches and
            // bats — searchable from either mode, not just one.
            let posType = e.position?.type
            let posAbbrev = e.position?.abbreviation
            let isTwoWay = posAbbrev == "TWP"
            let isPurePitcher = posType == "Pitcher" || posAbbrev == "P"
            return RosterEntry(
                personId: personId, fullName: fullName, position: posAbbrev ?? "",
                isPitcher: isTwoWay || isPurePitcher, isBatter: isTwoWay || !isPurePitcher,
                status: RosterStatus(description: e.status?.description))
        }
        await rosterShelf.store(entries, for: key)
        return entries
    }

    /// The search candidates on one team's roster.
    static func rosterPlayers(team: Team, season: Int) async throws -> [RosterPlayer] {
        try await roster(teamId: team.id, season: season).map { e in
            RosterPlayer(personId: e.personId, fullName: e.fullName, position: e.position,
                         isPitcher: e.isPitcher, isBatter: e.isBatter,
                         teamName: team.name, teamId: team.id, level: team.level, status: e.status)
        }
    }

    /// personId → standing with one team, for any team id (a player's current
    /// team may be an MLB club or one a search didn't read).
    static func rosterStatus(teamId: Int, season: Int) async throws -> [Int: RosterStatus] {
        var out: [Int: RosterStatus] = [:]
        for e in try await roster(teamId: teamId, season: season) where out[e.personId] == nil {
            out[e.personId] = e.status
        }
        return out
    }

    // MARK: - Ages (season age as of July 1 of the season year)

    /// Birth dates don't change, so they are kept for the session.
    private static let birthDateShelf = Shelf<Int, String>(lifetime: .infinity)

    /// Returns the known ages plus whether any chunk failed to load — a
    /// failure must not be indistinguishable from "this player has no
    /// birth date," since the caller uses a missing age to exclude a
    /// candidate from a Max Age search.
    static func seasonAges(personIds: [Int], season: Int) async -> (ages: [Int: Int], incomplete: Bool) {
        var birthDates = await birthDateShelf.values(for: personIds)
        let missing = personIds.filter { birthDates[$0] == nil }
        var incomplete = false
        if !missing.isEmpty {
            let loads: [[Int: String]?] = await withTaskGroup(of: [Int: String]?.self) { group in
                for chunk in chunks(missing) {
                    group.addTask {
                        // Only the birth date is asked for: the full record is 25 times the size.
                        guard let resp: PeopleBirthResponse = try? await get(
                            "people",
                            ["personIds": chunk.map(String.init).joined(separator: ","),
                             "fields": "people,id,birthDate"]) else { return nil }
                        var out: [Int: String] = [:]
                        for p in resp.people { out[p.id] = p.birthDate }
                        return out
                    }
                }
                var all: [[Int: String]?] = []
                for await load in group { all.append(load) }
                return all
            }
            var fresh: [Int: String] = [:]
            for load in loads {
                guard let load else { incomplete = true; continue }
                fresh.merge(load) { first, _ in first }
            }
            await birthDateShelf.store(fresh)
            birthDates.merge(fresh) { first, _ in first }
        }
        var ages: [Int: Int] = [:]
        for (id, birthDate) in birthDates {
            if let age = seasonAge(birthDate: birthDate, season: season) { ages[id] = age }
        }
        return (ages, incomplete)
    }

    /// MLB seasons and birth dates are always Gregorian, regardless of the
    /// device's Region/Calendar setting — an explicit calendar here matches
    /// the en_US_POSIX locale already used for the birth-date parse below,
    /// rather than letting a non-Gregorian system calendar (Buddhist,
    /// Japanese, Hebrew, ...) skew the cutoff date and every computed age.
    private static var gregorianUTC: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC") ?? .current
        return calendar
    }

    private static func seasonAge(birthDate: String, season: Int) -> Int? {
        let df = DateFormatter()
        df.dateFormat = "yyyy-MM-dd"
        df.locale = Locale(identifier: "en_US_POSIX")
        df.calendar = gregorianUTC
        df.timeZone = gregorianUTC.timeZone
        guard let dob = df.date(from: birthDate) else { return nil }
        var comps = DateComponents()
        comps.year = season; comps.month = 7; comps.day = 1
        guard let july1 = gregorianUTC.date(from: comps) else { return nil }
        return gregorianUTC.dateComponents([.year], from: dob, to: july1).year
    }

    // MARK: - Current team (for status flags)

    private struct CurrentTeam: Sendable { let id: Int? }
    private static let currentTeamShelf = Shelf<Int, CurrentTeam>(lifetime: dataLifetime)

    /// personId → the team he is with right now. A released player keeps the
    /// team that released him here; the hydrate carries no level, so the
    /// team's level and organization come from `teams(season: nil)`.
    static func currentTeamIds(personIds: [Int]) async throws -> [Int: Int] {
        let held = await currentTeamShelf.values(for: personIds)
        let missing = personIds.filter { held[$0] == nil }
        var fresh: [Int: CurrentTeam] = [:]
        if !missing.isEmpty {
            fresh = try await withThrowingTaskGroup(of: [Int: CurrentTeam].self) { group in
                for chunk in chunks(missing) {
                    group.addTask {
                        let resp: PersonCurrentTeamResponse = try await get(
                            "people",
                            ["personIds": chunk.map(String.init).joined(separator: ","),
                             "hydrate": "currentTeam",
                             "fields": "people,id,currentTeam,id"])
                        // Everyone asked about gets an entry, so a player with
                        // no current team isn't asked about again next search.
                        var out: [Int: CurrentTeam] = [:]
                        for id in chunk { out[id] = CurrentTeam(id: nil) }
                        for p in resp.people { out[p.id] = CurrentTeam(id: p.currentTeam?.id) }
                        return out
                    }
                }
                var all: [Int: CurrentTeam] = [:]
                for try await part in group { all.merge(part) { _, latest in latest } }
                return all
            }
            await currentTeamShelf.store(fresh)
        }
        var out: [Int: Int] = [:]
        for (id, team) in held { out[id] = team.id }
        for (id, team) in fresh { out[id] = team.id }
        return out
    }

    // MARK: - Season stats, a whole level at a time

    private struct TableKey: Hashable, Sendable { let level: Int; let season: Int }
    private static let batterShelf = Shelf<TableKey, [Int: BatterCounts]>(lifetime: dataLifetime)
    private static let pitcherShelf = Shelf<TableKey, [Int: PitcherCounts]>(lifetime: dataLifetime)

    private static let hitStatFields =
        "plateAppearances,atBats,hits,baseOnBalls,hitByPitch,sacFlies,strikeOuts,stolenBases,caughtStealing,totalBases,gamesPlayed"
    private static let pitchStatFields =
        "strikeOuts,baseOnBalls,hits,homeRuns,battersFaced,atBats,holds,saves,gamesPitched,gamesStarted,earnedRuns,inningsPitched"
    private static let leagueWidePageSize = 2000

    /// Every hitter's line at one level, keyed by player: one request for the
    /// level (two for the complex leagues) rather than one per player.
    static func batterTable(level: Int, season: Int) async throws -> [Int: BatterCounts] {
        let key = TableKey(level: level, season: season)
        if let held = await batterShelf.value(for: key) { return held }
        let pools: [[Int: HitStat]] = try await leagueWideLines(statGroup: "hitting", level: level, season: season, statFields: hitStatFields)
        var table: [Int: BatterCounts] = [:]
        for pool in pools {
            for (personId, stat) in pool { table[personId] = (table[personId] ?? BatterCounts()) + stat.counts }
        }
        await batterShelf.store(table, for: key)
        return table
    }

    /// Every pitcher's line at one level, keyed by player.
    static func pitcherTable(level: Int, season: Int) async throws -> [Int: PitcherCounts] {
        let key = TableKey(level: level, season: season)
        if let held = await pitcherShelf.value(for: key) { return held }
        let pools: [[Int: PitchStat]] = try await leagueWideLines(statGroup: "pitching", level: level, season: season, statFields: pitchStatFields)
        var table: [Int: PitcherCounts] = [:]
        for pool in pools {
            for (personId, stat) in pool { table[personId] = (table[personId] ?? PitcherCounts()) + stat.counts }
        }
        await pitcherShelf.store(table, for: key)
        return table
    }

    /// The API's line per player for a level, one dictionary per pool asked.
    /// Within a pool a player has a single row, already totalled across any
    /// teams he played for there, so the caller only adds across pools.
    private static func leagueWideLines<Stat: Decodable & Sendable>(
        statGroup: String, level: Int, season: Int, statFields: String
    ) async throws -> [[Int: Stat]] {
        // The complex leagues and the DSL share sportId 16, so each is asked for by league.
        let pools: [[String: String]]
        switch level {
        case Level.dsl:
            pools = [["sportId": "16", "leagueId": "\(Level.dslLeagueId)"]]
        case Level.complex:
            pools = Level.complexLeagueIds.map { ["sportId": "16", "leagueId": "\($0)"] }
        default:
            pools = [["sportId": "\(level)"]]
        }
        return try await withThrowingTaskGroup(of: [Int: Stat].self) { group in
            for pool in pools {
                group.addTask {
                    var lines: [Int: Stat] = [:]
                    var received = 0
                    // A level is one or two pages; the cap only guards against
                    // an answer that never reports its end.
                    for _ in 0..<25 {
                        var query = pool
                        query["stats"] = "season"
                        query["group"] = statGroup
                        query["season"] = "\(season)"
                        query["playerPool"] = "ALL"
                        query["limit"] = "\(leagueWidePageSize)"
                        query["offset"] = "\(received)"
                        query["fields"] = "stats,totalSplits,splits,player,id,stat," + statFields
                        let resp: LeagueStatsResponse<Stat> = try await get("stats", query)
                        guard let page = resp.stats.first, !page.splits.isEmpty else { break }
                        for split in page.splits {
                            if let personId = split.player?.id { lines[personId] = split.stat }
                        }
                        received += page.splits.count
                        // Without a total, a short page is the last one.
                        let total = page.totalSplits ?? (page.splits.count < leagueWidePageSize ? received : Int.max)
                        if received >= total { break }
                    }
                    return lines
                }
            }
            var all: [[Int: Stat]] = []
            for try await lines in group { all.append(lines) }
            return all
        }
    }

    // MARK: - One player's season, every level

    /// The sportIds a player's own lines are kept for: the majors, the present
    /// minor league levels, and the two that ended after 2020.
    private static let playerSportIds: Set<Int> =
        [Level.mlb, Level.aaa, Level.aa, Level.highA, Level.lowA, Level.shortSeasonA, Level.rookieAdvanced, Level.complex]

    private static func playerQuery(statGroup: String, season: Int, statFields: String) -> [String: String] {
        // "mlb_milb" returns the majors and every minor league level in one
        // answer; asking level by level took six requests and never asked for
        // the short-season levels at all.
        ["stats": "season", "group": statGroup, "season": "\(season)", "leagueListId": "mlb_milb",
         "fields": "stats,splits,sport,id,league,id,team,id,name,stat," + statFields]
    }

    /// The level of one team's row, or nil for a row to leave out: a subtotal
    /// across teams (no team; the team rows already add up to it) or a league
    /// the app doesn't show.
    private static func shownLevel<Stat>(of split: PlayerSplit<Stat>) -> Int? {
        guard split.team != nil, let sportId = split.sport?.id, playerSportIds.contains(sportId) else { return nil }
        return Level.code(sportId: sportId, leagueId: split.league?.id)
    }

    static func batterLines(personId: Int, season: Int) async throws -> [Stint] {
        let resp: PlayerStatsResponse<HitStat> = try await get(
            "people/\(personId)/stats", playerQuery(statGroup: "hitting", season: season, statFields: hitStatFields))
        return resp.stats.flatMap { $0.splits }.compactMap { split in
            guard let level = shownLevel(of: split) else { return nil }
            return Stint(teamName: split.team?.name ?? "—", level: level, batter: split.stat.counts, pitcher: nil)
        }
    }

    static func pitcherLines(personId: Int, season: Int) async throws -> [Stint] {
        let resp: PlayerStatsResponse<PitchStat> = try await get(
            "people/\(personId)/stats", playerQuery(statGroup: "pitching", season: season, statFields: pitchStatFields))
        return resp.stats.flatMap { $0.splits }.compactMap { split in
            guard let level = shownLevel(of: split) else { return nil }
            return Stint(teamName: split.team?.name ?? "—", level: level, batter: nil, pitcher: split.stat.counts)
        }
    }
}

// MARK: - Decodable DTOs

private struct TeamsResponse: Decodable { let teams: [TeamDTO] }
private struct TeamDTO: Decodable {
    let id: Int; let name: String; let parentOrgId: Int?; let sport: IdRef?; let league: IdRef?; let active: Bool?
}
private struct IdRef: Decodable { let id: Int? }
private struct NamedRef: Decodable { let id: Int?; let name: String? }

private struct RosterResponse: Decodable { let roster: [RosterEntryDTO]? }
private struct RosterEntryDTO: Decodable { let person: PersonRef; let position: Position?; let status: RosterStatusDTO? }
private struct RosterStatusDTO: Decodable { let description: String? }
// Optional, unlike most id/name fields, so one roster slot with a missing
// person record (a data gap, a placeholder entry) doesn't throw out the
// whole team's roster — `roster` skips just that entry.
private struct PersonRef: Decodable { let id: Int?; let fullName: String? }
private struct Position: Decodable { let abbreviation: String?; let type: String? }

private struct PeopleBirthResponse: Decodable { let people: [PersonBirth] }
private struct PersonBirth: Decodable { let id: Int; let birthDate: String? }

private struct PersonCurrentTeamResponse: Decodable { let people: [PersonCurrentTeam] }
private struct PersonCurrentTeam: Decodable {
    let id: Int
    let currentTeam: TeamRef?
}
private struct TeamRef: Decodable { let id: Int }

/// League-wide stats: one row per player.
private struct LeagueStatsResponse<Stat: Decodable & Sendable>: Decodable { let stats: [LeagueStatGroup<Stat>] }
private struct LeagueStatGroup<Stat: Decodable & Sendable>: Decodable {
    let totalSplits: Int?
    let splits: [LeagueSplit<Stat>]
}
private struct LeagueSplit<Stat: Decodable & Sendable>: Decodable { let player: PlayerRef?; let stat: Stat }
private struct PlayerRef: Decodable { let id: Int }

/// One player's stats: one row per team, plus teamless subtotal rows.
private struct PlayerStatsResponse<Stat: Decodable>: Decodable { let stats: [PlayerStatGroup<Stat>] }
private struct PlayerStatGroup<Stat: Decodable>: Decodable { let splits: [PlayerSplit<Stat>] }
private struct PlayerSplit<Stat: Decodable>: Decodable {
    let team: NamedRef?; let sport: IdRef?; let league: IdRef?; let stat: Stat
}

private struct HitStat: Decodable, Sendable {
    let plateAppearances: Int?
    let atBats: Int?
    let hits: Int?
    let baseOnBalls: Int?
    let hitByPitch: Int?
    let sacFlies: Int?
    let strikeOuts: Int?
    let stolenBases: Int?
    let caughtStealing: Int?
    let totalBases: Int?
    let gamesPlayed: Int?

    var counts: BatterCounts {
        BatterCounts(
            pa: Double(plateAppearances ?? 0), ab: Double(atBats ?? 0),
            h: Double(hits ?? 0), bb: Double(baseOnBalls ?? 0),
            hbp: Double(hitByPitch ?? 0), sf: Double(sacFlies ?? 0),
            so: Double(strikeOuts ?? 0), sb: Double(stolenBases ?? 0),
            tb: Double(totalBases ?? 0), cs: Double(caughtStealing ?? 0),
            gamesPlayed: Double(gamesPlayed ?? 0))
    }
}

private struct PitchStat: Decodable, Sendable {
    let strikeOuts: Int?
    let baseOnBalls: Int?
    let hits: Int?
    let homeRuns: Int?
    let battersFaced: Int?
    let atBats: Int?
    let holds: Int?
    let saves: Int?
    let gamesPitched: Int?
    let gamesStarted: Int?
    let earnedRuns: Int?
    let inningsPitched: String?

    var counts: PitcherCounts {
        let ip = Double(inningsPitched ?? "0") ?? 0
        return PitcherCounts(
            so: Double(strikeOuts ?? 0), bb: Double(baseOnBalls ?? 0),
            h: Double(hits ?? 0), hr: Double(homeRuns ?? 0),
            bf: Double(battersFaced ?? 0), ab: Double(atBats ?? 0), outs: Metrics.ipToOuts(ip),
            holds: Double(holds ?? 0), saves: Double(saves ?? 0),
            games: Double(gamesPitched ?? 0), gamesStarted: Double(gamesStarted ?? 0),
            earnedRuns: Double(earnedRuns ?? 0))
    }
}
