import Foundation

/// Google 页面的地区字段与界面语言分开。字段改变时保持未验证，不能拿语言或节点名称补值。
enum GoogleExit {
    static let allowed: Set<String> = ["US", "JP", "SG"]
    static let maps = "https://www.google.com/maps?hl=en"
    static let preferences = "https://www.google.com/preferences?hl=en"

    static func country(_ data: Data, mapsPage: Bool = false) -> String? {
        let html = String(decoding: data, as: UTF8.self)
        let pattern = mapsPage
            ? #"\["en","([a-z]{2})","[^"]+"\]"#
            : #"gbar_\s*=\s*\{CONFIG:\[\[\[0,"www\.gstatic\.com","[^"]+","([a-zA-Z.]{2,12})""#
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let match = regex.firstMatch(in: html, range: NSRange(html.startIndex..., in: html)),
              let range = Range(match.range(at: 1), in: html) else { return nil }
        let value = html[range].lowercased()
        if mapsPage {
            guard html.contains(#"gl\u003d"# + value) else { return nil }
            return value.uppercased()
        }
        // Gemini 给出的是 Google 地区域名后缀，必须另外核验 Maps 国家码。
        switch value {
        case "com": return "US"
        case "co.jp": return "JP"
        case "com.sg": return "SG"
        case "com.hk": return "HK"
        default: return value.count == 2 ? value.uppercased() : nil
        }
    }

    static func verdict(google: String?, gemini: String?, preferences: HTTPResult?) -> String? {
        if let response = preferences, (300..<400).contains(response.code) {
            for line in String(decoding: response.content, as: UTF8.self).split(whereSeparator: \.isNewline) {
                guard line.lowercased().hasPrefix("location:"),
                      let host = URL(string: line.dropFirst(9).trimmingCharacters(in: .whitespaces))?.host?.lowercased()
                else { continue }
                if host == "google.com.hk" || host.hasSuffix(".google.com.hk") {
                    return "Google \(google ?? "?") · 跳转香港"
                }
            }
        }
        guard let google, let gemini else { return "Google 或 Gemini 地区未验证" }
        guard allowed.contains(google), allowed.contains(gemini) else {
            return "Google \(google) · Gemini \(gemini) 不在允许范围"
        }
        guard preferences?.code == 200 else { return "Google 偏好页未验证" }
        return nil
    }

    static func probe(options: [String]) -> SiteResult {
        let replies = parallelMap([maps, GeminiWeb.page, preferences]) { url -> HTTPResult? in
            var args = options + ["--compressed", "--max-time", "6", "--max-filesize", "4194304"]
            // HEAD 会漏掉 Google 的香港跳转。只读首个响应，禁止跟随重定向。
            if url == preferences { args += ["--dump-header", "-", "--output", "/dev/null"] }
            return try? HTTPResult.curl(args + [url])
        }
        let countries = replies.prefix(2).enumerated().map { index, reply in
            reply.flatMap { $0.code == 200 ? country($0.content, mapsPage: index == 0) : nil }
        }
        if let reason = verdict(google: countries[0], gemini: countries[1], preferences: replies[2]) {
            return SiteResult(milliseconds: nil, note: reason)
        }
        return SiteResult(milliseconds: replies[1]?.milliseconds,
                          note: "Google \(countries[0] ?? "?") · Gemini \(countries[1] ?? "?")")
    }

    static func proxyProbe(_ proxy: String) -> SiteResult {
        probe(options: ["--proxy", proxy, "--noproxy", "", "--suppress-connect-headers",
                        "--user-agent", DirectLink.userAgent, "--header", "Cache-Control: no-cache"])
    }
}
