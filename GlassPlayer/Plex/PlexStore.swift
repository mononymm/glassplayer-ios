import Foundation
import SwiftUI

/// App-wide Plex state: sign-in, chosen server, home rows.
@MainActor
final class PlexStore: ObservableObject {
    let api = PlexAPI()

    @Published var token: String? = Keychain.get("plexToken")
    @Published var server: PlexServer? = {
        guard let d = UserDefaults.standard.data(forKey: "plexServer") else { return nil }
        return try? JSONDecoder().decode(PlexServer.self, from: d)
    }()
    @Published var resources: [PlexResource] = []

    @Published var pin: PlexPin?
    @Published var signInError: String?

    @Published var continueWatching: [PlexItem] = []
    @Published var sections: [PlexSection] = []
    @Published var recent: [String: [PlexItem]] = [:]
    @Published var loading = false
    @Published var homeError: String?
    /// Show/movie metadata fetched for logos and backdrops (keyed by ratingKey).
    @Published var shows: [String: PlexItem] = [:]

    private var pinTask: Task<Void, Never>?

    // MARK: home row order (Edit home)

    @Published var sectionOrder: [String] = UserDefaults.standard.stringArray(forKey: "homeOrder") ?? []
    @Published var hiddenSections: Set<String> = Set(UserDefaults.standard.stringArray(forKey: "homeHidden") ?? [])

    /// Libraries in the user's order, hidden ones left out.
    var orderedSections: [PlexSection] {
        sortedSections.filter { !hiddenSections.contains($0.key) }
    }

    /// All libraries in the user's order (for the editor).
    var sortedSections: [PlexSection] {
        sections.sorted { a, b in
            let ia = sectionOrder.firstIndex(of: a.key) ?? 1000 + (Int(a.key) ?? 0)
            let ib = sectionOrder.firstIndex(of: b.key) ?? 1000 + (Int(b.key) ?? 0)
            return ia < ib
        }
    }

    func saveSectionOrder(_ keys: [String], hidden: Set<String>) {
        sectionOrder = keys
        hiddenSections = hidden
        UserDefaults.standard.set(keys, forKey: "homeOrder")
        UserDefaults.standard.set(Array(hidden), forKey: "homeHidden")
    }

    var signedIn: Bool { token != nil }

    // MARK: sign-in

    func beginSignIn() {
        signInError = nil
        pinTask?.cancel()
        pinTask = Task {
            do {
                let p = try await api.createPin()
                self.pin = p
                // Poll for ~10 minutes.
                for _ in 0..<300 {
                    try await Task.sleep(nanoseconds: 2_000_000_000)
                    if Task.isCancelled { return }
                    let check = try await api.checkPin(p.id)
                    if let t = check.authToken, !t.isEmpty {
                        self.finishSignIn(token: t)
                        return
                    }
                }
                self.pin = nil
                self.signInError = "The code expired. Try again."
            } catch is CancellationError {
            } catch {
                self.signInError = error.localizedDescription
            }
        }
    }

    func cancelSignIn() {
        pinTask?.cancel()
        pin = nil
    }

    private func finishSignIn(token: String) {
        Keychain.set(token, for: "plexToken")
        self.token = token
        self.pin = nil
        Task { await self.pickServer() }
    }

    func signOut() {
        Keychain.set(nil, for: "plexToken")
        UserDefaults.standard.removeObject(forKey: "plexServer")
        token = nil
        server = nil
        resources = []
        continueWatching = []
        sections = []
        recent = [:]
    }

    // MARK: server

    func pickServer(_ preferred: PlexResource? = nil) async {
        guard let token else { return }
        homeError = nil
        do {
            if resources.isEmpty || preferred == nil {
                resources = try await api.servers(token: token)
            }
            let choice = preferred
                ?? resources.first(where: { $0.clientIdentifier == server?.id })
                ?? resources.first(where: { $0.owned })
                ?? resources.first
            guard let choice else { throw PlexError.noServer }
            let s = try await api.connect(choice, accountToken: token)
            setServer(s)
            await refreshHome()
        } catch {
            homeError = error.localizedDescription
        }
    }

    private func setServer(_ s: PlexServer) {
        server = s
        if let d = try? JSONEncoder().encode(s) { UserDefaults.standard.set(d, forKey: "plexServer") }
    }

    // MARK: home

