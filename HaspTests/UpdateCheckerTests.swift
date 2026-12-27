import Foundation

@main @MainActor
enum UpdateCheckerTests {
    static func main() async {
        let prefix = "https://github.com/gofenix/Hasp/releases/tag/"
        func check(_ tag: String, status: Int = 200, draft: Bool = false, preview: Bool = false,
                   redirect: String? = nil, malformed: Bool = false) async -> UpdateChecker {
            let checker = UpdateChecker(currentVersion: "0.2.9") { request in
                let isHead = request.httpMethod == "HEAD"
                let expected = isHead ? "https://github.com/gofenix/Hasp/releases/latest"
                    : "https://api.github.com/repos/gofenix/Hasp/releases/latest"
                precondition(request.url?.absoluteString == expected)
                precondition(request.httpMethod == "GET" || (isHead && [403, 429].contains(status)))
                precondition(!request.httpShouldHandleCookies && request.timeoutInterval == 15)
                precondition(request.cachePolicy == .reloadIgnoringLocalCacheData)
                precondition(request.value(forHTTPHeaderField: "Authorization") == nil)
                precondition(request.value(forHTTPHeaderField: "User-Agent") == "Hasp-macOS")
                let data = try JSONSerialization.data(withJSONObject: [
                    "tag_name": tag, "draft": draft, "prerelease": preview, "html_url": "https://example.org/"
                ])
                let response = HTTPURLResponse(url: request.url!, statusCode: isHead && redirect != nil ? 302 : status,
                                               httpVersion: nil, headerFields: redirect.map { ["Location": $0] })!
                return (malformed ? Data() : data, response)
            }
            precondition(checker.state == .idle && checker.releaseURL == nil)
            await checker.check()
            return checker
        }

        let available = await check("v0.2.10")
        precondition(available.state == .available("0.2.10") && available.releaseURL?.absoluteString == prefix + "v0.2.10")
        for tag in ["v0.2.9", "v0.1.99"] {
            let old = await check(tag)
            precondition(old.state == .current && old.releaseURL == nil)
        }
        func failed(_ checker: UpdateChecker) {
            guard case .failed = checker.state, checker.releaseURL == nil else { fatalError("Expected failure") }
        }
        for tag in ["1.0.0", "v01.2.3", "v1.2.+3", "v1.0", "v1.0.0-preview", "v1.0.0?x", "v1.0.0/..", ""] {
            failed(await check(tag))
        }
        failed(await check("v1.0.0", draft: true))
        failed(await check("v1.0.0", preview: true))
        failed(await check("v1.0.0", malformed: true))
        failed(await check("v1.0.0", status: 500))
        failed(await check("", status: 429))
        failed(await check("", status: 403, redirect: "https://example.org/releases/tag/v1.0.0"))
        failed(await check("", status: 403, redirect: prefix + "v1.0.0#spoof"))
        let fallback = await check("", status: 429, redirect: prefix + "v1.0.0")
        precondition(fallback.state == .available("1.0.0"))
        let offline = UpdateChecker(currentVersion: "0.2.9") { _ in throw URLError(.notConnectedToInternet) }
        await offline.check()
        failed(offline)

        let pending = UpdateChecker(currentVersion: "0.2.9") { _ in
            try await Task.sleep(for: .seconds(5))
            fatalError("Duplicate check or missing cancellation")
        }
        let task = Task { await pending.check() }
        while pending.state == .idle { await Task.yield() }
        await pending.check()
        precondition(pending.state == .checking)
        task.cancel()
        await task.value
        precondition(pending.state == .idle)
        print("UpdateCheckerTests passed")
    }
}
