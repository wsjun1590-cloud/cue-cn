import SwiftUI

/// Optional LAN importer that pulls finalized scripts from the user's local PC `teleprompter_server.py`.
/// Zero network requests are ever made unless the user explicitly opens this sheet and taps Fetch.
struct LanSyncView: View {
    let onImported: (Script) -> Void

    @Environment(\.dismiss) private var dismiss
    @Environment(ScriptStore.self) private var store
    @Bindable private var settings = PrompterSettings.shared

    @State private var episodes: [RemoteEpisode] = []
    @State private var loading = false
    @State private var importingSlug: String?
    @State private var errorMessage: String?

    var body: some View {
        NavigationStack {
            List {
                Section {
                    TextField("例如 http://192.168.1.5:8765", text: $settings.serverURL)
                        .keyboardType(.URL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    Button {
                        Task { await fetchEpisodes() }
                    } label: {
                        HStack {
                            Label("刷新电脑端文稿列表", systemImage: "arrow.clockwise")
                            Spacer()
                            if loading { ProgressView() }
                        }
                    }
                    .disabled(loading || normalizedBaseURL == nil)
                } header: {
                    Text("局域网提词板服务")
                } footer: {
                    Text("手机与电脑需连同一 Wi-Fi，电脑运行 teleprompter_server.py --host 0.0.0.0 即可免复制粘贴直拉最新定稿。")
                }

                if let errorMessage {
                    Section {
                        Text(errorMessage)
                            .font(.footnote)
                            .foregroundStyle(.orange)
                    }
                }

                if !episodes.isEmpty {
                    Section("可导入期号") {
                        ForEach(episodes) { ep in
                            Button {
                                Task { await importEpisode(ep) }
                            } label: {
                                HStack {
                                    VStack(alignment: .leading, spacing: 3) {
                                        Text(ep.title)
                                            .font(.headline)
                                            .foregroundStyle(.primary)
                                            .lineLimit(2)
                                        Text("\(ep.date) \(ep.edition) · \(ep.spokenChars) 字 · 约 \(Int(ep.estSeconds.rounded())) 秒")
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                    }
                                    Spacer()
                                    if importingSlug == ep.slug {
                                        ProgressView()
                                    } else {
                                        Image(systemName: "square.and.arrow.down")
                                            .foregroundStyle(Color.cueAccent)
                                    }
                                }
                            }
                            .disabled(importingSlug != nil)
                        }
                    }
                }
            }
            .navigationTitle("电脑局域网同步")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }
                }
            }
            .onAppear {
                if settings.serverURL.isEmpty {
                    settings.serverURL = "http://192.168.1.5:8765"
                }
            }
        }
    }

    private var normalizedBaseURL: URL? {
        var raw = settings.serverURL.trimmingCharacters(in: .whitespacesAndNewlines)
        if raw.isEmpty { return nil }
        if !raw.hasPrefix("http://") && !raw.hasPrefix("https://") {
            raw = "http://" + raw
        }
        while raw.hasSuffix("/") { raw.removeLast() }
        return URL(string: raw)
    }

    private func fetchEpisodes() async {
        guard let base = normalizedBaseURL,
              let url = URL(string: "\(base.absoluteString)/api/episodes") else { return }
        loading = true
        errorMessage = nil
        defer { loading = false }
        do {
            var req = URLRequest(url: url, timeoutInterval: 6)
            req.cachePolicy = .reloadIgnoringLocalCacheData
            let (data, resp) = try await URLSession.shared.data(for: req)
            guard let http = resp as? HTTPURLResponse, http.statusCode == 200 else {
                errorMessage = "连接失败，请检查局域网地址及电脑端服务是否启动。"
                return
            }
            let decoded = try JSONDecoder().decode(EpisodesResponse.self, from: data)
            episodes = decoded.episodes
            if episodes.isEmpty {
                errorMessage = "电脑端暂无可导入的期号文稿。"
            }
        } catch {
            errorMessage = "无法连接电脑：\(error.localizedDescription)"
        }
    }

    private func importEpisode(_ ep: RemoteEpisode) async {
        guard let base = normalizedBaseURL,
              let encodedSlug = ep.slug.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed),
              let url = URL(string: "\(base.absoluteString)/api/script/\(encodedSlug)") else { return }
        importingSlug = ep.slug
        errorMessage = nil
        defer { importingSlug = nil }
        do {
            var req = URLRequest(url: url, timeoutInterval: 6)
            req.cachePolicy = .reloadIgnoringLocalCacheData
            let (data, resp) = try await URLSession.shared.data(for: req)
            guard let http = resp as? HTTPURLResponse, http.statusCode == 200 else {
                errorMessage = "导入失败：电脑端返回异常状态。"
                return
            }
            let decoded = try JSONDecoder().decode(ScriptDetailResponse.self, from: data)
            let spokenBody = decoded.spec.beats
                .map { $0.spoken.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
                .joined(separator: "\n\n")
            let pointsText = decoded.spec.beats
                .map { $0.label.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
                .joined(separator: "\n")
            guard !spokenBody.isEmpty else {
                errorMessage = "该期文稿口播内容为空。"
                return
            }
            let title = decoded.spec.douyinTitle?.isEmpty == false ? decoded.spec.douyinTitle! : ep.title
            var created = store.create(body: spokenBody, title: title)
            created.points = pointsText
            store.update(created)
            onImported(created)
        } catch {
            errorMessage = "导入失败：\(error.localizedDescription)"
        }
    }
}

private struct EpisodesResponse: Decodable {
    let ok: Bool
    let episodes: [RemoteEpisode]
}

private struct RemoteEpisode: Decodable, Identifiable {
    let slug: String
    let date: String
    let edition: String
    let title: String
    let spokenChars: Int
    let estSeconds: Double

    var id: String { slug }

    enum CodingKeys: String, CodingKey {
        case slug, date, edition, title
        case spokenChars = "spoken_chars"
        case estSeconds = "est_seconds"
    }
}

private struct ScriptDetailResponse: Decodable {
    let ok: Bool
    let spec: RemoteSpec
}

private struct RemoteSpec: Decodable {
    let title: String?
    let douyinTitle: String?
    let beats: [RemoteBeat]

    enum CodingKeys: String, CodingKey {
        case title
        case douyinTitle = "douyin_title"
        case beats
    }
}

private struct RemoteBeat: Decodable {
    let label: String
    let spoken: String
}
