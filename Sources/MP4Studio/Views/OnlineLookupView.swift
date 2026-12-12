import AppKit
import MP4StudioCore
import SwiftUI

/// Searches TMDB for a movie or show and fills in its details (title, descriptions, cast, rating and so on,
/// or a TV episode's) and/or replaces the artwork with the poster picked.
struct OnlineLookupSheet: View {
    @Environment(AppState.self) private var app
    @Environment(\.dismiss) private var dismiss
    @Binding var fields: MetadataFields
    let current: NSImage?
    /// The file being tagged, used to guess the search when the tags are empty.
    var fileURL: URL?
    @State var applyDetails: Bool
    @State var applyArtwork: Bool

    @State private var type = TMDBClient.MediaType.movie
    @State private var query = ""
    @State private var year = ""
    @State private var seasonText = ""
    @State private var episodeText = ""
    /// Off: only empty fields are filled. On: found values replace what's there.
    @State private var overwrite = false
    @State private var results: [TMDBClient.SearchResult] = []
    @State private var result: TMDBClient.SearchResult?
    @State private var posters: [TMDBClient.Poster] = []
    @State private var poster: TMDBClient.Poster?
    @State private var busy = false
    @State private var error: String?

    var client: TMDBClient { TMDBClient(credential: app.tmdbKey, language: Locale.current.language.languageCode?.identifier ?? "en") }
    var season: Int? { Int(seasonText.trimmingCharacters(in: .whitespaces)) }
    var episode: Int? { Int(episodeText.trimmingCharacters(in: .whitespaces)) }

    var body: some View {
        VStack(spacing: 0) {
            if app.tmdbKey.isEmpty {
                ContentUnavailableView {
                    Label("Add a TMDB API Key", systemImage: "key")
                } description: {
                    Text("Details and artwork come from The Movie Database. Create a free key at themoviedb.org/settings/api, then add it in Settings ▸ General.")
                } actions: {
                    SettingsLink { Text("Open Settings…") }
                }
            } else {
                searchBar.padding(12)
                Divider()
                HSplitView {
                    resultList.frame(minWidth: 220, idealWidth: 250, maxWidth: 320)
                    posterGrid.frame(minWidth: 380)
                }
            }
            Divider()
            footer.padding(12)
        }
        .frame(minWidth: 760, idealWidth: 860, minHeight: 540, idealHeight: 620)
        .onAppear(perform: prefill)
    }

    private var searchBar: some View {
        HStack {
            Picker("", selection: $type) {
                ForEach(TMDBClient.MediaType.allCases) { Text($0.label).tag($0) }
            }
            .pickerStyle(.segmented).labelsHidden().fixedSize()
            TextField("Title", text: $query).onSubmit { Task { await search() } }
            TextField("Year", text: $year).frame(width: 60).onSubmit { Task { await search() } }
            if type == .tv {
                TextField("Season", text: $seasonText).frame(width: 60).onSubmit { Task { await loadPosters() } }
                    .help("Season and episode pick the episode's title, description and crew, and the season's posters")
                TextField("Episode", text: $episodeText).frame(width: 64)
            }
            Button("Search") { Task { await search() } }
                .disabled(query.trimmingCharacters(in: .whitespaces).isEmpty || busy)
        }
    }

    private var resultList: some View {
        List(results, selection: Binding(get: { result?.id }, set: { id in
            result = results.first { $0.id == id }
            Task { await loadPosters() }
        })) { r in
            HStack(alignment: .top, spacing: 8) {
                AsyncImage(url: r.posterPath.map { TMDBClient.imageURL($0, size: "w92") }) { $0.resizable().scaledToFit() }
                    placeholder: { Color.secondary.opacity(0.15) }
                    .frame(width: 36, height: 54).clipShape(RoundedRectangle(cornerRadius: 3))
                VStack(alignment: .leading, spacing: 2) {
                    Text(r.title).lineLimit(2)
                    if let y = r.year { Text(y).font(.caption).foregroundStyle(.secondary) }
                }
            }
            .tag(r.id)
            .help(r.overview)
        }
        .overlay {
            if results.isEmpty && !busy { Text("No results").foregroundStyle(.secondary) }
        }
    }

