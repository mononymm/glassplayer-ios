import SwiftUI
import UniformTypeIdentifiers

enum Route: Hashable {
    case show(PlexItem)
    case section(PlexSection)
    /// A show opened on one season (rating key of the season).
    case season(PlexItem, String)
}

struct HomeView: View {
    @EnvironmentObject var plex: PlexStore
    var play: (PlayRequest) -> Void

    @StateObject private var nav = Nav()
    @State private var query = ""
    @State private var results: [PlexItem] = []
    @State private var searchTask: Task<Void, Never>?
    @State private var localFiles: [URL] = []
    private var starting: String? { nav.starting }

    var body: some View {
        ZStack {
            stack
            SideBar()
        }
        .environmentObject(nav)
        .onAppear { nav.play = play; nav.plex = plex }
    }

    private var stack: some View {
        NavigationStack(path: $nav.path) {
            ZStack {
                Backdrop()
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 30) {
                        if !query.isEmpty {
                            searchResults.padding(.top, 12)
                        } else {
                            if !heroItems.isEmpty {
                                HeroCarousel(items: heroItems, play: { start($0) }, details: { details($0) })
                                    .padding(.bottom, -14)
                            }
                            homeRows
                        }
                    }
                    .padding(.bottom, 12)
                }
                // Only the hero runs under the status bar. Without it (server still loading,
                // or the Retry card) content starts below the toolbar, where it can be tapped.
                .ignoresSafeArea(edges: query.isEmpty && !heroItems.isEmpty ? .top : [])
                .refreshable { await plex.refreshHome() }

                if plex.loading && plex.continueWatching.isEmpty && plex.sections.isEmpty {
                    ProgressView().tint(.white).controlSize(.large)
                }
            }
            .navigationTitle("")
            .navigationBarTitleDisplayMode(.inline)
            .toolbarBackground(.hidden, for: .navigationBar)
            .onAppear { nav.current = "" }
            .onChange(of: query) { _, q in runSearch(q) }
            .toolbar {
                // top left: the logo opens the side bar (libraries, settings, search)
                ToolbarItem(placement: .topBarLeading) { LogoButton() }
                    .sharedBackgroundVisibility(.hidden)
                ToolbarItem(placement: .topBarTrailing) {
                    if nav.searching || !query.isEmpty {
                        CompactSearchField(text: $query, autofocus: true) { nav.searching = false }
                    } else {
                        RoundIconButton(systemImage: "magnifyingglass", label: "Search") { nav.searching = true }
                    }
                }
                .sharedBackgroundVisibility(.hidden)
            }
            .navigationDestination(for: Route.self) { route in
                switch route {
                case .show(let item): ShowView(show: item, play: play)
                case .season(let item, let season): ShowView(show: item, play: play, initialSeason: season)
                case .section(let s): SectionView(section: s, play: play)
                }
            }
        }
        .task {
            localFiles = LocalFiles.documents()
            if plex.continueWatching.isEmpty { await plex.refreshHome() }
        }
        .sheet(isPresented: $nav.settings) { SettingsView().environmentObject(plex) }
        .fileImporter(isPresented: $nav.importing, allowedContentTypes: [.movie, .video, .audiovisualContent, .data]) { result in
            if case .success(let url) = result { play(LocalFiles.request(for: url)) }
        }
    }

    // MARK: rows

    @ViewBuilder private var homeRows: some View {
        if let err = plex.homeError {
            HStack(spacing: 10) {
                Image(systemName: "wifi.exclamationmark").foregroundStyle(Theme.accent)
                Text(err).font(.subheadline)
                Spacer()
                Button("Retry") { Task { await plex.pickServer() } }.buttonStyle(.glass)
            }
            .padding(16)
            .glassEffect(.regular, in: .rect(cornerRadius: 20))
            .padding(.horizontal)
        }

        if !plex.continueWatching.isEmpty {
            RowHeader(title: "Continue watching")
            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(spacing: 14) {
                    ForEach(plex.continueWatching) { item in
                        WideCard(item: item, busy: starting == item.ratingKey)
                            .onTapGesture { start(item) }
                            .contextMenu { ItemMenu(item: item) }
                    }
                }
                .padding(.horizontal)
            }
        }

        ForEach(plex.orderedSections) { sec in
            if let items = plex.recent[sec.key], !items.isEmpty {
                NavigationLink(value: Route.section(sec)) {
                    RowHeader(title: sec.title, chevron: true)
                }
                .buttonStyle(.plain)
                ScrollView(.horizontal, showsIndicators: false) {
                    LazyHStack(alignment: .top, spacing: 14) {
                        ForEach(items) { item in
                            PosterCard(item: item, width: 124)
                                .onTapGesture { open(item) }
                                .contextMenu { ItemMenu(item: item) }
                        }
                    }
                    .padding(.horizontal)
                }
            }
        }

        if !localFiles.isEmpty {
            RowHeader(title: "On this iPhone")
            VStack(spacing: 0) {
                ForEach(localFiles, id: \.self) { url in
                    Button { play(LocalFiles.request(for: url)) } label: {
                        HStack {
                            Image(systemName: "film").foregroundStyle(Theme.accent)
                            Text(url.deletingPathExtension().lastPathComponent).lineLimit(1)
                            Spacer()
                            Image(systemName: "play.fill").font(.caption).foregroundStyle(Theme.secondaryText)
                        }
                        .padding(.vertical, 12).padding(.horizontal, 16)
                    }
                    .buttonStyle(.plain)
                }
            }
            .glassEffect(.regular, in: .rect(cornerRadius: 20))
            .padding(.horizontal)
        }
    }

    @ViewBuilder private var searchResults: some View {
        if results.isEmpty {
            Text("No matches").foregroundStyle(Theme.secondaryText).padding()
        } else {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 110), spacing: 14)], spacing: 18) {
                ForEach(results) { item in
                    PosterCard(item: item, width: nil)
                        .onTapGesture { open(item) }
                }
            }
            .padding(.horizontal)
        }
    }

    // MARK: actions

    private var heroItems: [PlexItem] {
        let cw = Array(plex.continueWatching.prefix(6))
        if !cw.isEmpty { return cw }
        return plex.orderedSections.compactMap { plex.recent[$0.key]?.first }.prefix(6).map { $0 }
    }

    private func details(_ item: PlexItem) {
        if item.isEpisode, let show = item.grandparentRatingKey { openShow(ratingKey: show, title: item.grandparentTitle ?? "") }
        else if item.type == "show" { nav.path.append(Route.show(item)) }
        else { start(item) }
    }

    private func open(_ item: PlexItem) {
        if item.type == "show" { nav.path.append(Route.show(item)) }
        else if item.type == "season", let show = item.parentRatingKey { nav.openSeason(show: show, season: item.ratingKey) }
        else { start(item) }
    }

    private func openShow(ratingKey: String, title: String) { nav.openShow(ratingKey) }

    private func start(_ item: PlexItem, fromStart: Bool = false) { nav.start(item, fromStart: fromStart) }

    private func runSearch(_ q: String) {
        searchTask?.cancel()
        let text = q.trimmingCharacters(in: .whitespaces)
        guard !text.isEmpty else { results = []; return }
        searchTask = Task {
            try? await Task.sleep(nanoseconds: 150_000_000)
            if Task.isCancelled { return }
            await plex.loadTitles()
            if !Task.isCancelled { results = plex.search(text) }
        }
    }
}

