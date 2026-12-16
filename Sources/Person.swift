
import SwiftUI

struct PersonView: View {
    let name: String
    @AppStorage(SettingsKey.tmdbKey) private var tmdbKey = ""
    @State private var person: TMDBPerson?
    @State private var credits: [TMDBItem] = []
    @State private var loading = true

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                if loading { ProgressView().frame(maxWidth: .infinity) }
                if let person {
                    HStack(alignment: .top, spacing: 16) {
                        PosterImage(urlString: person.profile_path.map { "https://image.tmdb.org/t/p/w185" + $0 })
                            .frame(width: 110, height: 150)
                            .clipShape(RoundedRectangle(cornerRadius: 14))
                        VStack(alignment: .leading, spacing: 8) {
                            Text(person.name).font(.title2.bold())
                            if let known = person.known_for_department {
                                Text(known).foregroundStyle(.secondary)
                            }
                            if let birthday = person.birthday {
                                Text("生日 \(birthday)").font(.subheadline).foregroundStyle(.secondary)
                            }
                            if let place = person.place_of_birth {
                                Text(place).font(.subheadline).foregroundStyle(.secondary)
                            }
                        }
                    }
                    if let bio = person.biography, !bio.isEmpty {
                        Text(bio).font(.subheadline).foregroundStyle(.secondary)
                    }
                }
                if !credits.isEmpty {
                    Text("出演作品").font(.title3.bold())
                    LazyVGrid(columns: [GridItem(.flexible(), spacing: 12),
                                        GridItem(.flexible(), spacing: 12),
                                        GridItem(.flexible(), spacing: 12)], spacing: 16) {
                        ForEach(credits) { item in
                            NavigationLink { TMDBDetailView(item: item) } label: {
                                VStack(alignment: .leading, spacing: 6) {
                                    PosterImage(urlString: item.posterURL)
                                        .aspectRatio(2 / 3, contentMode: .fit)
                                        .clipShape(RoundedRectangle(cornerRadius: 12))
                                    Text(item.displayTitle).font(.caption.bold())
                                        .lineLimit(1).foregroundStyle(.primary)
                                    Text(item.year).font(.caption2).foregroundStyle(.secondary)
                                }
                            }
                            .buttonStyle(.plain)
                        }
                    }
                } else if !loading {
                    Text("没查到这位演员的资料").foregroundStyle(.secondary)
                }
            }
            .padding(20)
        }
        .background(Theme.bg.ignoresSafeArea())
        .navigationTitle(name)
        .navigationBarTitleDisplayMode(.inline)
        .edgeSwipeBack()
        .task { await load() }
    }

    private func load() async {
        defer { loading = false }
        guard !tmdbKey.isEmpty else { return }
        let q = name.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? name
        guard let url = URL(string: "https://api.themoviedb.org/3/search/person?api_key=\(tmdbKey)&language=zh-CN&query=\(q)"),
              let (data, _) = try? await URLSession.shared.data(from: url),
              let search = try? JSONDecoder().decode(TMDBSearchPerson.self, from: data),
              let first = search.results.first else { return }
        if let detailURL = URL(string: "https://api.themoviedb.org/3/person/\(first.id)?api_key=\(tmdbKey)&language=zh-CN"),
           let (d, _) = try? await URLSession.shared.data(from: detailURL) {
            person = try? JSONDecoder().decode(TMDBPerson.self, from: d)
        } else { person = first }
        if let creditsURL = URL(string: "https://api.themoviedb.org/3/person/\(first.id)/combined_credits?api_key=\(tmdbKey)&language=zh-CN"),
           let (d, _) = try? await URLSession.shared.data(from: creditsURL),
           let decoded = try? JSONDecoder().decode(TMDBCredits.self, from: d) {
            credits = decoded.cast
                .sorted { ($0.popularity ?? 0) > ($1.popularity ?? 0) }
        }
    }
}

struct TMDBSearchPerson: Codable { var results: [TMDBPerson] }
struct TMDBPerson: Codable, Identifiable {
    var id: Int
    var name: String
    var profile_path: String?
    var known_for_department: String?
    var birthday: String?
    var place_of_birth: String?
    var biography: String?
}
struct TMDBCredits: Codable { var cast: [TMDBItem] }