    private var posterGrid: some View {
        ScrollView {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 120), spacing: 12)], spacing: 12) {
                ForEach(posters) { p in
                    Button { poster = p } label: {
                        VStack(spacing: 3) {
                            AsyncImage(url: TMDBClient.imageURL(p.filePath)) { $0.resizable().scaledToFit() }
                                placeholder: { Color.secondary.opacity(0.15).aspectRatio(2 / 3, contentMode: .fit) }
                                .clipShape(RoundedRectangle(cornerRadius: 4))
                                .overlay(RoundedRectangle(cornerRadius: 4).strokeBorder(Color.accentColor, lineWidth: poster == p ? 3 : 0))
                            Text([p.group, "\(p.width)×\(p.height)", p.language?.uppercased()].compactMap { $0 }.joined(separator: " · "))
                                .font(.caption2).foregroundStyle(.secondary)
                        }
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(12)
        }
        .overlay {
            if busy { ProgressView() }
            else if result != nil && posters.isEmpty { Text("No posters").foregroundStyle(.secondary) }
            else if result == nil { Text("Choose a title to see its posters").foregroundStyle(.secondary) }
        }
    }

    private var footer: some View {
        HStack(spacing: 12) {
            thumbnail(current.map { Image(nsImage: $0) }, label: "Current")
            Image(systemName: "arrow.right").foregroundStyle(.secondary)
            thumbnail(nil, url: poster.map { TMDBClient.imageURL($0.filePath) }, label: "New")
            if let error {
                Label(error, systemImage: "exclamationmark.triangle.fill").symbolRenderingMode(.multicolor).font(.callout)
            }
            Spacer()
            VStack(alignment: .leading, spacing: 2) {
                Toggle("Details", isOn: $applyDetails)
                    .help("Title, year, genre, descriptions, rating, cast and crew, and TV show and episode info")
                Toggle("Artwork", isOn: $applyArtwork)
            }
            Toggle("Replace existing values", isOn: $overwrite)
                .help("When off, only empty fields are filled in. Title, year, show, season and episode always come from TMDB.")
                .disabled(!applyDetails)
            Button("Cancel", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
            Button("Apply") { Task { await apply() } }
                .keyboardShortcut(.defaultAction)
                .buttonStyle(.borderedProminent)
                .disabled(busy || result == nil || !(applyDetails || applyArtwork) || (applyArtwork && !applyDetails && poster == nil))
        }
    }

    private func thumbnail(_ image: Image?, url: URL? = nil, label: String) -> some View {
        VStack(spacing: 2) {
            Group {
                if let image { image.resizable().scaledToFit() }
                else if let url { AsyncImage(url: url) { $0.resizable().scaledToFit() } placeholder: { ProgressView() } }
                else { Image(systemName: "photo").foregroundStyle(.tertiary) }
            }
            .frame(width: 40, height: 60)
            Text(label).font(.caption2).foregroundStyle(.secondary)
        }
    }

    /// Starts from the file's tags: the show name for TV, otherwise the title and year.
    /// When the tags don't name anything, the file name is used ("Show.S01E02.mkv", "Movie (2019).mp4").
    private func prefill() {
        let guess = fileURL.map { FileNameGuess(fileName: $0.lastPathComponent) }
        let untagged = fields.title.isEmpty && fields.tvShow.isEmpty
        if fields.kind == .tvShow || (untagged && guess?.isTV == true) {
            type = .tv
            query = !fields.tvShow.isEmpty ? fields.tvShow : untagged ? guess?.title ?? "" : fields.title
            seasonText = fields.tvSeason.isEmpty ? guess?.season.map(String.init) ?? "" : fields.tvSeason
            episodeText = fields.tvEpisodeNumber.isEmpty ? guess?.episode.map(String.init) ?? "" : fields.tvEpisodeNumber
        } else {
            query = untagged ? guess?.title ?? "" : fields.title
            let y = fields.year.prefix(4)
            year = y.count == 4 && y.allSatisfy(\.isNumber) ? String(y) : untagged ? guess?.year ?? "" : ""
        }
        if !app.tmdbKey.isEmpty && !query.isEmpty { Task { await search() } }
    }

    private func search() async {
        let q = query.trimmingCharacters(in: .whitespaces)
        guard !q.isEmpty else { return }
        busy = true
        error = nil
        defer { busy = false }
        do {
            results = try await client.search(q, type: type, year: year.trimmingCharacters(in: .whitespaces))
            result = results.first
            posters = []
            poster = nil
            if result != nil { await loadPosters() }
        } catch {
            self.error = error.localizedDescription
        }
    }

    private func loadPosters() async {
        guard let result else { return }
        busy = true
        error = nil
        defer { busy = false }
        do {
            let found = try await client.posters(for: result, season: result.type == .tv ? season : nil)
            guard self.result == result else { return }
            posters = found
            poster = found.first
        } catch {
            self.error = error.localizedDescription
        }
    }

    private func apply() async {
        guard let result else { return }
        busy = true
        error = nil
        defer { busy = false }
        do {
            // Fetch everything before changing the form, so a failure leaves it untouched.
            var updated = fields
            if applyDetails {
                let tv = result.type == .tv
                let found = try await client.details(for: result, season: tv ? season : nil, episode: tv ? episode : nil)
                updated.fill(from: found, overwrite: overwrite)
            }
            if applyArtwork, let poster {
                updated.artworkPath = try await client.download(poster, to: app.temporaryDirectory).path
                updated.removeArtwork = false
            }
            fields = updated
            dismiss()
        } catch {
            self.error = error.localizedDescription
        }
    }
}
