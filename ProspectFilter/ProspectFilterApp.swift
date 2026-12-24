import SwiftUI

@main
struct ProspectFilterApp: App {
    @StateObject private var filterStore = FilterStore()

    init() {
        TipJar.shared.startListening()
    }

    var body: some Scene {
        WindowGroup {
            RootView()
                .environmentObject(filterStore)
        }
    }
}

struct RootView: View {
    @StateObject private var search = MainViewModel()
    @State private var showFilters = true
    @State private var showHelp = false
    /// Held here rather than left to the Edit button's default, so it can be
    /// switched off on the way to Find. Edit mode is one setting for the whole
    /// screen, and left on it greys out the result rows there, with no Done
    /// button on that tab to end it.
    @State private var editMode: EditMode = .inactive
    /// The player whose page is beside the list, or pushed over it on a phone.
    @State private var player: PickedPlayer?
    /// False while `player` is only the top match, shown by default.
    @State private var pickedByUser = false
    /// What a phone shows of the two: the page once a player is picked, else the list.
    @State private var phoneColumn = NavigationSplitViewColumn.sidebar
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass

    private var isBesideList: Bool { horizontalSizeClass == .regular }

    /// List and player side by side where there is room; the list alone, with
    /// the player pushed over it, on a phone.
    var body: some View {
        NavigationSplitView(columnVisibility: .constant(.all), preferredCompactColumn: $phoneColumn) {
            // Its own stack, so Help slides over the list rather than the player
            NavigationStack {
                tabs
                    .toolbar(removing: .sidebarToggle)
                    .navigationDestination(isPresented: $showHelp) {
                        HelpView()
                            .toolbar(removing: .sidebarToggle)
                    }
            }
            // Each the least that holds "Organization" and its value on one line:
            // the minimum on an iPhone Duo held upright, the ideal on a Mac
            .navigationSplitViewColumnWidth(min: 360, ideal: 380, max: 420)
        } detail: {
            Group {
                if let player {
                    PlayerDetailView(player, isBesideList: isBesideList)
                        .id(player)
                } else {
                    GeometryReader { page in
                        ContentUnavailableView("No Player Selected", systemImage: "person.crop.rectangle",
                                               description: Text("Set your filters, then tap Find Players. The first match opens here."))
                            // Blank while it has the screen to itself, as it does for a
                            // moment at launch on an iPhone Duo held upright
                            .opacity(page.frame(in: .global).minX > 0 ? 1 : 0)
                    }
                    .background(Color(.systemGroupedBackground))
                }
            }
            // Beside the list this bar has nothing to hold: the page shows the
            // name itself, and the back button is only for a phone
            .toolbar(isBesideList ? .hidden : .automatic, for: .navigationBar)
        }
        .navigationSplitViewStyle(.balanced)
        .onChange(of: search.results) { updatePlayer() }
        .onChange(of: horizontalSizeClass) { updatePlayer() }
        .onChange(of: player == nil) { updatePlayer() }
    }

    private var tabs: some View {
        ZStack {
            FiltersView()
                .opacity(showFilters ? 1 : 0)
                .allowsHitTesting(showFilters)
                .accessibilityHidden(!showFilters)
            MainView(vm: search, selection: selection, isBesidePage: isBesideList)
                .opacity(showFilters ? 0 : 1)
                .allowsHitTesting(!showFilters)
                .accessibilityHidden(showFilters)
                // Nothing on Find is editable; never let it take Edit mode.
                .environment(\.editMode, .constant(.inactive))
        }
        // The name is drawn by each tab (see AppTitle); here it only
        // labels the back button on the screens pushed from this one.
        .navigationTitle("ProspectFilter")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            // The same button either way, but a new one for each layout: an iPhone
            // Duo that is folded, opened, turned and folded again loses a button
            // that was carried across
            if isBesideList { helpButton } else { helpButton }
            ToolbarItem(placement: .principal) {
                Picker("", selection: $showFilters) {
                    Text("Filters").tag(true)
                    Text("Find").tag(false)
                }
                .pickerStyle(.segmented)
                // Gives way where the column is too narrow for it and both buttons
                .frame(minWidth: 150, idealWidth: 200, maxWidth: 200)
                .tint(showFilters ? .blue : .green)
            }
            if showFilters {
                ToolbarItem(placement: .topBarLeading) { EditButton() }
            }
        }
        .environment(\.editMode, $editMode)
        .onChange(of: showFilters) { _, showingFilters in
            if !showingFilters { editMode = .inactive }
        }
    }

    private var helpButton: some ToolbarContent {
        ToolbarItem(placement: .topBarTrailing) {
            Button { showHelp = true } label: {
                Image(systemName: "questionmark.circle")
            }
        }
    }

    // MARK: - The player shown

    /// The highlighted result, by person ID. nil is a phone's way back to the list.
    private var selection: Binding<Int?> {
        Binding {
            player?.personId
        } set: { id in
            player = search.results?.first { $0.personId == id }.map(search.page(for:))
            pickedByUser = player != nil
            phoneColumn = pickedByUser ? .detail : .sidebar
        }
    }

    /// Beside the list there is always a player to show once a search has found
    /// one: the top match, until another is picked, and again once a new search
    /// leaves that one out. On a phone nothing is chosen for the user, or taken away.
    private func updatePlayer() {
        guard isBesideList else {
            if !pickedByUser { player = nil }
            return
        }
        // Mid-search, or after a failed one: keep the page that's up
        guard let results = search.results else { return }
        if pickedByUser, let match = results.first(where: { $0.personId == player?.personId }) {
            player = search.page(for: match)
        } else {
            player = results.first.map(search.page(for:))
            pickedByUser = false
            phoneColumn = .sidebar
        }
    }
}

/// The app's name at the top of each tab, as the header of its first section.
/// The navigation bar's own large title can't do this: the two tabs are two
/// lists stacked in one screen, and from iOS 26 the bar attaches its large
/// title to only one of them, leaving the other with an empty band.
struct AppTitle: View {
    var body: some View {
        Text("ProspectFilter")
            .font(.largeTitle.bold())
            // Very large text would break the name in two beside a player's page
            .lineLimit(1).minimumScaleFactor(0.6)
            .foregroundStyle(Color.primary)
            .textCase(nil)
            .listRowInsets(EdgeInsets(top: 0, leading: 0, bottom: 10, trailing: 0))
            .accessibilityAddTraits(.isHeader)
    }
}