    func refreshHome(retry: Bool = true) async {
        guard let server else {
            if signedIn { await pickServer() }
            return
        }
        loading = true
        defer { loading = false }
        do {
            async let cw = api.continueWatching(server)
            async let secs = api.sections(server)
            let (c, s) = try await (cw, secs)
            continueWatching = await mergeStarted(into: c, sections: s, server: server)
            sections = s
            homeError = nil
            var rec: [String: [PlexItem]] = [:]
            for sec in s {
                rec[sec.key] = (try? await api.recentlyAddedTitles(server, section: sec)) ?? []
            }
            recent = rec
        } catch {
            // The saved address may have changed (e.g. away from home): reconnect once.
            homeError = error.localizedDescription
            var res = resources.first(where: { $0.clientIdentifier == server.id })
            if res == nil, let token {
                let list = (try? await api.servers(token: token)) ?? []
                res = list.first(where: { $0.clientIdentifier == server.id })
            }
            if retry, let res, let s = try? await api.connect(res, accountToken: token ?? "") {
                setServer(s)
                homeError = nil
                await refreshHome(retry: false)
            }
        }
    }

    // MARK: search (local, over every library's titles)

    @Published var titles: [String: [PlexItem]] = [:]     // section key → all shows / movies
    private var titlesLoading = false

    func loadTitles(force: Bool = false) async {
        guard let server, !titlesLoading, force || titles.isEmpty else { return }
        titlesLoading = true
        defer { titlesLoading = false }
        var out: [String: [PlexItem]] = [:]
        await withTaskGroup(of: (String, [PlexItem]).self) { group in
            for sec in sections {
                group.addTask { (sec.key, (try? await self.api.all(server, section: sec.key)) ?? []) }
            }
            for await (k, list) in group { out[k] = list }
        }
        titles = out
    }

    /// Titles matching the text (ignoring case and accents); names that start with it come first.
    func search(_ text: String, in sectionKey: String? = nil) -> [PlexItem] {
        let q = text.trimmingCharacters(in: .whitespaces)
        guard !q.isEmpty else { return [] }
        let raw = sectionKey.map { titles[$0] ?? [] } ?? sections.flatMap { titles[$0.key] ?? [] }
        // one entry per title: the same show can come back twice (listed in two libraries, or
        // returned twice by the server); keep the first of each id and of each name + year
        var seenIDs = Set<String>(), seenNames = Set<String>()
        let pool = raw.filter { it in
            let name = it.title.lowercased() + "|" + String(it.year ?? 0) + "|" + (it.type ?? "")
            guard !seenIDs.contains(it.ratingKey), !seenNames.contains(name) else { return false }
            seenIDs.insert(it.ratingKey); seenNames.insert(name)
            return true
        }
        let opts: String.CompareOptions = [.caseInsensitive, .diacriticInsensitive]
        return pool.filter { $0.title.range(of: q, options: opts) != nil }
            .sorted { a, b in
                let pa = a.title.range(of: q, options: opts.union(.anchored)) != nil
                let pb = b.title.range(of: q, options: opts.union(.anchored)) != nil
                if pa != pb { return pa }
                return a.title.localizedStandardCompare(b.title) == .orderedAscending
            }
    }

    /// Full metadata (with title logo) for the show an item belongs to, fetched once.
    func show(for item: PlexItem) async -> PlexItem? {
        let key = item.showKey
        if let s = shows[key] { return s }
        guard let server, let s = try? await api.metadata(server, key) else { return nil }
        shows[key] = s
        return s
    }

    func logoURL(for item: PlexItem) -> URL? {
        let show = shows[item.showKey] ?? item
        return imageURL(show.logoPath, width: 500, height: 200)
    }

    /// Adds things you started but didn't finish (even if rewound to the start) to Plex's Continue
    /// Watching list. One entry per show, newest first; finished items stay out.
    private func mergeStarted(into hub: [PlexItem], sections: [PlexSection], server: PlexServer) async -> [PlexItem] {
        let cutoff = Int(Date().timeIntervalSince1970) - 60 * 60 * 24 * 60   // last 60 days
        var extra: [PlexItem] = []
        await withTaskGroup(of: [PlexItem].self) { group in
            for sec in sections {
                group.addTask { (try? await self.api.recentlyViewed(server, section: sec)) ?? [] }
            }
            for await list in group { extra += list }
        }
        // Plex's "up next" entries have never been played, so give each hub entry the time of the one
        // before it; that keeps Plex's order while letting newer extras slot in between.
        var when: [String: Int] = [:]
        var byShow: [String: PlexItem] = [:]
        var last = Int(Date().timeIntervalSince1970)
        for it in hub {
            last = it.lastViewedAt ?? last
            if byShow[it.showKey] == nil { byShow[it.showKey] = it; when[it.showKey] = last }
        }
        for it in extra where (it.lastViewedAt ?? 0) > cutoff && !it.watched {
            let t = it.lastViewedAt ?? 0
            if let cur = when[it.showKey], cur >= t { continue }   // Plex's entry for this show is newer
            byShow[it.showKey] = it
            when[it.showKey] = t
        }
        return byShow.values.sorted { (when[$0.showKey] ?? 0) > (when[$1.showKey] ?? 0) }.prefix(30).map { $0 }
    }

