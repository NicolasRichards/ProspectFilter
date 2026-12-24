import SwiftUI

@MainActor
final class PlayerDetailViewModel: ObservableObject {
    @Published var batterStints: [Stint] = []
    @Published var pitcherStints: [Stint] = []
    @Published var loading = true
    @Published var errorMessage: String?

    /// The page cancels the previous load when the user changes
    /// years, but cancellation doesn't stop it from finishing first — its
    /// cancelled network call typically fails faster than the new one
    /// succeeds. Without this, the old load could flip `loading` back to
    /// false (and its catch could still run) while the new season's fetch is
    /// still in flight, briefly showing the previous season's stats under
    /// the newly-selected year.
    private var generation = TaskGeneration()

    func load(personId: Int, season: Int, isPitcher: Bool) async {
        let mine = generation.next()
        loading = true; errorMessage = nil
        do {
            if isPitcher {
                let stints = try await MLBClient.pitcherLines(personId: personId, season: season)
                guard generation.isCurrent(mine) else { return }   // superseded
                pitcherStints = stints.filter { ($0.pitcher?.bf ?? 0) > 0 }
            } else {
                let stints = try await MLBClient.batterLines(personId: personId, season: season)
                guard generation.isCurrent(mine) else { return }   // superseded
                batterStints = stints.filter { ($0.batter?.pa ?? 0) > 0 }
            }
        } catch {
            guard generation.isCurrent(mine) else { return }   // superseded
            if !Task.isCancelled { errorMessage = MLBClient.friendlyMessage(for: error) }
        }
        guard generation.isCurrent(mine) else { return }   // superseded
        loading = false
    }

    /// Stints aggregated by level (handles multiple stints at the same level),
    /// highest level first.
    func batterByLevel() -> [(level: Int, counts: BatterCounts)] {
        var map: [Int: BatterCounts] = [:]
        for s in batterStints {
            guard let b = s.batter else { continue }
            map[s.level] = (map[s.level] ?? BatterCounts()) + b
        }
        return Level.all.compactMap { level in map[level].map { (level: level, counts: $0) } }
    }

    func pitcherByLevel() -> [(level: Int, counts: PitcherCounts)] {
        var map: [Int: PitcherCounts] = [:]
        for s in pitcherStints {
            guard let p = s.pitcher else { continue }
            map[s.level] = (map[s.level] ?? PitcherCounts()) + p
        }
        return Level.all.compactMap { level in map[level].map { (level: level, counts: $0) } }
    }
}

/// A player to show, and the season and role his page opens on.
struct PickedPlayer: Hashable {
    let personId: Int
    let fullName: String
    let isPitcher: Bool
    let season: Int
}

struct PlayerDetailView: View {
    let personId: Int
    let fullName: String
    let isPitcher: Bool
    /// Beside the list there is no navigation bar to carry the name.
    let isBesideList: Bool
    @State private var season: Int
    /// Kept here rather than in a `.task`: on a phone, a split view can report a
    /// page gone while it is still on screen, which would end its load for good.
    @State private var load: Task<Void, Never>?

    @EnvironmentObject private var filterStore: FilterStore
    @StateObject private var vm = PlayerDetailViewModel()

    private let minYear = 2005
    private var maxYear: Int { currentCalendarYear() }

