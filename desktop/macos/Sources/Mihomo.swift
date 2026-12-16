import Foundation
import Darwin

struct HTTPResult {
    let code: Int
    let milliseconds: Int
    let content: Data

    static func curl(_ arguments: [String], header: String? = nil) throws -> HTTPResult {
        let process = Process()
        let output = Pipe()
        let input = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/curl")
        process.arguments = ["-q", "--silent", "--globoff", "--connect-timeout", "2",
                             "--write-out", "\n%{http_code} %{time_total}"] + arguments
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        process.standardInput = header == nil ? FileHandle.nullDevice : input
        try process.run()
        if let header {
            input.fileHandleForWriting.write(Data((header + "\n").utf8))
            try input.fileHandleForWriting.close()
        }
        // 大响应（如 /proxies）会超过管道缓冲，必须先排空管道再 waitUntilExit，否则子进程被写阻塞、
        // readDataToEndOfFile 提前返回导致 JSON 被截断。
        var response = Data()
        while true {
            let chunk = output.fileHandleForReading.availableData
            if chunk.isEmpty { break }
            response.append(chunk)
        }
        process.waitUntilExit()
        guard process.terminationStatus == 0, let separator = response.lastIndex(of: 10) else {
            throw GuardError("HTTP 请求失败或超时。")
        }
        let metadata = String(decoding: response.suffix(from: separator + 1), as: UTF8.self)
            .split(separator: " ")
        guard metadata.count == 2, let code = Int(metadata[0]), let elapsed = Double(metadata[1]),
              elapsed.isFinite else { throw GuardError("HTTP 响应格式无效。") }
        let body = Data(response.prefix(upTo: separator))
        return HTTPResult(code: code, milliseconds: max(1, Int(elapsed * 1000)), content: body)
    }
}

enum ControllerAddress: Equatable {
    case unix(String)
    case loopback(Int)

    var name: String {
        switch self {
        case .unix: return "Unix Socket"
        case .loopback(let port): return "127.0.0.1:\(port)"
        }
    }

    static func parse(_ value: String) throws -> ControllerAddress {
        let path = (value as NSString).expandingTildeInPath
        if path.hasPrefix("/") { return .unix(path) }
        if value.hasPrefix("127.0.0.1:"), let port = Int(value.dropFirst(10)), (1...65535).contains(port) {
            return .loopback(port)
        }
        throw GuardError("请输入 Unix Socket 路径或 127.0.0.1:端口。")
    }

    static func discover() -> [ControllerAddress] {
        let home = FileManager.default.homeDirectoryForCurrentUser
        let verge = home.appendingPathComponent(
            "Library/Application Support/io.github.clash-verge-rev.clash-verge-rev/clash-verge.yaml")
        var paths = ["/var/run/clash-verge-service/users/\(getuid())/verge-mihomo.sock",
                     "/tmp/verge/verge-mihomo.sock"]
        if let yaml = try? String(contentsOf: verge, encoding: .utf8),
           let setting = yaml.split(whereSeparator: \.isNewline)
                .first(where: { $0.hasPrefix("external-controller-unix:") }) {
            let path = setting.dropFirst("external-controller-unix:".count)
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .trimmingCharacters(in: CharacterSet(charactersIn: "\"'"))
            if path.hasPrefix("/"), !paths.contains(path) { paths.insert(path, at: 1) }
        }
        let sockets = paths.filter { path in
            var info = stat()
            return lstat(path, &info) == 0 && (info.st_mode & S_IFMT) == S_IFSOCK && info.st_uid == getuid()
        }
        return sockets.map(Self.unix) + [.loopback(9090)]
    }
}

struct CoreConfig: Decodable {
    let mixedPort: Int?
    let httpPort: Int?
    let socksPort: Int?
    let mode: String?
    let tun: Tun?

    struct Tun: Decodable {
        let enable: Bool?
    }

    enum CodingKeys: String, CodingKey {
        case mixedPort = "mixed-port"
        case httpPort = "port"
        case socksPort = "socks-port"
        case mode
        case tun
    }

    var probeProxy: String? {
        guard let port = httpProxyPort else {
            if let socksPort, (1...65535).contains(socksPort) { return "socks5h://127.0.0.1:\(socksPort)" }
            return nil
        }
        return "http://127.0.0.1:\(port)"
    }

    /// 可用于接管系统代理的本地 HTTP / Mixed 端口。
    var httpProxyPort: Int? {
        for port in [mixedPort, httpPort].compactMap({ $0 }) where (1...65535).contains(port) {
            return port
        }
        return nil
    }

