import Foundation

/// Searches The Movie Database (themoviedb.org) for movies and TV shows and their posters.
public struct TMDBClient: Sendable {
    public enum MediaType: String, Sendable, CaseIterable, Identifiable {
        case movie, tv
        public var id: String { rawValue }
        public var label: String { self == .movie ? "Movie" : "TV Show" }
    }

    public struct SearchResult: Identifiable, Hashable, Sendable {
        public let id: Int
        public let type: MediaType
        public let title: String
        public let year: String?
        public let overview: String
        public let posterPath: String?
    }

    public struct Poster: Identifiable, Hashable, Sendable {
        public var id: String { filePath }
        public let filePath: String
        public let width: Int
        public let height: Int
        public let language: String?
        public let votes: Double
        /// "Season 2" for season posters, nil for the show or movie.
        public var group: String?
    }

    /// A v4 read access token (Bearer) or a v3 API key.
    public let credential: String
    public let language: String

    public init(credential: String, language: String = "en") {
        self.credential = credential.trimmingCharacters(in: .whitespacesAndNewlines)
        self.language = language
    }

    public static func imageURL(_ path: String, size: String = "w342") -> URL {
        URL(string: "https://image.tmdb.org/t/p/\(size)\(path)")!
    }

    public func search(_ query: String, type: MediaType, year: String? = nil) async throws -> [SearchResult] {
        var items = [URLQueryItem(name: "query", value: query), URLQueryItem(name: "include_adult", value: "false")]
        if let year, !year.isEmpty {
            items.append(URLQueryItem(name: type == .movie ? "year" : "first_air_date_year", value: year))
        }
        return try Self.parseSearch(try await get("search/\(type.rawValue)", items), type: type)
    }

    /// Posters for a movie or show. For a show with a season, the season's posters come first.
    public func posters(for result: SearchResult, season: Int? = nil) async throws -> [Poster] {
        let languages = [URLQueryItem(name: "include_image_language", value: "\(language),null")]
        var posters: [Poster] = []
        if result.type == .tv, let season {
            // Not every show has season posters; fall back to the show's own.
            if let data = try? await get("tv/\(result.id)/season/\(season)/images", languages) {
                posters += try Self.parsePosters(data, preferring: language).map { var p = $0; p.group = "Season \(season)"; return p }
            }
        }
        posters += try Self.parsePosters(try await get("\(result.type.rawValue)/\(result.id)/images", languages), preferring: language)
        return posters
    }

    /// Saves the full-size poster into `folder` and returns its path.
    public func download(_ poster: Poster, to folder: URL) async throws -> URL {
        let (data, response) = try await URLSession.shared.data(from: Self.imageURL(poster.filePath, size: "original"))
        try Self.check(response, data)
        let ext = (poster.filePath as NSString).pathExtension.lowercased()
        let url = folder.appendingPathComponent("tmdb-\(UUID().uuidString).\(ext.isEmpty ? "jpg" : ext)")
        try data.write(to: url)
        return url
    }

    func get(_ path: String, _ items: [URLQueryItem]) async throws -> Data {
        var components = URLComponents(string: "https://api.themoviedb.org/3/\(path)")!
        var query = items + [URLQueryItem(name: "language", value: language)]
        // v4 read access tokens are JWTs; anything else is treated as a v3 API key.
        let isToken = credential.hasPrefix("eyJ")
        if !isToken { query.append(URLQueryItem(name: "api_key", value: credential)) }
        components.queryItems = query
        var request = URLRequest(url: components.url!)
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if isToken { request.setValue("Bearer \(credential)", forHTTPHeaderField: "Authorization") }
        let (data, response) = try await URLSession.shared.data(for: request)
        try Self.check(response, data)
        return data
    }

