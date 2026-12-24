import Foundation

/// Discards stale async work without relying on `Task.isCancelled` (a
/// caller may not cancel the underlying Task at all, and a cancelled one can
/// still finish before the work that replaced it — see `PlayerDetailViewModel`).
/// Call `next()` synchronously when starting new work to get a token, do the
/// `await` work, then check `isCurrent(token)` before publishing any of its
/// results — a call whose token is no longer current was superseded by a
/// later one and must not act, even if it finished successfully.
///
/// Shared by MainViewModel and PlayerDetailViewModel rather than each
/// hand-rolling its own `generation`/`mine` counter.
struct TaskGeneration {
    private var value = 0
    mutating func next() -> Int {
        value += 1
        return value
    }
    func isCurrent(_ token: Int) -> Bool { token == value }
}

/// Gregorian, America/New_York: the MLB calendar, and immune to a device set to
/// a non-Gregorian Region/Calendar (Buddhist, Japanese, Hebrew, ...).
private func easternDateParts() -> (year: Int, month: Int, day: Int) {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = TimeZone(identifier: "America/New_York") ?? .current
    let parts = calendar.dateComponents([.year, .month, .day], from: Date())
    return (parts.year ?? 0, parts.month ?? 1, parts.day ?? 1)
}

/// Before March 20 the new year has no minor league games yet (AAA opens in
/// the last week of March), so searching it would find nobody.
private func isBeforeSeasonStart(_ p: (year: Int, month: Int, day: Int)) -> Bool {
    p.month < 3 || (p.month == 3 && p.day < 20)
}

/// The most recent minor league season: the year in New York, minus one
/// before March 20.
func currentSeasonYear() -> Int {
    let p = easternDateParts()
    return isBeforeSeasonStart(p) ? p.year - 1 : p.year
}

/// The calendar year in New York — the newest season that can have any stats.
func currentCalendarYear() -> Int {
    easternDateParts().year
}

/// March 20 through September in New York. Outside it, a 40-man player's
/// current team is usually the MLB parent club even though he was never called up.
func isDuringSeason() -> Bool {
    let p = easternDateParts()
    return !isBeforeSeasonStart(p) && p.month <= 9
}

enum PlayerMode: String, CaseIterable, Identifiable {
    case batters = "Batters"
    case pitchers = "Pitchers"
    var id: String { rawValue }
}

// MARK: - MLB org / team types

struct Org: Identifiable, Hashable {
    let id: Int
    let name: String
}

/// An MLB club or one of its affiliates.
struct Team: Identifiable, Hashable {
    let id: Int
    let name: String
    /// The MLB club at the top of the organization (its own id for an MLB club).
    let orgId: Int
    let sportId: Int
    let leagueId: Int?
    let isActive: Bool
    var level: Int { Level.code(sportId: sportId, leagueId: leagueId) }
}

/// Where a player stands with one club, read from that club's roster.
struct RosterStatus: Equatable {
    let onIL: Bool
    /// "Released", "Retired", "Free agent" or "Traded" once the club has let
    /// him go; nil while he is still theirs. Short-lived statuses (paternity,
    /// bereavement, restricted, development list) all count as still theirs.
    let departure: String?

    init(description: String?) {
        let text = description ?? "Active"
        onIL = text.contains("Injured")
        if text.contains("Released") {
            departure = "Released"
        } else if text.contains("Retired") {
            departure = "Retired"
        } else if text.contains("Free Agen") {    // "Free Agent" and "Declared Free Agency"
            departure = "Free agent"
        } else if text.contains("Traded") {
            departure = "Traded"
        } else {
            departure = nil
        }
    }
}

