import Foundation
import PhotoCore
import UIKit

/// Client for OpenAI-compatible text-to-image endpoints. Artwork is generated
/// from the collection summary only. Original photos are never sent to this
/// service, which keeps the abstract cover flow small and predictable.
actor ImageGeneration {
    private let configuration: URLSessionConfiguration
    init(configuration: URLSessionConfiguration = .ephemeral) { self.configuration = configuration }

    enum Failure: LocalizedError {
        case notConfigured
        case unauthorized
        case throttled(Int)
        case unsupported(String)
        case server(Int, String)

        var errorDescription: String? {
            switch self {
            case .notConfigured: return "尚未配置生图模型"
            case .unauthorized: return "生图服务认证失败，请检查密钥"
            case .throttled(let seconds): return "生图服务限流，请在 \(seconds) 秒后重试"
            case .unsupported(let detail): return "生图服务不支持该请求：\(detail)"
            case .server(let code, let body): return "生图服务返回 HTTP \(code)：\(body)"
            }
        }
    }

    struct Result: Sendable {
        var image: UIImage
        var endpoint: String
    }

    /// True when an image model and its key are both configured.
    static func isConfigured(config: AIConfiguration, key: String) -> Bool {
        guard config.imageEnabled, !config.imageModel.isEmpty, !key.isEmpty else { return false }
        guard let base = resolvedBase(config), base.scheme?.lowercased() == "https", base.host != nil,
              base.user == nil, base.password == nil, base.query == nil, base.fragment == nil else { return false }
        return true
    }

    /// Turns a whole-collection summary into one memorable abstract artwork.
    /// Keep this text-only so callers cannot accidentally upload source photos.
    static func portfolioPrompt(concept: String, description: String, tags: [String]) -> String {
        let details = [concept, description, tags.joined(separator: "、")]
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .joined(separator: "。")
        return "为一组旅行照片创作一张具有记忆点的抽象视觉作品。图集核心：\(details)。用色彩、形状、肌理和象征元素提炼整体情绪与主题。画面必须是一张完整的单幅抽象图，不重现或拼贴任何原始照片，不出现人物、可辨认的物体、文字、字母、数字、边框、宫格或多联画。"
    }

    static func resolvedBase(_ config: AIConfiguration) -> URL? {
        let raw = config.imageBaseURL.isEmpty ? config.baseURL : config.imageBaseURL
        return raw.isEmpty ? nil : URL(string: raw)
    }

    /// Generates one abstract artwork from text only.
    func generate(prompt: String, size: String, config: AIConfiguration, key: String) async throws -> Result {
        guard Self.isConfigured(config: config, key: key) else { throw Failure.notConfigured }
        guard let base = Self.resolvedBase(config) else { throw Failure.notConfigured }
        let endpoint = base.appendingPathComponent("images/generations")
        return try await create(prompt: prompt, size: size, endpoint: endpoint, config: config, key: key)
    }

    // MARK: - Endpoints

    private func create(prompt: String, size: String, endpoint: URL, config: AIConfiguration, key: String) async throws -> Result {
        let body: [String: Any] = [
            "model": config.imageModel,
            "prompt": prompt,
            "size": size,
            "n": 1,
            "response_format": "b64_json",
        ]
        var request = URLRequest(url: endpoint)
        request.httpMethod = "POST"
        request.timeoutInterval = 180
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("Bearer " + key, forHTTPHeaderField: "Authorization")
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        let (data, _) = try await perform(request)
        let payload = try Self.decode(data)
        let image = try await Self.image(from: payload, session: session)
        return Result(image: image, endpoint: endpoint.absoluteString)
    }

    // MARK: - Plumbing

    private var session: URLSession { URLSession(configuration: configuration, delegate: NoRedirect(), delegateQueue: nil) }

    private func perform(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let session = self.session
        defer { session.invalidateAndCancel() }
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw Failure.server(-1, "响应无效") }
        if http.statusCode == 401 || http.statusCode == 403 { throw Failure.unauthorized }
        if http.statusCode == 429 { throw Failure.throttled(Int(http.value(forHTTPHeaderField: "Retry-After") ?? "30") ?? 30) }
        guard (200..<300).contains(http.statusCode) else {
            let snippet = String(data: data.prefix(240), encoding: .utf8) ?? ""
            throw Failure.server(http.statusCode, snippet)
        }
        return (data, http)
    }

    struct Payload: Decodable {
        struct Item: Decodable {
            var b64_json: String?
            var url: String?
        }
        var data: [Item]?
    }

    static func decode(_ data: Data) throws -> Payload {
        do { return try JSONDecoder().decode(Payload.self, from: data) }
        catch { throw Failure.unsupported("返回格式无法解析") }
    }

    static func image(from payload: Payload, session: URLSession) async throws -> UIImage {
        guard let item = payload.data?.first else { throw Failure.unsupported("返回内容为空") }
        if let base64 = item.b64_json, let decoded = Data(base64Encoded: base64), let image = UIImage(data: decoded) { return image }
        if let remote = item.url, let url = URL(string: remote) {
            let (data, response) = try await session.data(from: url)
            guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode), let image = UIImage(data: data) else { throw Failure.unsupported("图片下载失败") }
            return image
        }
        throw Failure.unsupported("返回内容缺少图片")
    }

}


/// Aggregate the whole album locally. Keep the request bounded, even for large
/// collections, by combining tag frequencies with evenly spaced observations.
enum AlbumInspiration {
    static func prompt(portfolio: Portfolio, assets: [LocalAsset], direction: String) throws -> String {
        let analyses = assets.compactMap(\.analysis)
        let details = [portfolio.description, portfolio.poem, direction]
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        guard !analyses.isEmpty || !details.isEmpty else { throw PhotoError.message("暂无照片描述，请填写一个意象或先完成分类") }
        let counts = Dictionary(analyses.flatMap(\.labels).map { ($0, 1) }, uniquingKeysWith: +)
        let tags = counts.keys.sorted { counts[$0] == counts[$1] ? $0 < $1 : counts[$0]! > counts[$1]! }
        let n = min(12, analyses.count)
        let intervals = max(1, n - 1)
        let lastIndex = analyses.count - 1
        var excerpts: [String] = []
        for index in 0..<n {
            let sample = index * lastIndex / intervals
            let description: String = analyses[sample].description
            excerpts.append(String(description.prefix(90)))
        }
        return ImageGeneration.portfolioPrompt(concept: details.map { String($0.prefix(240)) }.joined(separator: "，"),
            description: excerpts.joined(separator: "，"), tags: tags.prefix(15).map { String($0.prefix(30)) })
    }
}