    static func check(_ response: URLResponse, _ data: Data) throws {
        guard let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) else { return }
        if http.statusCode == 401 { throw ToolError.invalid("TMDB rejected the API key. Check it in Settings ▸ General.") }
        let message = (try? JSONDecoder().decode(ErrorBody.self, from: data))?.status_message ?? "HTTP \(http.statusCode)"
        throw ToolError.invalid("TMDB request failed: \(message)")
    }

    private struct ErrorBody: Decodable { let status_message: String? }

    static func parseSearch(_ data: Data, type: MediaType) throws -> [SearchResult] {
        struct Body: Decodable {
            struct Item: Decodable {
                let id: Int
                let title: String?
                let name: String?
                let release_date: String?
                let first_air_date: String?
                let overview: String?
                let poster_path: String?
            }
            let results: [Item]
        }
        return try JSONDecoder().decode(Body.self, from: data).results.map { item in
            let date = item.release_date ?? item.first_air_date ?? ""
            return SearchResult(id: item.id, type: type, title: item.title ?? item.name ?? "Untitled",
                                year: date.count >= 4 ? String(date.prefix(4)) : nil,
                                overview: item.overview ?? "", posterPath: item.poster_path)
        }
    }

    /// Posters in the preferred language first, then ones without text, each by vote average.
    static func parsePosters(_ data: Data, preferring language: String) throws -> [Poster] {
        struct Body: Decodable {
            struct Item: Decodable {
                let file_path: String
                let width: Int
                let height: Int
                let iso_639_1: String?
                let vote_average: Double?
            }
            let posters: [Item]?
        }
        let posters = (try JSONDecoder().decode(Body.self, from: data).posters ?? []).map {
            Poster(filePath: $0.file_path, width: $0.width, height: $0.height, language: $0.iso_639_1, votes: $0.vote_average ?? 0)
        }
        func rank(_ p: Poster) -> Int { p.language == language ? 0 : p.language == nil ? 1 : 2 }
        return posters.sorted { (rank($0), -$0.votes) < (rank($1), -$1.votes) }
    }
}

// MARK: Details

extension TMDBClient {
    /// Tags for a movie, or for a show and (when season and episode are given) one of its episodes.
    public func details(for result: SearchResult, season: Int? = nil, episode: Int? = nil) async throws -> MetadataFields {
        switch result.type {
        case .movie:
            let data = try await get("movie/\(result.id)", [URLQueryItem(name: "append_to_response", value: "credits,release_dates")])
            return try Self.parseMovie(data)
        case .tv:
            let show = try await get("tv/\(result.id)", [URLQueryItem(name: "append_to_response", value: "credits,content_ratings")])
            var episodeData: Data?
            if let season, let episode {
                episodeData = try await get("tv/\(result.id)/season/\(season)/episode/\(episode)", [])
            }
            return try Self.parseShow(show, episode: episodeData, season: season, episodeNumber: episode)
        }
    }

    fileprivate struct Named: Decodable { let name: String }
    fileprivate struct Credits: Decodable {
        struct Person: Decodable { let name: String; let job: String?; let department: String? }
        let cast: [Person]?
        let crew: [Person]?
    }

    static let castLimit = 10
    static let writingJobs: Set<String> = ["Screenplay", "Writer", "Teleplay", "Story", "Novel", "Author"]

    static func parseMovie(_ data: Data) throws -> MetadataFields {
        struct Body: Decodable {
            struct Releases: Decodable {
                struct Country: Decodable {
                    struct Release: Decodable { let certification: String?; let type: Int? }
                    let iso_3166_1: String
                    let release_dates: [Release]
                }
                let results: [Country]
            }
            let title: String?
            let release_date: String?
            let overview: String?
            let genres: [Named]?
            let credits: Credits?
            let release_dates: Releases?
        }
        let body = try JSONDecoder().decode(Body.self, from: data)
        var f = MetadataFields()
        f.kind = .movie
        f.title = body.title ?? ""
        f.year = String((body.release_date ?? "").prefix(4))
        f.genre = body.genres?.first?.name ?? ""
        f.setDescriptions(body.overview ?? "")
        f.applyCredits(body.credits)
        // Prefer the US theatrical certification (type 3), then any other US one.
        let us = body.release_dates?.results.first { $0.iso_3166_1 == "US" }?.release_dates ?? []
        let certs = us.sorted { ($0.type == 3 ? 0 : 1) < ($1.type == 3 ? 0 : 1) }.compactMap(\.certification).filter { !$0.isEmpty }
        if let cert = certs.first { f.ratingID = rating(system: "mpaa", label: cert)?.id ?? "" }
        return f
    }