    func imageURL(_ path: String?, width: Int, height: Int) -> URL? {
        guard let server else { return nil }
        let scale = 2
        return api.imageURL(server, path, width: width * scale, height: height * scale)
    }
    // MARK: playback

    /// Builds what the player needs: full metadata (for the file part) and the Plex resume point.
    func playRequest(for item: PlexItem, fromStart: Bool = false) async -> PlayRequest? {
        guard let server else { return nil }
        let full = (try? await api.metadata(server, item.ratingKey)) ?? item
        guard let part = full.partKey, let url = api.streamURL(server, partKey: part) else { return nil }
        var start = 0.0
        if !fromStart, let off = full.viewOffset, off > 0 { start = Double(off) / 1000 }
        return PlayRequest(url: url, title: full.displayTitle, subtitle: full.displaySubtitle,
                           start: start, plexItem: full, server: server)
    }

    // MARK: watched / unwatched

    /// A watched mark the screen shows before Plex has answered. `seq` orders marks, so the latest
    /// one wins when a show and one of its episodes are both marked.
    private struct PendingMark { let watched: Bool; let seq: Int }
    @Published private var pendingMarks: [String: PendingMark] = [:]
    private var markSeq = 0
    private var markQueue: Task<Void, Never>?

    private func pendingMark(for item: PlexItem) -> PendingMark? {
        [item.ratingKey, item.parentRatingKey, item.grandparentRatingKey]
            .compactMap { $0.flatMap { pendingMarks[$0] } }
            .max { $0.seq < $1.seq }
    }

    /// Watched as the screen should show it: a pending mark, else what Plex last said.
    func isWatched(_ item: PlexItem) -> Bool { pendingMark(for: item)?.watched ?? item.watched }

    /// Progress as the screen should show it (marking either way clears it, as Plex does).
    func progress(_ item: PlexItem) -> Double? { pendingMark(for: item) == nil ? item.progress : nil }

    /// Marks an item, or a whole season or show, watched or unwatched. The screen changes at once;
    /// Plex is told in the background, one mark at a time in the order asked. If Plex refuses, the
    /// mark is taken back off the screen. `reload` refreshes the page that asked, once Plex has it.
    func setWatched(ratingKey: String, _ watched: Bool, reload: @escaping () async -> Void = {}) {
        guard let server else { return }
        markSeq += 1
        let seq = markSeq
        pendingMarks[ratingKey] = PendingMark(watched: watched, seq: seq)
        let previous = markQueue
        markQueue = Task { @MainActor in
            await previous?.value
            let ok = await (watched ? api.scrobble(server, ratingKey: ratingKey)
                                    : api.unscrobble(server, ratingKey: ratingKey))
            if ok {
                // Keep showing the mark until the pages have Plex's new state, so nothing flickers back.
                await reload()
                refreshHomeSoon()
                await homeRefresh?.value
            }
            if pendingMarks[ratingKey]?.seq == seq { pendingMarks[ratingKey] = nil }
        }
    }

    private var homeRefresh: Task<Void, Never>?
    private var homeRefreshAgain = false

    /// One Home refresh at a time; asks made while one runs fold into a single follow-up.
    func refreshHomeSoon() {
        if homeRefresh != nil { homeRefreshAgain = true; return }
        homeRefresh = Task { @MainActor in
            repeat {
                homeRefreshAgain = false
                await refreshHome()
            } while homeRefreshAgain
            homeRefresh = nil
        }
    }

    func removeFromContinueWatching(_ item: PlexItem) async {
        guard let server else { return }
        continueWatching.removeAll { $0.ratingKey == item.ratingKey }
        await api.removeFromContinueWatching(server, ratingKey: item.ratingKey)
        refreshHomeSoon()
    }

    /// Moves a library one place up or down in the user's order.
    func moveSection(_ key: String, by delta: Int) {
        var keys = sortedSections.map(\.key)
        guard let i = keys.firstIndex(of: key) else { return }
        let j = i + delta
        guard j >= 0, j < keys.count else { return }
        keys.swapAt(i, j)
        saveSectionOrder(keys, hidden: hiddenSections)
    }

    func toggleHidden(_ key: String) {
        var h = hiddenSections
        if h.contains(key) { h.remove(key) } else { h.insert(key) }
        saveSectionOrder(sortedSections.map(\.key), hidden: h)
    }
}