/// A player on a team's roster (pre-filter candidate).
struct RosterPlayer: Identifiable {
    let personId: Int
    let fullName: String
    let position: String       // abbreviation e.g. "SS", "P"
    let isPitcher: Bool
    /// True for anyone with a batting line worth searching — every non-pitcher
    /// position, plus two-way players (who are also `isPitcher`).
    let isBatter: Bool
    let teamName: String
    let teamId: Int
    let level: Int
    let status: RosterStatus
    var onIL: Bool { status.onIL }
    var departure: String? { status.departure }
    var id: Int { personId }
}

// MARK: - Raw summed counts

/// Batting counts summed across one or more stops.
struct BatterCounts {
    var pa = 0.0, ab = 0.0, h = 0.0, bb = 0.0, hbp = 0.0, sf = 0.0
    var so = 0.0, sb = 0.0, tb = 0.0, cs = 0.0, gamesPlayed = 0.0

    static func + (lhs: BatterCounts, rhs: BatterCounts) -> BatterCounts {
        BatterCounts(pa: lhs.pa + rhs.pa, ab: lhs.ab + rhs.ab, h: lhs.h + rhs.h,
                     bb: lhs.bb + rhs.bb, hbp: lhs.hbp + rhs.hbp, sf: lhs.sf + rhs.sf,
                     so: lhs.so + rhs.so, sb: lhs.sb + rhs.sb, tb: lhs.tb + rhs.tb,
                     cs: lhs.cs + rhs.cs, gamesPlayed: lhs.gamesPlayed + rhs.gamesPlayed)
    }
}

/// Pitching counts. Innings stored as outs so they sum correctly.
struct PitcherCounts {
    var so = 0.0, bb = 0.0, h = 0.0, hr = 0.0, bf = 0.0, ab = 0.0, outs = 0.0
    var holds = 0.0, saves = 0.0, games = 0.0, gamesStarted = 0.0, earnedRuns = 0.0

    static func + (lhs: PitcherCounts, rhs: PitcherCounts) -> PitcherCounts {
        PitcherCounts(so: lhs.so + rhs.so, bb: lhs.bb + rhs.bb, h: lhs.h + rhs.h,
                      hr: lhs.hr + rhs.hr, bf: lhs.bf + rhs.bf, ab: lhs.ab + rhs.ab, outs: lhs.outs + rhs.outs,
                      holds: lhs.holds + rhs.holds, saves: lhs.saves + rhs.saves,
                      games: lhs.games + rhs.games, gamesStarted: lhs.gamesStarted + rhs.gamesStarted,
                      earnedRuns: lhs.earnedRuns + rhs.earnedRuns)
    }

    /// Reliever when fewer than 10 batters faced per appearance.
    ///
    /// This deliberately matches PDBLScore's classifier (PitcherCounts.isReliever)
    /// so a pitcher who filters as SP here is also scored with the starter formula
    /// there. Start share (GS/G) was the old rule and disagreed with PDBLScore on
    /// swingmen and piggyback starters.
    static let relieverBFPerGame = 10.0
    var isReliever: Bool { games > 0 && bf / games < Self.relieverBFPerGame }
    var isStarter: Bool { games > 0 && !isReliever }
}

/// One stop in a season (single team at a single level).
struct Stint: Identifiable {
    let id = UUID()
    let teamName: String
    let level: Int
    let batter: BatterCounts?
    let pitcher: PitcherCounts?
}

// MARK: - Metrics

enum BatterMetric: String, CaseIterable, Identifiable, Codable {
    case avg = "AVG", obp = "OBP", slg = "SLG", ops = "OPS", iso = "ISO"
    case sb = "SB", sbPct = "SB%", bbPct = "BB%", kPct = "K%", bbk = "BB/K"
    case g = "G"
    var id: String { rawValue }

    var defaultComparator: Comparator { self == .kPct ? .atMost : .atLeast }

    // Values stored in these units for user clarity:
    //   Rate stats (avg/obp/slg/ops/iso/bbk): raw decimal  (.310 entered as 0.310)
    //   Percentage stats (sbPct/bbPct/kPct): percent        (25.0 entered as 25)
    //   Count stats (sb/g): raw integer                     (20 entered as 20)
    var isPercent: Bool { self == .sbPct || self == .bbPct || self == .kPct }

