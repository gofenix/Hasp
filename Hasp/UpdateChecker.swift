import Foundation
import Observation

@MainActor @Observable
final class UpdateChecker {
    enum State: Equatable {
        case idle, checking, current, available(String), failed(String)
    }

    typealias Fetch = @Sendable (URLRequest) async throws -> (Data, URLResponse)
    private(set) var state: State = .idle
    let currentVersion: String
    private let fetch: Fetch

    init(currentVersion: String = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "",
         fetch: @escaping Fetch = UpdateChecker.downloadMetadata) {
        self.currentVersion = currentVersion
        self.fetch = fetch
    }

    private static let releases = "https://github.com/gofenix/Hasp/releases/"

    var releaseURL: URL? {
        guard case let .available(version) = state else { return nil }
        return URL(string: Self.releases + "tag/v\(version)")
    }

    func check() async {
        guard state != .checking, !Task.isCancelled else { return }
        state = .checking
        do {
            let result = try await latestRelease()
            state = Task.isCancelled ? .idle : result
        } catch {
            if Task.isCancelled || error is CancellationError || (error as? URLError)?.code == .cancelled {
                state = .idle
            } else if error is DecodingError {
                state = .failed("版本信息格式有误，请稍后重试。")
            } else {
                state = .failed("无法连接 GitHub，请检查网络后重试。")
            }
        }
    }

    private struct Release: Decodable {
        let tag_name: String
        let draft: Bool
        let prerelease: Bool
    }

    private func latestRelease() async throws -> State {
        let url = URL(string: "https://api.github.com/repos/gofenix/Hasp/releases/latest")!
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 15)
        request.httpMethod = "GET"
        request.httpShouldHandleCookies = false
        request.setValue("Hasp-macOS", forHTTPHeaderField: "User-Agent")
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        let (data, response) = try await fetch(request)
        try Task.checkCancellation()
        guard let http = response as? HTTPURLResponse, http.url == url else {
            return .failed("GitHub 响应异常，请稍后重试。")
        }
        switch http.statusCode {
        case 403, 429: return try await checkRedirect(using: request)
        case 200..<300: break
        default: return .failed("无法获取版本信息，请稍后重试。")
        }
        let release = try JSONDecoder().decode(Release.self, from: data)
        guard !release.draft, !release.prerelease else {
            return .failed("未找到正式版，请稍后重试。")
        }
        return compare(tag: release.tag_name)
    }

    // GitHub's stable release shortcut also works when the shared IP has exhausted its API quota.
    private func checkRedirect(using request: URLRequest) async throws -> State {
        let url = URL(string: Self.releases + "latest")!
        var head = request
        head.url = url
        head.httpMethod = "HEAD"
        head.setValue(nil, forHTTPHeaderField: "Accept")
        let (_, response) = try await fetch(head)
        let prefix = Self.releases + "tag/"
        guard let http = response as? HTTPURLResponse, http.url == url, http.statusCode == 302,
              let location = http.value(forHTTPHeaderField: "Location"), location.hasPrefix(prefix) else {
            return .failed("GitHub 暂时限制访问，请稍后重试。")
        }
        return compare(tag: String(location.dropFirst(prefix.count)))
    }

    private func compare(tag: String) -> State {
        let version = String(tag.dropFirst())
        guard tag.first == "v", let latest = Self.components(version),
              let local = Self.components(currentVersion) else {
            return .failed("版本信息格式有误，请稍后重试。")
        }
        return local.lexicographicallyPrecedes(latest) ? .available(version) : .current
    }

    private static func components(_ version: String) -> [UInt]? {
        let parts = version.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 3 else { return nil }
        var numbers = [UInt]()
        for part in parts {
            guard let number = UInt(part), String(number) == part else { return nil }
            numbers.append(number)
        }
        return numbers
    }

    private nonisolated static func downloadMetadata(_ request: URLRequest) async throws -> (Data, URLResponse) {
        let config = URLSessionConfiguration.ephemeral
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        config.urlCache = nil
        config.timeoutIntervalForResource = 20
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        return try await session.data(for: request, delegate: RejectRedirects())
    }
}

private final class RejectRedirects: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                    completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}
