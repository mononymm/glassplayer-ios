import SwiftUI

/// Navigation shared by every page: the side bar, the stack of pages, and starting playback.
@MainActor
final class Nav: ObservableObject {
    @Published var path = NavigationPath()
    @Published var railOpen = false
    @Published var searching = false
    @Published var settings = false
    @Published var importing = false
    @Published var starting: String?
    /// The library page on top, for the side bar's highlight ("" = Home).
    @Published var current = ""
    var play: (PlayRequest) -> Void = { _ in }
    weak var plex: PlexStore?

    func goHome() {
        path = NavigationPath()
        current = ""
    }

    func open(_ section: PlexSection) {
        var p = NavigationPath()
        p.append(Route.section(section))
        path = p
        current = section.key
    }

    func openShow(_ key: String) {
        Task {
            guard let plex, let s = plex.server, let show = try? await plex.api.metadata(s, key) else { return }
            path.append(Route.show(show))
        }
    }

    func openSeason(show key: String, season: String) {
        Task {
            guard let plex, let s = plex.server, let show = try? await plex.api.metadata(s, key) else { return }
            path.append(Route.season(show, season))
        }
    }

    func start(_ item: PlexItem, fromStart: Bool = false) {
        guard let plex else { return }
        starting = item.ratingKey
        Task {
            defer { starting = nil }
            if let req = await plex.playRequest(for: item, fromStart: fromStart) { play(req) }
        }
    }
}

// MARK: - buttons

/// The Glass logo, placed by its visual centre (the play shape is heavier on its left), so it sits
/// evenly inside a round button.
struct GlassLogo: View {
    var height: CGFloat
    var body: some View {
        // logo.png is 256 x 260 with the drawing in x 12...249, y 13...260; the optical centre is
        // about (118, 136.5), so nudge it right and up by that much from the frame centre.
        let s = height / 247
        Image("GlassLogo")
            .resizable()
            .interpolation(.high)
            .frame(width: 256 * s, height: 260 * s)
            .offset(x: (128 - 117.9) * s, y: (130 - 136.5) * s)
            .accessibilityHidden(true)
    }
}

/// Round button with the logo: opens the side bar.
struct LogoButton: View {
    @EnvironmentObject var nav: Nav
    var body: some View {
        Button { withAnimation(.spring(duration: 0.32)) { nav.railOpen = true } } label: {
            GlassLogo(height: 19)
                .frame(width: 38, height: 38)
                .background(Circle().fill(.white.opacity(0.08)))
                .overlay(Circle().strokeBorder(.white.opacity(0.14), lineWidth: 1))
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Libraries")
    }
}

struct RoundIconButton: View {
    let systemImage: String
    var label = ""
    let action: () -> Void
    var body: some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(.white.opacity(0.8))
                .frame(width: 38, height: 38)
                .background(Circle().fill(.white.opacity(0.08)))
                .overlay(Circle().strokeBorder(.white.opacity(0.14), lineWidth: 1))
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
    }
}

/// Outlined pill like the TV's header pills.
struct PillLabel: View {
    let text: String
    var chevron = false
    var body: some View {
        HStack(spacing: 6) {
            Text(text).font(.subheadline.weight(.medium))
            if chevron { Image(systemName: "chevron.down").font(.caption2.weight(.bold)) }
        }
        .foregroundStyle(.white.opacity(0.8))
        .padding(.horizontal, 14)
        .frame(height: 32)
        .background(Capsule().fill(.white.opacity(0.04)))
        .overlay(Capsule().strokeBorder(.white.opacity(0.16), lineWidth: 1))
    }
}

// MARK: - side bar

struct SideBar: View {
    @EnvironmentObject var plex: PlexStore
    @EnvironmentObject var nav: Nav
    private let width: CGFloat = 300

    var body: some View {
        ZStack(alignment: .leading) {
            if nav.railOpen {
                Color.black.opacity(0.55)
                    .ignoresSafeArea()
                    .onTapGesture { close() }
                    .transition(.opacity)
                panel
                    .transition(.move(edge: .leading))
            }
        }
        .animation(.spring(duration: 0.32), value: nav.railOpen)
    }

