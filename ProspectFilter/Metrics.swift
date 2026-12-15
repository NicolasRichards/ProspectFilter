import Foundation

/// Metric computation and filter evaluation. No scoring — just values.
enum Metrics {

    // MARK: - IP conversion (baseball "decimal" innings are thirds, not tenths)

    static func ipToOuts(_ ip: Double) -> Double {
        let whole = ip.rounded(.towardZero)
        let frac = ((ip - whole) * 10).rounded()
        return whole * 3 + frac
    }

    static func outsToIP(_ outs: Double) -> Double { outs / 3.0 }

    // MARK: - Batter metric computation

    /// Returns the metric value in "filter units" (percent metrics × 100, counts raw).
    static func compute(_ metric: BatterMetric, from c: BatterCounts) -> Double? {
        switch metric {
        case .avg:
            return c.ab > 0 ? c.h / c.ab : nil
        case .obp:
            let denom = c.ab + c.bb + c.hbp + c.sf
            return denom > 0 ? (c.h + c.bb + c.hbp) / denom : nil
        case .slg:
            return c.ab > 0 ? c.tb / c.ab : nil
        case .ops:
            let obpDenom = c.ab + c.bb + c.hbp + c.sf
            guard c.ab > 0 || obpDenom > 0 else { return nil }
            let obp = obpDenom > 0 ? (c.h + c.bb + c.hbp) / obpDenom : 0.0
            let slg = c.ab > 0 ? c.tb / c.ab : 0.0
            return obp + slg
        case .iso:
            return c.ab > 0 ? (c.tb - c.h) / c.ab : nil
        case .sb:
            return c.sb
        case .sbPct:
            let attempts = c.sb + c.cs
            return attempts > 0 ? (c.sb / attempts) * 100 : nil
        case .bbPct:
            return c.pa > 0 ? (c.bb / c.pa) * 100 : nil
        case .kPct:
            return c.pa > 0 ? (c.so / c.pa) * 100 : nil
        case .bbk:
            // Zero strikeouts with any walks is the best possible ratio, not
            // undefined — it must satisfy an "at least" filter, not auto-fail
            // one. 0/0 (no walks either) is the one genuinely undefined case.
            if c.so > 0 { return c.bb / c.so }
            return c.bb > 0 ? Double.infinity : nil
        case .g:
            return c.gamesPlayed
        }
    }

    // MARK: - Pitcher metric computation

    static func compute(_ metric: PitcherMetric, from c: PitcherCounts) -> Double? {
        let ip = outsToIP(c.outs)
        switch metric {
        case .era:
            return ip > 0 ? (c.earnedRuns / ip) * 9.0 : nil
        case .whip:
            return ip > 0 ? (c.bb + c.h) / ip : nil
        case .baa:
            return c.ab > 0 ? c.h / c.ab : nil
        case .kPct:
            return c.bf > 0 ? (c.so / c.bf) * 100 : nil
        case .bbPct:
            return c.bf > 0 ? (c.bb / c.bf) * 100 : nil
        case .kbbPct:
            guard c.bf > 0 else { return nil }
            return ((c.so - c.bb) / c.bf) * 100
        case .g:
            return c.games
        case .gs:
            return c.gamesStarted
        }
    }

    // MARK: - Display precision

    /// How many decimal places each metric is shown with. Filters are judged at
    /// the same precision, so a hitter shown at .300 passes "AVG ≥ .300" even
    /// when the unrounded figure is .2996: what the screen shows is what counts.
    static func decimals(_ metric: BatterMetric) -> Int {
        switch metric {
        case .avg, .obp, .slg, .ops, .iso: return 3
        case .sb, .g: return 0
        case .sbPct, .bbPct, .kPct: return 1
        case .bbk: return 2
        }
    }

    static func decimals(_ metric: PitcherMetric) -> Int {
        switch metric {
        case .era, .whip: return 2
        case .baa: return 3
        case .kPct, .bbPct, .kbbPct: return 1
        case .g, .gs: return 0
        }
    }

    /// The value counted in units of its last shown digit (.2996 at three
    /// places is 300). Formatting and filtering both go through this, so they
    /// can't round a borderline value differently. Stays a Double so an
    /// infinite BB/K passes through untouched.
    private static func shown(_ value: Double, places: Int) -> Double {
        (value * pow(10, Double(places))).rounded()
    }

    // MARK: - Filter evaluation

    static func passes(_ filter: BatterFilter, counts: BatterCounts) -> Bool {
        guard let v = compute(filter.metric, from: counts) else { return false }
        let places = decimals(filter.metric)
        let value = shown(v, places: places), cutoff = shown(filter.value, places: places)
        return filter.comparator == .atLeast ? value >= cutoff : value <= cutoff
    }

    static func passes(_ filter: PitcherFilter, counts: PitcherCounts) -> Bool {
        guard let v = compute(filter.metric, from: counts) else { return false }
        let places = decimals(filter.metric)
        let value = shown(v, places: places), cutoff = shown(filter.value, places: places)
        return filter.comparator == .atLeast ? value >= cutoff : value <= cutoff
    }

    // MARK: - Formatting

    /// Baseball rate formatting. Values below 1 drop the leading zero (".310"),
    /// values at or above 1 keep the whole part ("1.050"). OPS routinely clears
    /// 1.000, so the leading digit can never be dropped unconditionally.
    static func rate(_ value: Double) -> String {
        guard value.isFinite else { return value.isNaN ? "—" : "∞" }
        let thousandths = Int(abs(shown(value, places: 3)))
        let sign = value < 0 ? "-" : ""
        let whole = thousandths / 1000
        let frac = thousandths % 1000
        return whole == 0
            ? String(format: "%@.%03d", sign, frac)
            : String(format: "%@%d.%03d", sign, whole, frac)
    }

    static func format(_ metric: BatterMetric, _ value: Double) -> String {
        switch metric {
        case .avg, .obp, .slg, .ops, .iso:
            return rate(value)
        case .sb, .g:
            return String(format: "%.0f", value)
        case .sbPct, .bbPct, .kPct:
            return String(format: "%.1f%%", shown(value, places: 1) / 10)
        case .bbk:
            return value.isInfinite ? "∞" : String(format: "%.2f", shown(value, places: 2) / 100)
        }
    }

    static func format(_ metric: PitcherMetric, _ value: Double) -> String {
        switch metric {
        case .era, .whip:
            return String(format: "%.2f", shown(value, places: 2) / 100)
        case .baa:
            return rate(value)
        case .kPct, .bbPct, .kbbPct:
            return String(format: "%.1f%%", shown(value, places: 1) / 10)
        case .g, .gs:
            return String(format: "%.0f", value)
        }
    }

    /// A metric as a stat card shows it: a dash when it can't be computed (no
    /// at-bats, no outs recorded) rather than a zero that reads as a real figure.
    static func text(_ metric: BatterMetric, from counts: BatterCounts) -> String {
        compute(metric, from: counts).map { format(metric, $0) } ?? "—"
    }

    static func text(_ metric: PitcherMetric, from counts: PitcherCounts) -> String {
        compute(metric, from: counts).map { format(metric, $0) } ?? "—"
    }

    // MARK: - IP display

    static func formatIP(_ outs: Double) -> String {
        let whole = Int(outs / 3)
        let rem = Int(outs.truncatingRemainder(dividingBy: 3))
        return rem == 0 ? "\(whole).0" : "\(whole).\(rem)"
    }
}
