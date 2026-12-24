# ProspectFilter

iOS and iPadOS app, also built for Mac Catalyst (SwiftUI, Swift 6, iOS 17.0+), that finds minor league players who meet stat thresholds the user defines: OBP, ERA, K%, SB and so on, across every organization or a single org, level or age group. Live on the App Store. A generalization of the owner's private PDBLScore app: same MLB Stats API plumbing, but with user-editable filters instead of fixed scoring.

## Workflow

The owner runs Claude Code locally on a Mac, in this folder, and opens the project in Xcode to find the latest changes. The owner does not use Terminal, so do not ask them to run git or shell commands; do the git work yourself. This folder is the only source; `~/Documents/Claude App Notes/ProspectFilter/` holds the owner's notes and assets (icon source, a saved filter set, a screenshot) and is read-only reference, never code.

- Build from the command line with `xcodebuild -project ProspectFilter.xcodeproj -scheme ProspectFilter -destination 'generic/platform=iOS Simulator' CODE_SIGNING_ALLOWED=NO build` (verified on the owner's Mac, 2026-10-27). Do not report a build as passing unless one actually ran. There is no test target.
- Cloud sessions work on a fresh clone with no Xcode: say plainly that a change is unbuilt, push a `claude/...` branch, and merge it into `main` rather than copying its commits onto `main`.
- `ProspectFilter.xcodeproj` is hand-authored with synchronized folder groups (no XcodeGen). New files in `ProspectFilter/` are picked up without editing `project.pbxproj`.
- Before committing, review your own diff for regressions. Commit and push to `main` when the work is done.

## Layout

- `ProspectFilter/Models.swift`: core types (batter and pitcher counts, metrics, filters, match results)
- `MLBClient.swift`: MLB Stats API client (rosters, stats per level, current team, IL status, season ages)
- `Metrics.swift`: metric computation and pass/fail (`ipToOuts`, `outsToIP`, `compute`, `passes`, `format`)
- `FilterStore.swift`: the filter set (min PA, min IP, batter and pitcher filters), persisted as JSON
- `FiltersView.swift` (screen 1), `MainView.swift` + `MainViewModel` (screen 2: cohort, Find, results), `PlayerDetailView.swift`, `HelpView.swift`
- `TipJar.swift`, `TipJarSection.swift`, `ProspectFilter.storekit`
- `docs/`: GitHub Pages site (privacy and support page)

## Conventions and gotchas

- Percentage metrics (K%, BB%, SB%, K-BB%) are stored and entered as percent numbers (25 means 25%); `Metrics.compute` returns them times 100. Rate metrics (AVG, OBP and so on) are raw decimals.
- Starters versus relievers: a pitcher is a reliever when batters faced per appearance is under 10 (`PitcherCounts.relieverBFPerGame`), matching PDBLScore. BAA is hits / at-bats (not batters faced). Season age is the age on July 1 of the season.
- The current season (`currentSeasonYear()`, the default search season and the detail screen's starting year) is the year in America/New_York, minus one before March 20, because minor league games don't start until the last week of March. The Season picker also offers every season back to 2021 (when the minor leagues took their present shape). The detail year bar can go up to the calendar year (`currentCalendarYear()`). "Now promoted to MLB" notes only show March 20 through September (`isDuringSeason()`): in the offseason a 40-man player's current team is the parent club.
- Levels are the `Level` codes in `Models.swift`: MLB's sportId, except that the Dominican Summer League (sportId 16, league 130) gets its own code, 16130, apart from the Arizona and Florida complex leagues (sportId 16, leagues 121 and 124, shown as "Rk-C"). Search covers AAA, AA, A+, A, Rk-C and DSL. The detail screen also shows Class A Short Season (15) and Rookie Advanced (5442), which ended after 2020.
- Search stats come from the league-wide endpoint, one request per level (two for Rk-C): `stats?stats=season&group=…&sportId=…&playerPool=ALL`, one row per player already totalled across his teams at that level. Never go back to one request per player per level: that was about 17,500 requests and 3-4 minutes for the default search. The detail screen gets a player's season in one request with `leagueListId=mlb_milb`. Team lists, rosters, stat tables, birth dates and current teams are kept in memory (`MLBClient`'s shelves): stats, rosters and current teams for five minutes, matching MLB's own cache headers; team lists and birth dates for the session.
- "All minor league levels" judges the combined line across the searched levels; a player on several rosters is kept once (highest level, but a club that still has him beats one that released him). A stat level that fails to load fails the search; a roster that fails only marks the results incomplete, unless every roster failed.
- Filters are judged at the precision a metric is shown (`Metrics.decimals`): a hitter shown at .300 meets "AVG ≥ .300". Undefined stats (no at-bats, no outs) show "—", never 0.
- Network fan-out is bounded (`mapConcurrently` and the request gate, cap 8). A failed search shows only the error, never an empty "No players match" list.
- Results and per-player loads are guarded by generation tokens, so a superseded search or season switch can't overwrite newer results. Keep that pattern for any new async load.
- Full-season rosters list everyone who was on a team that season, including players since released, traded or retired (`RosterStatus.departure`). For the current season, matches are checked against their current team after filtering: a single-organization search drops anyone now with another club or released, and an all-organizations search marks them with a gray badge. IL badges and level notes come from the same check. A failure there falls back to unflagged results rather than discarding the search. Past seasons show no badges or notes.
- Position IF covers 1B, 2B, 3B, SS and the generic "IF" roster listing (common at rookie level); OF covers LF, CF, RF and "OF".
- `RootView` is a split view. Where there is room (regular width: iPad, Mac, an open iPhone Duo, a large iPhone held sideways) the Filters and Find tabs sit on the left and the player's page on the right, starting with the top match; a phone pushes the page over the list. The player shown is held in `RootView` (`player`, `pickedByUser`), so a pick survives folding and turning, while a player shown only by default gives way to the list. Lay out by size class or available width, never by device.
- Keep the page's own navigation bar free of toolbar items that come and go with the size class: on an iPhone Duo, that makes the back button vanish when it folds.
- The list's Help button is the opposite: it has to be a new item for each size class (the odd-looking `if isBesideList { helpButton } else { helpButton }`). Kept as one item, it is an empty circle on an iPhone Duo that is closed sideways, opened, turned and closed again. Test any toolbar change with that sequence.
- On a phone, that split view tells every page after the first that it has disappeared while it is still on screen. So the page's load must not live in `.task` or `onAppear` (it is cancelled and never restarted, leaving "No batting stats found"): `PlayerDetailView` starts its own Task from `.onChange(of: season, initial: true)`. Test any change to it by opening two players in a row on an iPhone.
- The result rows are tagged for `List(selection:)`, not `NavigationLink`s, and draw their own arrow on a phone. A link could be answered by the stack that Help slides over, which has no page for it.
- Edit mode is held by `RootView` and switched off on the way to Find; left on, it disables the result rows. The app title is drawn by each tab (`AppTitle`), not the navigation bar, because the bar's large title attaches to only one of the two stacked lists on iOS 26.
- Results rows deliberately do not show team names. Real affiliate names in an App Store screenshot caused a Guideline 4.1(a) rejection.
- App Store listing: never use the literal "MLB" or "MiLB" in the name, subtitle, description or keywords. Spell out "minor league" or "major league". In-app text and code are fine.
- Tip jar: consumable tips `com.nicolasrichards.ProspectFilter.tip.{small,medium,large}`; the `Transaction.updates` listener is a Task owned by `TipJar.shared`, started once from the `App` init (`startListening()`, idempotent).
- Version bumps are their own commits, titled like `Bump to 1.6 (10)`. The owner archives and uploads from Xcode.
- The repo is public on purpose (GitHub Pages), so never commit secrets.

## Docs

`README.md` is only the App Store description, one paragraph.