    private var panel: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 10) {
                GlassLogo(height: 19)
                    .frame(width: 38, height: 38)
                    .background(Circle().fill(.white.opacity(0.08)))
                    .overlay(Circle().strokeBorder(.white.opacity(0.14), lineWidth: 1))
                Text("Glass").font(.headline)
                Text(version).font(.caption).foregroundStyle(Theme.secondaryText)
            }
            .padding(.top, 8)
            .padding(.bottom, 22)

            HStack(spacing: 8) {
                Button { close(); nav.settings = true } label: {
                    Image(systemName: "gearshape")
                        .font(.system(size: 17, weight: .semibold))
                        .frame(width: 40, height: 40)
                        .background(Circle().fill(.white.opacity(0.08)))
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Settings")
                Button { close(); nav.goHome(); nav.searching = true } label: {
                    HStack(spacing: 10) {
                        Image(systemName: "magnifyingglass").font(.system(size: 15, weight: .semibold))
                        Text("Search").font(.body.weight(.medium))
                        Spacer()
                    }
                    .padding(.horizontal, 16)
                    .frame(height: 40)
                    .background(Capsule().fill(.white.opacity(0.08)))
                    .overlay(Capsule().strokeBorder(.white.opacity(0.14), lineWidth: 1))
                }
                .buttonStyle(.plain)
            }
            .foregroundStyle(.white.opacity(0.8))

            Rectangle().fill(.white.opacity(0.12)).frame(height: 1)
                .padding(.horizontal, 14).padding(.vertical, 16)

            ScrollView(showsIndicators: false) {
                VStack(spacing: 4) {
                    row("Home", icon: "house", on: nav.current == "") { nav.goHome() }
                    ForEach(plex.sortedSections) { sec in
                        row(sec.title, icon: sec.type == "movie" ? "film" : "tv", on: nav.current == sec.key,
                            dim: plex.hiddenSections.contains(sec.key)) { nav.open(sec) }
                            .contextMenu {
                                Button { plex.moveSection(sec.key, by: -1) } label: { Label("Move up", systemImage: "arrow.up") }
                                Button { plex.moveSection(sec.key, by: 1) } label: { Label("Move down", systemImage: "arrow.down") }
                                Button { plex.toggleHidden(sec.key) } label: {
                                    plex.hiddenSections.contains(sec.key)
                                        ? Label("Show on Home", systemImage: "eye")
                                        : Label("Hide from Home", systemImage: "eye.slash")
                                }
                            }
                    }
                    row("Open a file", icon: "folder", on: false) { nav.importing = true }
                }
            }

            Text("Hold a library to move it or hide it from Home")
                .font(.caption2)
                .foregroundStyle(.white.opacity(0.45))
                .padding(.top, 8)
        }
        .padding(.horizontal, 12)
        .padding(.bottom, 8)
        .frame(width: width, alignment: .leading)
        .frame(maxHeight: .infinity, alignment: .top)
        .background(Color(white: 0.045).ignoresSafeArea())
        .gesture(DragGesture().onEnded { if $0.translation.width < -60 { close() } })
    }

    private func row(_ title: String, icon: String, on: Bool, dim: Bool = false, action: @escaping () -> Void) -> some View {
        Button { close(); action() } label: {
            HStack(spacing: 14) {
                Image(systemName: icon).font(.system(size: 17, weight: .medium)).frame(width: 26)
                Text(title).font(.body.weight(.medium)).lineLimit(1)
                Spacer()
            }
            .foregroundStyle(on ? .white : .white.opacity(dim ? 0.45 : 0.78))
            .padding(.horizontal, 12)
            .frame(height: 44)
            .background(Capsule().fill(.white.opacity(on ? 0.16 : 0)))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private var version: String {
        "v" + (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "")
    }

    private func close() { withAnimation(.spring(duration: 0.32)) { nav.railOpen = false } }
}

// MARK: - hold menu

/// What holding (or right-clicking) a title offers: play, watched / unwatched at every level,
/// go to its season or show, and remove it from Continue watching.
struct ItemMenu: View {
    @EnvironmentObject var plex: PlexStore
    @EnvironmentObject var nav: Nav
    let item: PlexItem
    var changed: () async -> Void = {}

    var body: some View {
        switch item.type {
        case "episode": episode
        case "show": show
        case "season": season
        default: movie
        }
    }

    @ViewBuilder private var playButtons: some View {
        Button { nav.start(item) } label: {
            Label(plex.progress(item) != nil ? "Resume" : "Play", systemImage: "play.fill")
        }
        if plex.progress(item) != nil {
            Button { nav.start(item, fromStart: true) } label: { Label("Play from the start", systemImage: "arrow.counterclockwise") }
        }
    }

    @ViewBuilder private var movie: some View {
        playButtons
        Divider()
        mark(item.ratingKey, !watched, watched ? "Mark as unwatched" : "Mark as watched")
        removeButton
    }

    @ViewBuilder private var episode: some View {
        playButtons
        Divider()
        mark(item.ratingKey, !watched, watched ? "Mark episode as unwatched" : "Mark episode as watched")
        if let season = item.parentRatingKey {
            mark(season, true, "Mark \(seasonName) as watched")
        }
        if let show = item.grandparentRatingKey {
            mark(show, true, "Mark show as watched")
        }
        Divider()
        if let show = item.grandparentRatingKey, let season = item.parentRatingKey {
            Button { nav.openSeason(show: show, season: season) } label: { Label("Go to \(seasonName)", systemImage: "square.stack") }
        }
        if let show = item.grandparentRatingKey {
            Button { nav.openShow(show) } label: { Label("Go to show", systemImage: "tv") }
        }
        removeButton
    }

    @ViewBuilder private var show: some View {
        mark(item.ratingKey, true, "Mark show as watched")
        mark(item.ratingKey, false, "Mark show as unwatched")
    }

    @ViewBuilder private var season: some View {
        mark(item.ratingKey, true, "Mark \(item.title.lowercased()) as watched")
        mark(item.ratingKey, false, "Mark \(item.title.lowercased()) as unwatched")
        if let show = item.parentRatingKey {
            Divider()
            Button { nav.openShow(show) } label: { Label("Go to show", systemImage: "tv") }
        }
    }

    @ViewBuilder private var removeButton: some View {
        if plex.continueWatching.contains(where: { $0.ratingKey == item.ratingKey }) {
            Divider()
            Button(role: .destructive) {
                Task { await plex.removeFromContinueWatching(item); await changed() }
            } label: { Label("Remove from Continue watching", systemImage: "xmark.circle") }
        }
    }

    private var watched: Bool { plex.isWatched(item) }

    private var seasonName: String {
        if let n = item.parentIndex { return n == 0 ? "Specials" : "season \(n)" }
        return item.parentTitle?.lowercased() ?? "season"
    }

    private func mark(_ key: String, _ watched: Bool, _ title: String) -> some View {
        Button {
            plex.setWatched(ratingKey: key, watched, reload: changed)
        } label: {
            Label(title, systemImage: watched ? "checkmark.circle" : "circle.dashed")
        }
    }
}

// MARK: - A-Z index

/// Letters down the right edge; touch or drag to jump, like the TV's A-Z bar.
struct AZIndex: View {
    let available: Set<String>
    let jump: (String) -> Void
    @State private var active: String?
    static let letters = ["#"] + (65...90).map { String(UnicodeScalar($0)!) }

    var body: some View {
        GeometryReader { g in
            let step = g.size.height / CGFloat(Self.letters.count)
            ZStack(alignment: .top) {
                VStack(spacing: 0) {
                    ForEach(Self.letters, id: \.self) { l in
                        Text(l)
                            .font(.system(size: 10, weight: l == active ? .bold : .medium))
                            .foregroundStyle(l == active ? .black : .white.opacity(available.contains(l) ? 0.6 : 0.22))
                            .frame(width: 20, height: step)
                            .background {
                                if l == active { Capsule().fill(.white.opacity(0.95)).frame(width: 18, height: max(step, 20)) }
                            }
                    }
                }
            }
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0)
                .onChanged { v in
                    let i = max(0, min(Self.letters.count - 1, Int(v.location.y / step)))
                    let l = Self.letters[i]
                    if l != active {
                        active = l
                        UISelectionFeedbackGenerator().selectionChanged()
                        jump(l)
                    }
                }
                .onEnded { _ in withAnimation(.easeOut(duration: 0.3).delay(0.6)) { active = nil } })
        }
        .frame(width: 22)
    }

    static func letter(for title: String) -> String {
        guard let c = title.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: nil).first,
              c.isLetter, c.isASCII else { return "#" }
        return String(c).uppercased()
    }
}