    static func parseShow(_ show: Data, episode: Data?, season: Int?, episodeNumber: Int?) throws -> MetadataFields {
        struct Show: Decodable {
            struct Ratings: Decodable {
                struct Rating: Decodable { let iso_3166_1: String; let rating: String }
                let results: [Rating]
            }
            let name: String?
            let first_air_date: String?
            let overview: String?
            let genres: [Named]?
            let networks: [Named]?
            let credits: Credits?
            let content_ratings: Ratings?
        }
        struct Episode: Decodable {
            let name: String?
            let overview: String?
            let air_date: String?
            let season_number: Int?
            let episode_number: Int?
            let crew: [Credits.Person]?
        }
        let s = try JSONDecoder().decode(Show.self, from: show)
        var f = MetadataFields()
        f.kind = .tvShow
        f.tvShow = s.name ?? ""
        f.title = s.name ?? ""
        f.year = String((s.first_air_date ?? "").prefix(4))
        f.genre = s.genres?.first?.name ?? ""
        f.tvNetwork = s.networks?.first?.name ?? ""
        f.setDescriptions(s.overview ?? "")
        f.applyCredits(s.credits)
        if let r = s.content_ratings?.results.first(where: { $0.iso_3166_1 == "US" }) {
            f.ratingID = rating(system: "us-tv", label: r.rating)?.id ?? ""
        }
        if let season { f.tvSeason = String(season) }
        if let episode {
            let e = try JSONDecoder().decode(Episode.self, from: episode)
            if let name = e.name, !name.isEmpty { f.title = name }
            if let overview = e.overview, !overview.isEmpty { f.setDescriptions(overview) }
            if let date = e.air_date, date.count >= 4 { f.year = String(date.prefix(4)) }
            let sn = e.season_number ?? season
            let en = e.episode_number ?? episodeNumber
            if let sn { f.tvSeason = String(sn) }
            if let en { f.tvEpisodeNumber = String(en) }
            if let sn, let en { f.tvEpisodeID = String(format: "S%02dE%02d", sn, en) }
            // The episode's own director and writers, not the show's.
            let crew = Credits(cast: nil, crew: e.crew)
            f.directors = crew.names { $0.job == "Director" }
            f.screenwriters = crew.names { writingJobs.contains($0.job ?? "") }
        }
        return f
    }

    static func rating(system: String, label: String) -> ContentRating? {
        let label = label == "NR" ? "Unrated" : label
        return ContentRating.all.first { $0.system == system && $0.label == label }
    }
}

private extension TMDBClient.Credits {
    func names(limit: Int = .max, _ include: (Person) -> Bool) -> String {
        var seen = Set<String>()
        return (crew ?? []).filter(include).map(\.name).filter { seen.insert($0).inserted }.prefix(limit).joined(separator: ", ")
    }
}

extension MetadataFields {
    fileprivate mutating func applyCredits(_ credits: TMDBClient.Credits?) {
        guard let credits else { return }
        cast = (credits.cast ?? []).prefix(TMDBClient.castLimit).map(\.name).joined(separator: ", ")
        directors = credits.names { $0.job == "Director" }
        screenwriters = credits.names { TMDBClient.writingJobs.contains($0.job ?? "") }
        producers = credits.names(limit: 5) { $0.job == "Producer" }
    }