    var tunEnabled: Bool { tun?.enable == true }
}

struct Rule: Decodable {
    struct Extra: Decodable { let disabled: Bool? }
    let type: String
    let payload: String
    let proxy: String
    let extra: Extra?

    func matches(_ host: String) -> Bool {
        let value = payload.lowercased()
        guard extra?.disabled != true, !value.isEmpty else { return false }
        switch type.lowercased() {
        case "domain": return host == value
        case "domainsuffix": return host == value || host.hasSuffix("." + value)
        case "domainkeyword": return host.contains(value)
        default: return false
        }
    }
}

struct Routes {
    let rules: [Rule]
    let mode: String

    func group(for url: String) -> String? {
        if mode == "global" { return "GLOBAL" }
        guard mode == "rule", let host = URL(string: url)?.host?.lowercased() else { return nil }
        return rules.first { $0.matches(host) }?.proxy
    }

    func recommendedGroup(in topology: Topology) -> String? {
        let groups = topology.selectableGroups
        if mode == "global" { return groups.contains("GLOBAL") ? "GLOBAL" : nil }
        let siteGroups = Service.allCases.compactMap { group(for: $0.urls[0]) }
        let votes = Dictionary(grouping: siteGroups, by: { $0 }).mapValues(\.count)
        return groups.filter { $0 != "GLOBAL" }.sorted { lhs, rhs in
            let left = votes[lhs, default: 0]
            let right = votes[rhs, default: 0]
            if left != right { return left > right }
            if lhs.contains("节点选择") != rhs.contains("节点选择") { return lhs.contains("节点选择") }
            return lhs < rhs
        }.first
    }

    var traceURLs: [String] {
        guard let target = group(for: Service.gemini.urls[0]) else { return [] }
        return ["https://chatgpt.com/cdn-cgi/trace", "https://claude.ai/cdn-cgi/trace",
                "https://1.1.1.1/cdn-cgi/trace", "https://www.cloudflare.com/cdn-cgi/trace"]
            .filter { group(for: $0) == target }
    }
}

struct Mihomo: SelectionStore {
    let address: ControllerAddress
    let secret: String

    private struct Version: Decodable { let version: String }
    private struct Proxies: Decodable { let proxies: [String: Proxy] }
    private struct Rules: Decodable { let rules: [Rule] }
    private struct Connections: Decodable { let connections: [ModelConnection]? }
    private struct Delay: Decodable { let delay: Int }
    private struct Selection: Encodable { let name: String }
    private struct DNSReply: Decodable {
        struct Answer: Decodable {
            let type: Int
            let data: String

            enum CodingKeys: String, CodingKey { case type, data }

            init(from decoder: Decoder) throws {
                let container = try decoder.container(keyedBy: CodingKeys.self)
                if let value = try? container.decode(Int.self, forKey: .type) {
                    type = value
                } else {
                    type = Int(try container.decode(String.self, forKey: .type)) ?? 0
                }
                data = try container.decode(String.self, forKey: .data)
            }
        }
        let Answer: [Answer]?
    }

    static func connect(to setting: String, secret: String) throws -> (Mihomo, String) {
        let addresses = try setting.isEmpty ? ControllerAddress.discover() : [ControllerAddress.parse(setting)]
        var lastError: Error = GuardError("等待 Clash 控制器。")
        for address in addresses {
            let api = Mihomo(address: address, secret: secret)
            do {
                let version: Version = try api.get("/version", timeout: 2)
                return (api, version.version)
            } catch {
                lastError = error
            }
        }
        throw lastError
    }

    private func request(_ path: String, timeout: Int, selecting node: String? = nil,
                         method: String? = nil, body: String? = nil) throws -> Data {
        var options = ["--max-time", String(timeout), "--noproxy", "*"]
        var header: String?
        let base: String
        switch address {
        case .unix(let socket):
            options += ["--unix-socket", socket]
            base = "http://localhost"
        case .loopback(let port):
            base = "http://127.0.0.1:\(port)"
            if !secret.isEmpty {
                guard !secret.contains(where: \.isNewline), secret.utf8.count <= 4096 else {
                    throw GuardError("控制器密钥格式无效。")
                }
                options += ["--header", "@-"]
                header = "Authorization: Bearer \(secret)"
            }
        }
        if let node {
            let body = String(decoding: try JSONEncoder().encode(Selection(name: node)), as: UTF8.self)
            options += ["--request", "PUT", "--header", "Content-Type: application/json", "--data-binary", body]
        } else if let method {
            options += ["--request", method]
            if let body {
                options += ["--header", "Content-Type: application/json", "--data-binary", body]
            }
        }
        let response = try HTTPResult.curl(options + [base + path], header: header)
        if response.code == 401 || response.code == 403 { throw GuardError("控制器拒绝访问，请检查密钥。") }
        guard (200..<300).contains(response.code) else { throw GuardError("Mihomo API 返回 HTTP \(response.code)。") }
        return response.content
    }