    init(_ player: PickedPlayer, isBesideList: Bool) {
        personId = player.personId
        fullName = player.fullName
        isPitcher = player.isPitcher
        self.isBesideList = isBesideList
        _season = State(initialValue: player.season)
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                if isBesideList {
                    Text(fullName)
                        .font(.title2.bold())
                        .accessibilityAddTraits(.isHeader)
                }
                yearBar
                if vm.loading {
                    ProgressView("Loading \(String(season)) line…")
                        .frame(maxWidth: .infinity).padding(.top, 40)
                } else if let err = vm.errorMessage {
                    Text(err).foregroundStyle(.red).padding()
                } else {
                    // As many cards across as fit, each filling its column
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 250), spacing: 16, alignment: .top)], spacing: 16) {
                        if isPitcher { pitcherContent } else { batterContent }
                    }
                }
            }
            .padding()
        }
        // The grouped background is what makes the white level cards read as
        // cards in light mode; on the plain background they vanish into it.
        .background(Color(.systemGroupedBackground))
        .navigationTitle(fullName)
        .navigationBarTitleDisplayMode(.inline)
        .onChange(of: season, initial: true) {
            load?.cancel()
            load = Task { await vm.load(personId: personId, season: season, isPitcher: isPitcher) }
        }
    }

    // MARK: - Year bar

    private var yearBar: some View {
        HStack {
            Button { if season > minYear { season -= 1 } } label: {
                Image(systemName: "chevron.left.circle.fill").font(.title2)
            }.disabled(season <= minYear)
            Spacer()
            Text(String(season)).font(.title3.weight(.semibold)).monospacedDigit()
            Spacer()
            Button { if season < maxYear { season += 1 } } label: {
                Image(systemName: "chevron.right.circle.fill").font(.title2)
            }.disabled(season >= maxYear)
        }
        // Keeps the arrows beside the year they change where the page is wide
        .frame(maxWidth: 440)
        .frame(maxWidth: .infinity)
    }

    // MARK: - Batter content

    @ViewBuilder
    private var batterContent: some View {
        let levels = vm.batterByLevel()
        if levels.isEmpty {
            Text("No batting stats found for \(String(season)).")
                .foregroundStyle(.secondary)
        } else {
            let filters = filterStore.filters.batterFilters
            ForEach(levels, id: \.level) { row in
                batterLevelCard(Level.abbrev(row.level), row.counts, filters: filters)
            }
            // A combined card only where it adds something: two or more minor
            // league levels, or the majors on top of any minor league time.
            let minors = levels.filter { $0.level != Level.mlb }
            if minors.count > 1 {
                batterLevelCard("Combined (MiLB)", minors.map(\.counts).reduce(BatterCounts(), +), filters: filters)
            }
            if minors.count < levels.count, !minors.isEmpty {
                batterLevelCard("Combined (All)", levels.map(\.counts).reduce(BatterCounts(), +), filters: filters)
            }
        }
    }

    private func batterLevelCard(_ label: String, _ c: BatterCounts, filters: [BatterFilter]) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(label).font(.headline)
            Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 6) {
                GridRow {
                    statCell("PA", String(format: "%.0f", c.pa))
                    statCell("G",  String(format: "%.0f", c.gamesPlayed))
                    statCell("AVG", Metrics.text(.avg, from: c))
                }
                GridRow {
                    statCell("OBP", Metrics.text(.obp, from: c))
                    statCell("SLG", Metrics.text(.slg, from: c))
                    statCell("OPS", Metrics.text(.ops, from: c))
                }
                GridRow {
                    statCell("ISO", Metrics.text(.iso, from: c))
                    statCell("K%",  Metrics.text(BatterMetric.kPct, from: c))
                    statCell("BB%", Metrics.text(BatterMetric.bbPct, from: c))
                }
                GridRow {
                    statCell("SB",  Metrics.text(.sb, from: c))
                    statCell("SB%", Metrics.text(.sbPct, from: c))
                    statCell("BB/K", Metrics.text(.bbk, from: c))
                }
            }
            if !filters.isEmpty {
                filterResults(filters.map { f in
                    (id: f.id, label: "\(f.metric.rawValue) \(f.comparator.rawValue) \(Metrics.format(f.metric, f.value))",
                     passes: Metrics.passes(f, counts: c))
                })
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding()
        .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 12))
    }

    // MARK: - Pitcher content

    @ViewBuilder
    private var pitcherContent: some View {
        let levels = vm.pitcherByLevel()
        if levels.isEmpty {
            Text("No pitching stats found for \(String(season)).")
                .foregroundStyle(.secondary)
        } else {
            let filters = filterStore.filters.pitcherFilters
            ForEach(levels, id: \.level) { row in
                pitcherLevelCard(Level.abbrev(row.level), row.counts, filters: filters)
            }
            let minors = levels.filter { $0.level != Level.mlb }
            if minors.count > 1 {
                pitcherLevelCard("Combined (MiLB)", minors.map(\.counts).reduce(PitcherCounts(), +), filters: filters)
            }
            if minors.count < levels.count, !minors.isEmpty {
                pitcherLevelCard("Combined (All)", levels.map(\.counts).reduce(PitcherCounts(), +), filters: filters)
            }
        }
    }

    private func pitcherLevelCard(_ label: String, _ c: PitcherCounts, filters: [PitcherFilter]) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text(label).font(.headline)
                Spacer()
                Text(c.isStarter ? "SP" : "RP")
                    .font(.caption.weight(.semibold))
                    .padding(.horizontal, 6).padding(.vertical, 2)
                    .background(Color.accentColor.opacity(0.15), in: RoundedRectangle(cornerRadius: 4))
            }
            Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 6) {
                GridRow {
                    statCell("IP",  Metrics.formatIP(c.outs))
                    statCell("G",   String(format: "%.0f", c.games))
                    statCell("GS",  String(format: "%.0f", c.gamesStarted))
                }
                GridRow {
                    statCell("ERA",  Metrics.text(.era, from: c))
                    statCell("WHIP", Metrics.text(.whip, from: c))
                    statCell("BAA",  Metrics.text(.baa, from: c))
                }
                GridRow {
                    statCell("K%",    Metrics.text(PitcherMetric.kPct, from: c))
                    statCell("BB%",   Metrics.text(PitcherMetric.bbPct, from: c))
                    statCell("K-BB%", Metrics.text(.kbbPct, from: c))
                }
            }
            if !filters.isEmpty {
                filterResults(filters.map { f in
                    (id: f.id, label: "\(f.metric.rawValue) \(f.comparator.rawValue) \(Metrics.format(f.metric, f.value))",
                     passes: Metrics.passes(f, counts: c))
                })
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding()
        .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 12))
    }

    // MARK: - Shared components

    private func statCell(_ label: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(label).font(.caption2).foregroundStyle(.secondary)
            Text(value).font(.callout.monospacedDigit().weight(.medium))
                // Large text in a narrow column would push a % onto its own line
                .lineLimit(1).minimumScaleFactor(0.6)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func filterResults(_ results: [(id: UUID, label: String, passes: Bool)]) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Divider()
            Text("Active filters").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
            ForEach(results, id: \.id) { r in
                HStack(spacing: 6) {
                    Image(systemName: r.passes ? "checkmark.circle.fill" : "xmark.circle.fill")
                        .foregroundStyle(r.passes ? .green : .red)
                        .font(.caption)
                    Text(r.label).font(.caption).foregroundStyle(.primary)
                }
            }
        }
    }
}