    /// The long description is the full overview; the short one is cut to 255 characters at a word.
    mutating func setDescriptions(_ overview: String) {
        let text = overview.trimmingCharacters(in: .whitespacesAndNewlines)
        longDescription = text
        guard text.count > 255 else { shortDescription = text; return }
        var cut = String(text.prefix(254))
        if let space = cut.lastIndex(of: " ") { cut = String(cut[..<space]) }
        shortDescription = cut.trimmingCharacters(in: .punctuationCharacters.union(.whitespaces)) + "…"
    }

    /// Fields that say which movie or episode this is. A lookup always sets them, since the user picked the match,
    /// and a title taken from a file or release name shouldn't survive it.
    static let identityKeys: [WritableKeyPath<MetadataFields, String>] = [
        \.title, \.year, \.tvShow, \.tvSeason, \.tvEpisodeNumber, \.tvEpisodeID,
    ]

    /// Copies the non-empty fields of `other`. Media type and the identity fields always follow `other`; with
    /// `overwrite` false, the rest only change where they're empty here. Artwork is left alone.
    public mutating func fill(from other: MetadataFields, overwrite: Bool) {
        kind = other.kind
        let keys = Self.identityKeys + [
            \.genre, \.shortDescription, \.longDescription, \.tvNetwork, \.ratingID,
            \.cast, \.directors, \.screenwriters, \.producers,
        ]
        for key in keys where !other[keyPath: key].isEmpty {
            if overwrite || Self.identityKeys.contains(key) || self[keyPath: key].trimmingCharacters(in: .whitespaces).isEmpty {
                self[keyPath: key] = other[keyPath: key]
            }
        }
    }
}

// MARK: Guessing from file names

/// What a file name says about its contents, e.g. "Show.Name.S02E05.720p.mkv" or "Movie Title (2019).mp4".
public struct FileNameGuess: Equatable, Sendable {
    public var title: String
    public var year: String?
    public var season: Int?
    public var episode: Int?
    public var isTV: Bool { season != nil && episode != nil }

    public init(title: String, year: String? = nil, season: Int? = nil, episode: Int? = nil) {
        self.title = title
        self.year = year
        self.season = season
        self.episode = episode
    }

    public init(fileName: String) {
        var name = (fileName as NSString).deletingPathExtension
        name = name.replacingOccurrences(of: #"[._]"#, with: " ", options: .regularExpression)
        func match(_ pattern: String) -> [String]? {
            guard let regex = try? NSRegularExpression(pattern: pattern, options: .caseInsensitive),
                  let m = regex.firstMatch(in: name, range: NSRange(name.startIndex..., in: name)) else { return nil }
            return (0..<m.numberOfRanges).map { i in Range(m.range(at: i), in: name).map { String(name[$0]) } ?? "" }
        }
        func clean(_ s: String) -> String {
            s.replacingOccurrences(of: #"[\s\-\[\(]+$"#, with: "", options: .regularExpression)
                .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
                .trimmingCharacters(in: .whitespaces)
        }
        if let m = match(#"^(.*?)\bS(\d{1,2})\s?E(\d{1,3})\b"#) ?? match(#"^(.*?)\b(\d{1,2})x(\d{2,3})\b"#) {
            var title = clean(m[1])
            var year: String?
            if let y = title.range(of: #"\s\(?((?:19|20)\d{2})\)?$"#, options: .regularExpression) {
                year = title[y].filter(\.isNumber)
                title = clean(String(title[..<y.lowerBound]))
            }
            self.init(title: title, year: year, season: Int(m[2]), episode: Int(m[3]))
        } else if let m = match(#"^(.+)[\s\(\[]+((?:19|20)\d{2})(?:[\)\]\s]|$)"#) {
            self.init(title: clean(m[1]), year: m[2])
        } else {
            self.init(title: clean(name))
        }
    }
}