    private func get<T: Decodable>(_ path: String, timeout: Int = 4) throws -> T {
        try JSONDecoder().decode(T.self, from: request(path, timeout: timeout))
    }

    /// 用内核自己的解析器取 A 记录（绕过 fake-ip）。
    func resolve(host: String) -> [String] {
        let path = "/dns/query?name=\(encodedComponent(host))&type=A"
        guard let reply: DNSReply = try? get(path, timeout: 3) else { return [] }
        return (reply.Answer ?? []).filter { $0.type == 1 }.map(\.data)
    }

    func config() throws -> CoreConfig { try get("/configs") }

    /// 切换运行模式（rule / global / direct）。
    func setMode(_ mode: String) throws {
        let body = String(decoding: try JSONSerialization.data(withJSONObject: ["mode": mode]), as: UTF8.self)
        _ = try request("/configs", timeout: 4, method: "PATCH", body: body)
    }
    func routes(mode: String) throws -> Routes {
        guard mode == "rule" else { return Routes(rules: [], mode: mode) }
        let reply: Rules = try get("/rules")
        return Routes(rules: reply.rules, mode: mode)
    }

    func topology() throws -> Topology {
        let reply: Proxies = try get("/proxies")
        return Topology(proxies: reply.proxies)
    }

    func antigravityUses(group: String, node: String) -> Bool {
        guard let reply: Connections = try? get("/connections", timeout: 2) else { return false }
        return ModelConnection.antigravityUses(reply.connections ?? [], group: group, node: node)
    }

    func currentSelection(_ group: String) throws -> String? {
        let proxy: Proxy = try get("/proxies/" + encodedComponent(group))
        return proxy.configuredSelection
    }

    func setSelection(_ group: String, to node: String) throws {
        let path = "/proxies/" + encodedComponent(group)
        if node.isEmpty {
            _ = try request(path, timeout: 4, method: "DELETE")
        } else {
            _ = try request(path, timeout: 4, selecting: node)
        }
    }

    func delay(node: String, url: String, expected: String) -> Int? {
        let path = "/proxies/\(encodedComponent(node))/delay?timeout=3500"
            + "&url=\(encodedComponent(url))&expected=\(encodedComponent(expected))"
        let result: Delay? = try? get(path, timeout: 5)
        return result.flatMap { $0.delay > 0 ? $0.delay : nil }
    }

    func delay(node: String, service: Service) -> Int? {
        for url in service.urls {
            if let delay = delay(node: node, url: url, expected: service.delayCodes) { return delay }
        }
        return nil
    }

    func antigravityDelay(node: String) -> Int? {
        let expected = AntigravityLogParser.probeCodes.map(String.init).joined(separator: "/")
        return delay(node: node, url: AntigravityLogParser.endpoint, expected: expected)
    }
}

struct ModelConnection: Decodable {
    struct Metadata: Decodable { let host: String? }
    let metadata: Metadata
    let chains: [String]

    static func antigravityUses(_ connections: [Self], group: String, node: String) -> Bool {
        let model = connections.filter { $0.metadata.host?.lowercased() == AntigravityLogParser.host }
        return !model.isEmpty && model.allSatisfy { $0.chains.first == node && $0.chains.contains(group) }
    }
}

struct SiteResult {
    let milliseconds: Int?
    let note: String?

    var passed: Bool { milliseconds != nil }

    /// 响应头里是否带 Cloudflare 人机验证标记（403 + challenge 视为线路可达）。
    /// 只看最后一段响应头（重定向时前面可能还有 301/302 段），正文里的同名字段不算。
    static func hasChallenge(_ headers: Data) -> Bool {
        let text = String(decoding: headers, as: UTF8.self)
        let separator = text.range(of: "\r\n\r\n") ?? text.range(of: "\n\n")
        let head = separator.map { text[text.startIndex..<$0.lowerBound] } ?? text[...]
        let blocks = head.components(separatedBy: "\r\n\r\n")
        let block = blocks.last(where: { $0.hasPrefix("HTTP/") }) ?? ""
        return block.split(whereSeparator: \.isNewline).contains {
            let header = $0.split(separator: ":", maxSplits: 1)
            return header.count == 2 && header[0].trimmingCharacters(in: .whitespaces).lowercased() == "cf-mitigated"
                && header[1].trimmingCharacters(in: .whitespaces).lowercased() == "challenge"
        }
    }