    /// Ordered picker values (integer arithmetic avoids float accumulation).
    var pickerValues: [Double] {
        switch self {
        case .avg:   return stride(from: 100, through: 400, by: 5).map { Double($0) / 1000 }
        case .obp:   return stride(from: 100, through: 500, by: 5).map { Double($0) / 1000 }
        case .slg:   return stride(from: 100, through: 750, by: 5).map { Double($0) / 1000 }
        case .ops:   return stride(from: 200, through: 1300, by: 10).map { Double($0) / 1000 }
        case .iso:   return stride(from: 0, through: 350, by: 5).map { Double($0) / 1000 }
        case .sb:    return stride(from: 0, through: 60, by: 1).map(Double.init)
        case .sbPct: return stride(from: 0, through: 100, by: 5).map(Double.init)
        case .bbPct: return stride(from: 0, through: 30, by: 1).map(Double.init)
        case .kPct:  return stride(from: 0, through: 45, by: 1).map(Double.init)
        case .bbk:   return stride(from: 0, through: 200, by: 5).map { Double($0) / 100 }
        case .g:     return stride(from: 0, through: 162, by: 5).map(Double.init)
        }
    }

    /// Sensible starting value when a new filter is added.
    var defaultValue: Double {
        switch self {
        case .avg:   return 0.250
        case .obp:   return 0.330
        case .slg:   return 0.400
        case .ops:   return 0.720
        case .iso:   return 0.150
        case .sb:    return 10
        case .sbPct: return 65
        case .bbPct: return 10
        case .kPct:  return 25
        case .bbk:   return 0.50
        case .g:     return 50
        }
    }
}

enum PitcherMetric: String, CaseIterable, Identifiable, Codable {
    case era = "ERA", whip = "WHIP", baa = "BAA"
    case kPct = "K%", bbPct = "BB%", kbbPct = "K-BB%"
    case g = "G", gs = "GS"
    var id: String { rawValue }

    var defaultComparator: Comparator {
        switch self {
        case .era, .whip, .baa, .bbPct: return .atMost
        default: return .atLeast
        }
    }

    var isPercent: Bool { self == .kPct || self == .bbPct || self == .kbbPct }

    var pickerValues: [Double] {
        switch self {
        case .era:    return stride(from: 0, through: 1000, by: 25).map { Double($0) / 100 }
        case .whip:   return stride(from: 50, through: 300, by: 5).map { Double($0) / 100 }
        case .baa:    return stride(from: 100, through: 400, by: 5).map { Double($0) / 1000 }
        case .kPct:   return stride(from: 0, through: 45, by: 1).map(Double.init)
        case .bbPct:  return stride(from: 0, through: 25, by: 1).map(Double.init)
        case .kbbPct: return stride(from: -10, through: 40, by: 1).map(Double.init)
        case .g:      return stride(from: 0, through: 80, by: 5).map(Double.init)
        case .gs:     return stride(from: 0, through: 35, by: 1).map(Double.init)
        }
    }

    var defaultValue: Double {
        switch self {
        case .era:    return 4.00
        case .whip:   return 1.30
        case .baa:    return 0.250
        case .kPct:   return 22
        case .bbPct:  return 10
        case .kbbPct: return 10
        case .g:      return 20
        case .gs:     return 10
        }
    }
}

enum Comparator: String, CaseIterable, Identifiable, Codable {
    case atLeast = "≥", atMost = "≤"
    var id: String { rawValue }
}

struct BatterFilter: Identifiable, Codable, Equatable {
    var id: UUID
    var metric: BatterMetric
    var comparator: Comparator
    var value: Double

    init(metric: BatterMetric) {
        id = UUID()
        self.metric = metric
        comparator = metric.defaultComparator
        value = metric.defaultValue
    }
}