struct RowHeader: View {
    let title: String
    var chevron = false
    var body: some View {
        HStack(spacing: 6) {
            Text(title).font(.title3.weight(.bold))
            if chevron { Image(systemName: "chevron.right").font(.subheadline.weight(.bold)).foregroundStyle(Theme.secondaryText) }
            Spacer()
        }
        .foregroundStyle(.white)
        .padding(.horizontal)
        .padding(.bottom, -16)
    }
}

/// Portrait poster card (shows, movies).
struct PosterCard: View {
    @EnvironmentObject var plex: PlexStore
    let item: PlexItem
    let width: CGFloat?

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            PosterImage(url: plex.imageURL(item.posterPath, width: 240, height: 360))
                .aspectRatio(2 / 3, contentMode: .fit)
                .frame(width: width)
                .overlay(alignment: .topTrailing) {
                    if plex.isWatched(item) { WatchedBadge().padding(6) }
                    else if let u = unwatchedCount { CountBadge(n: u).padding(6) }
                }
                .overlay(alignment: .bottom) {
                    if let p = plex.progress(item) { ProgressLine(value: p).padding(8) }
                }
            Text(item.displayTitle).font(.footnote.weight(.semibold)).lineLimit(1)
            if let sub = item.displaySubtitle {
                Text(sub).font(.caption).foregroundStyle(Theme.secondaryText).lineLimit(1)
            }
        }
        .frame(width: width)
        .foregroundStyle(.white)
        .contentShape(Rectangle())
    }

    private var unwatchedCount: Int? {
        guard item.type == "show", let l = item.leafCount, let v = item.viewedLeafCount, l > v, v > 0 else { return nil }
        return l - v
    }
}

struct CountBadge: View {
    let n: Int
    var body: some View {
        Text("\(n)")
            .font(.caption2.weight(.bold))
            .foregroundStyle(.white)
            .padding(.horizontal, 7).padding(.vertical, 4)
            .glassEffect(.regular.tint(Theme.accent.opacity(0.7)), in: .capsule)
    }
}

