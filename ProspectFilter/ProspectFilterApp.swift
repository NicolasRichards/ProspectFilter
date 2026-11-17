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
    @State private var showFilters = true
    @State private var showHelp = false
    /// Held here rather than left to the Edit button's default, so it can be
    /// switched off on the way to Find. Edit mode is one setting for the whole
    /// screen, and left on it greys out the result rows there, with no Done
    /// button on that tab to end it.
    @State private var editMode: EditMode = .inactive

    var body: some View {
        NavigationStack {
            ZStack {
                FiltersView()
                    .opacity(showFilters ? 1 : 0)
                    .allowsHitTesting(showFilters)
                    .accessibilityHidden(!showFilters)
                MainView()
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
                ToolbarItem(placement: .topBarTrailing) {
                    Button { showHelp = true } label: {
                        Image(systemName: "questionmark.circle")
                    }
                }
                ToolbarItem(placement: .principal) {
                    Picker("", selection: $showFilters) {
                        Text("Filters").tag(true)
                        Text("Find").tag(false)
                    }
                    .pickerStyle(.segmented)
                    .frame(width: 200)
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
            .navigationDestination(isPresented: $showHelp) {
                HelpView()
            }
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
            .foregroundStyle(Color.primary)
            .textCase(nil)
            .listRowInsets(EdgeInsets(top: 0, leading: 0, bottom: 10, trailing: 0))
            .accessibilityAddTraits(.isHeader)
    }
}