struct PitcherFilter: Identifiable, Codable, Equatable {
    var id: UUID
    var metric: PitcherMetric
    var comparator: Comparator
    var value: Double

    init(metric: PitcherMetric) {
        id = UUID()
        self.metric = metric
        comparator = metric.defaultComparator
        value = metric.defaultValue
    }
}

// MARK: - Match results

struct FilterValue: Equatable {
    let label: String
    let formatted: String
    let sortValue: Double
}

enum PitcherRole: String, CaseIterable, Identifiable {
    case all = "All", sp = "SP", rp = "RP"
    var id: String { rawValue }
}

enum BatterPosition: String, CaseIterable, Identifiable {
    case any = "Any"
    case c = "C", first = "1B", second = "2B", third = "3B"
    case ss = "SS", infield = "IF", of = "OF", dh = "DH"
    var id: String { rawValue }

    /// The roster abbreviations each choice covers. IF and OF take in the
    /// specific spots and the generic listing, which is all many rookie-level
    /// rosters give ("IF", "OF").
    func matches(_ rosterPosition: String) -> Bool {
        switch self {
        case .any: return true
        case .infield: return ["1B", "2B", "3B", "SS", "IF"].contains(rosterPosition)
        case .of: return ["LF", "CF", "RF", "OF"].contains(rosterPosition)
        default: return rosterPosition == rawValue
        }
    }
}

struct MatchResult: Identifiable, Equatable {
    var id: Int { personId }
    let personId: Int
    let fullName: String
    let position: String
    let teamName: String
    let matchedLevel: String    // "AAA" or "Combined"
    let referenceLevel: Int     // the level a "now promoted / demoted" note is measured from
    let age: Int?
    let onIL: Bool
    /// "Released", "Retired"... when no club has him any more; nil otherwise.
    let departure: String?
    let levelChangeNote: String? // "now promoted to AAA" / "now demoted to A"
    let filterValues: [FilterValue]  // metric values for the active filters, in filter order
}

// MARK: - Levels

/// A level is MLB's sportId, with one exception: the Dominican Summer League
/// shares sportId 16 with the Arizona and Florida complex leagues and is told
/// apart by its league id, so it gets a code of its own.
enum Level {
    static let mlb = 1, aaa = 11, aa = 12, highA = 13, lowA = 14
    /// Class A Short Season and Rookie Advanced ended after 2020. Nothing is
    /// searched there; the player screen shows them for older seasons.
    static let shortSeasonA = 15, rookieAdvanced = 5442
    /// The Arizona and Florida complex leagues.
    static let complex = 16
    static let dsl = 16_130

    static let dslLeagueId = 130
    static let complexLeagueIds = [121, 124]
    /// The sportIds the team list is asked for.
    static let sportIds = [mlb, aaa, aa, highA, lowA, complex]

    /// The levels a search covers, highest first.
    static let searchable = [aaa, aa, highA, lowA, complex, dsl]
    /// Every level the app can show, highest first.
    static let all = [mlb, aaa, aa, highA, lowA, shortSeasonA, rookieAdvanced, complex, dsl]

    static func code(sportId: Int, leagueId: Int?) -> Int {
        sportId == 16 && leagueId == dslLeagueId ? dsl : sportId
    }

    /// Short display abbreviation.
    static func abbrev(_ level: Int) -> String {
        switch level {
        case mlb: return "MLB"
        case aaa: return "AAA"
        case aa: return "AA"
        case highA: return "A+"
        case lowA: return "A"
        case shortSeasonA: return "A-"
        case rookieAdvanced: return "Rk+"
        case complex: return "Rk-C"
        case dsl: return "DSL"
        default: return ""
        }
    }

    /// Order index — lower == higher level (MLB == 0).
    static func order(_ level: Int) -> Int {
        all.firstIndex(of: level) ?? Int.max
    }
}