/// Landscape card for Continue watching, with progress.
struct WideCard: View {
    @EnvironmentObject var plex: PlexStore
    let item: PlexItem
    var busy = false

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            PosterImage(url: plex.imageURL(item.stillPath, width: 300, height: 170), corner: 16)
                .frame(width: 260, height: 146)
                .overlay(alignment: .bottomLeading) {
                    LinearGradient(colors: [.clear, .black.opacity(0.55)], startPoint: .center, endPoint: .bottom)
                        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                        .allowsHitTesting(false)
                }
                .overlay(alignment: .bottomLeading) {
                    if let logo = plex.logoURL(for: item) {
                        AsyncImage(url: logo) { ph in
                            if case .success(let img) = ph { img.resizable().scaledToFit() } else { Color.clear }
                        }
                        .frame(maxWidth: 110, maxHeight: 38, alignment: .bottomLeading)
                        .padding(.leading, 12)
                        .padding(.bottom, 16)
                        .shadow(color: .black.opacity(0.5), radius: 4)
                    }
                }
                .overlay {
                    Image(systemName: "play.fill")
                        .font(.title3)
                        .foregroundStyle(.white)
                        .frame(width: 46, height: 46)
                        .glassEffect(.regular, in: .circle)
                        .opacity(busy ? 0 : 1)
                    if busy { ProgressView().tint(.white) }
                }
                .overlay(alignment: .bottom) {
                    if let p = plex.progress(item) { ProgressLine(value: p).padding(10) }
                }
            Text(item.displayTitle).font(.subheadline.weight(.semibold)).lineLimit(1)
            if let sub = item.displaySubtitle {
                Text(sub).font(.caption).foregroundStyle(Theme.secondaryText).lineLimit(1)
            }
        }
        .frame(width: 260)
        .task { _ = await plex.show(for: item) }
        .foregroundStyle(.white)
        .contentShape(Rectangle())
    }
}

/// Reorder (drag) and show/hide the library rows on the home page.
struct EditHomeView: View {
    @EnvironmentObject var plex: PlexStore
    @Environment(\.dismiss) private var dismiss
    @State private var keys: [String] = []
    @State private var hidden: Set<String> = []

    var body: some View {
        NavigationStack {
            List {
                Section {
                    ForEach(keys, id: \.self) { key in
                        if let sec = plex.sections.first(where: { $0.key == key }) {
                            HStack(spacing: 12) {
                                Image(systemName: sec.type == "movie" ? "film" : "tv")
                                    .foregroundStyle(hidden.contains(key) ? Theme.secondaryText : Theme.accent)
                                    .frame(width: 24)
                                Text(sec.title)
                                    .foregroundStyle(hidden.contains(key) ? Theme.secondaryText : .white)
                                Spacer()
                                Button {
                                    if hidden.contains(key) { hidden.remove(key) } else { hidden.insert(key) }
                                } label: {
                                    Image(systemName: hidden.contains(key) ? "eye.slash" : "eye")
                                        .foregroundStyle(hidden.contains(key) ? Theme.secondaryText : .white)
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }
                    .onMove { from, to in keys.move(fromOffsets: from, toOffset: to) }
                } footer: {
                    Text("Drag to reorder. Tap the eye to hide a library from the home page.")
                }
            }
            .environment(\.editMode, .constant(.active))
            .navigationTitle("Edit home")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") {
                        plex.saveSectionOrder(keys, hidden: hidden)
                        dismiss()
                    }
                }
            }
            .onAppear {
                keys = plex.sortedSections.map(\.key)
                hidden = plex.hiddenSections
            }
        }
    }
}


/// Small search field for the top-right of a screen; widens while you type.
struct CompactSearchField: View {
    @Binding var text: String
    var prompt = "Search"
    var autofocus = false
    var close: (() -> Void)? = nil
    @FocusState private var focused: Bool

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(Theme.secondaryText)
            TextField(prompt, text: $text)
                .textFieldStyle(.plain)
                .font(.subheadline)
                .focused($focused)
                .submitLabel(.search)
                .autocorrectionDisabled()
                .textInputAutocapitalization(.never)
            if !text.isEmpty || close != nil {
                Button { text = ""; focused = false; close?() } label: {
                    Image(systemName: "xmark.circle.fill").foregroundStyle(Theme.secondaryText)
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 10)
        .frame(width: focused || !text.isEmpty ? 220 : 150, height: 34)
        .contentShape(Rectangle())
        .onTapGesture { focused = true }
        .onAppear { if autofocus { focused = true } }
        .animation(.spring(duration: 0.3), value: focused)
    }
}