    static func antigravityReachable(proxy: String) -> Bool {
        guard let reply = try? request(AntigravityLogParser.endpoint, proxy: proxy, headersOnly: true) else { return false }
        return AntigravityLogParser.probeCodes.contains(reply.code)
    }

    /// 一次并发探测全部站点（代理路径），整轮耗时只等于一次超时。
    static func probeAll(_ services: [Service], proxy: String) -> [Service: SiteResult] {
        struct Job { let service: Service; let url: String }
        let jobs = services.flatMap { service in service.urls.map { Job(service: service, url: $0) } }
        let results = parallelMap(jobs, limit: 32) { job -> (Service, SiteResult)? in
            guard let reply = try? request(job.url, proxy: proxy, headersOnly: true) else { return nil }
            let challenge = hasChallenge(reply.content)
            if job.service.accepts(code: reply.code, challenge: challenge) {
                return (job.service, SiteResult(milliseconds: reply.milliseconds,
                                                note: challenge ? "Cloudflare 验证页，线路可达" : nil))
            }
            return (job.service, SiteResult(milliseconds: nil, note: "HTTP \(reply.code)"))
        }
        var best: [Service: SiteResult] = [:]
        var failure: [Service: SiteResult] = [:]
        for (service, result) in results.compactMap({ $0 }) {
            if result.passed {
                if let current = best[service], (current.milliseconds ?? .max) <= (result.milliseconds ?? .max) { continue }
                best[service] = result
            } else if failure[service] == nil {
                failure[service] = result
            }
        }
        var output: [Service: SiteResult] = [:]
        for service in services {
            output[service] = best[service] ?? failure[service]
                ?? SiteResult(milliseconds: nil, note: "请求超时或代理连接失败")
        }
        return output
    }

    static func probe(_ service: Service, proxy: String) -> SiteResult {
        var note = "请求超时或代理连接失败"
        for url in service.urls {
            guard let reply = try? request(url, proxy: proxy, headersOnly: true) else { continue }
            let challenge = hasChallenge(reply.content)
            if service.accepts(code: reply.code, challenge: challenge) {
                return SiteResult(milliseconds: reply.milliseconds,
                                  note: challenge ? "Cloudflare 验证页，线路可达" : nil)
            }
            note = "HTTP \(reply.code)"
        }
        return SiteResult(milliseconds: nil, note: note)
    }

    static func region(urls: [String], proxy: String) -> ExitRegion? {
        for url in urls {
            if let response = try? request(url, proxy: proxy, headersOnly: false),
               response.code == 200, let trace = String(data: response.content, encoding: .utf8),
               let region = ExitRegion(trace: trace) { return region }
        }
        return nil
    }

    private static func request(_ url: String, proxy: String, headersOnly: Bool) throws -> HTTPResult {
        let geminiPageHeaders = headersOnly && url == GeminiWeb.page
        var options = ["--max-time", geminiPageHeaders ? "5" : "3", "--proxy", proxy, "--noproxy", "", "--suppress-connect-headers",
                       "--user-agent", "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36",
                       "--header", "Accept: */*", "--header", "Cache-Control: no-cache"]
        if geminiPageHeaders { options.append("--head") }
        options += headersOnly ? ["--dump-header", "-", "--output", "/dev/null"] : ["--max-filesize", "8192"]
        return try HTTPResult.curl(options + [url])
    }
}

/// 并发映射：每个输入恰好执行一次。
///
/// 不能用「按 worker 条带分配」——concurrentPerform 实际启动的线程数可能少于请求的 iterations，
/// 条带分配会漏掉尾部任务（表现为站点被误判为不通）。这里用原子游标让任意数量的线程
/// 都能把队列取完。
func parallelMap<Input, Output>(_ inputs: [Input], limit: Int = 6,
                                _ work: (Input) -> Output) -> [Output] {
    guard !inputs.isEmpty else { return [] }
    let lock = NSLock()
    var results = Array<Output?>(repeating: nil, count: inputs.count)
    var cursor = 0
    let workers = max(1, min(limit, inputs.count))
    DispatchQueue.concurrentPerform(iterations: workers) { _ in
        while true {
            lock.lock()
            let index = cursor
            if index >= inputs.count {
                lock.unlock()
                return
            }
            cursor = index + 1
            lock.unlock()
            let output = work(inputs[index])
            lock.lock()
            results[index] = output
            lock.unlock()
        }
    }
    return results.map { $0! }
}
