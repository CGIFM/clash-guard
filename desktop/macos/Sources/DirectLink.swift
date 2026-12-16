import Foundation
import Darwin

/// 绕过 Clash（TUN / 系统代理）直接走物理网卡的探测通道。
///
/// TUN 开启时普通 `--noproxy` 请求仍会被 fake-ip 劫持，所以这里同时做三件事：
/// 源地址绑定到物理网卡 IP、`--resolve` 指向真实 A 记录、禁用一切代理。
/// 实测：绑定物理网卡后走的是网卡作用域路由，mihomo 的连接表里看不到这些探测，
/// 拿到的出口 IP 就是 Wi-Fi 自己的出口，与 Clash 模式（direct / rule）无关。
struct DirectLink {
    let interface: String
    let address: String

    static let userAgent = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36"
    static let traceURLs = ["https://1.1.1.1/cdn-cgi/trace",
                            "https://www.cloudflare.com/cdn-cgi/trace",
                            "https://chatgpt.com/cdn-cgi/trace"]

    /// 一轮直连探测需要解析的全部主机（站点 + 出口查询）。
    static func hosts(for services: [Service]) -> [String] {
        var result: [String] = []
        for url in services.flatMap(\.urls) + traceURLs + [GoogleExit.maps] {
            guard let host = URL(string: url)?.host?.lowercased(), !isIPv4(host), !result.contains(host) else { continue }
            result.append(host)
        }
        return result
    }

    static func isIPv4(_ value: String) -> Bool {
        var addr = in_addr()
        return inet_pton(AF_INET, value, &addr) == 1
    }

    /// mihomo 的 fake-ip 段（198.18.0.0/15），不能当真实目标用。
    static func isFake(_ ip: String) -> Bool {
        let parts = ip.split(separator: ".")
        guard parts.count == 4, let first = Int(parts[0]), let second = Int(parts[1]) else { return false }
        return first == 198 && (second == 18 || second == 19)
    }

    /// 当前可用的物理网卡：优先默认路由网卡，其次按网络服务优先级，最后按 en* 顺序。
    static func current() -> DirectLink? {
        var candidates: [String] = []
        if let interface = Shell.field("interface:", in: Shell.run("/sbin/route", ["-n", "get", "default"]).text) {
            candidates.append(interface)
        }
        candidates.append(contentsOf: SystemProxy.serviceOrder().map(\.device))
        candidates.append(contentsOf: Shell.run("/sbin/ifconfig", ["-l"]).text
            .split(separator: " ").map(String.init).filter { $0.hasPrefix("en") || $0.hasPrefix("eth") })
        var seen = Set<String>()
        for interface in candidates where seen.insert(interface).inserted {
            guard !interface.hasPrefix("utun"), !interface.hasPrefix("bridge"), !interface.hasPrefix("lo"),
                  !interface.hasPrefix("awdl"), !interface.hasPrefix("llw"), !interface.hasPrefix("anpi") else { continue }
            let address = Shell.run("/usr/sbin/ipconfig", ["getifaddr", interface]).text
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard isIPv4(address) else { continue }
            return DirectLink(interface: interface, address: address)
        }
        return nil
    }

    /// 真实 A 记录：mihomo 内部解析器与三个 DoH 并发查询，取并集后去掉 fake-ip。
    ///
    /// 不使用阿里 DoH：实测该网络下它对 gemini/chatgpt 返回被污染的地址（如 gemini → 31.13.84.2，
    /// 属于 Facebook 段）。污染地址不会造成误判「通」——TLS 证书必须匹配主机名，
    /// 否则 curl 直接失败——只是浪费一次尝试。
    func resolve(_ host: String, mihomo: Mihomo?) -> [String] {
        var sources = parallelMap([0, 1, 2, 3]) { index -> [String] in
            switch index {
            case 0: return mihomo?.resolve(host: host) ?? []
            case 1: return self.doh(host: host, server: "doh.pub", address: "1.12.12.12", path: "/dns-query")
            case 2: return self.doh(host: host, server: "cloudflare-dns.com", address: "1.1.1.1", path: "/dns-query")
            default: return self.doh(host: host, server: "dns.google", address: "8.8.8.8", path: "/dns-query")
            }
        }
        var result = Self.merge(sources)
        if result.isEmpty {
            // DoH 在该网络下约半数请求失败，空结果再补一轮
            sources = parallelMap([0, 1, 2, 3]) { index -> [String] in
                switch index {
                case 0: return mihomo?.resolve(host: host) ?? []
                case 1: return self.doh(host: host, server: "doh.pub", address: "1.12.12.12", path: "/dns-query")
                case 2: return self.doh(host: host, server: "cloudflare-dns.com", address: "1.1.1.1", path: "/dns-query")
                default: return self.doh(host: host, server: "dns.google", address: "8.8.8.8", path: "/dns-query")
                }
            }
            result = Self.merge(sources)
        }
        return result
    }

    private static func merge(_ sources: [[String]]) -> [String] {
        var result: [String] = []
        for ip in sources.flatMap({ $0 }) where isIPv4(ip) && !isFake(ip) && !result.contains(ip) {
            result.append(ip)
        }
        return result
    }

    private func doh(host: String, server: String, address: String, path: String) -> [String] {
        let url = "https://\(server)\(path)?name=\(encodedComponent(host))&type=A"
        let options = ["--noproxy", "*", "--interface", self.address, "--resolve", "\(server):443:\(address)",
                       "--connect-timeout", "2", "--max-time", "3", "--header", "accept: application/dns-json", url]
        // 单个 DoH 在该网络下约半数请求失败，最多两次尝试
        for _ in 0..<2 {
            guard let reply = try? HTTPResult.curl(options), reply.code == 200,
                  let object = try? JSONSerialization.jsonObject(with: reply.content) as? [String: Any],
                  let answers = object["Answer"] as? [[String: Any]] else { continue }
            let ips = answers.compactMap { answer -> String? in
                let type = (answer["type"] as? Int) ?? Int(answer["type"] as? String ?? "")
                guard type == 1, let data = answer["data"] as? String else { return nil }
                return data
            }
            if !ips.isEmpty { return ips }
        }
        return []
    }

    /// 一次并发探测全部站点：把（站点 × URL × 真实 IP）展平成一个任务池，
    /// 整轮耗时只等于一次超时，而不是每个站点串行累加。
    func probeAll(_ services: [Service], resolve: (String) -> [String]) -> [Service: SiteResult] {
        struct Job { let service: Service; let url: String; let host: String; let ip: String }
        var jobs: [Job] = []
        var unresolved: [Service: String] = [:]
        for service in services {
            for url in service.urls {
                guard let host = URL(string: url)?.host?.lowercased() else { continue }
                let ips = resolve(host)
                guard !ips.isEmpty else {
                    if unresolved[service] == nil { unresolved[service] = "无法解析 \(host)" }
                    continue
                }
                for ip in ips.prefix(6) { jobs.append(Job(service: service, url: url, host: host, ip: ip)) }
            }
        }
        let results = parallelMap(jobs, limit: 32) { job -> (Service, SiteResult)? in
            guard let reply = try? self.request(job.url, host: job.host, ip: job.ip) else { return nil }
            if job.service.accepts(code: reply.code, challenge: SiteResult.hasChallenge(reply.content)) {
                return (job.service, SiteResult(milliseconds: reply.milliseconds, note: nil))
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
            if let passed = best[service] {
                output[service] = passed
            } else if let failed = failure[service] {
                output[service] = failed
            } else {
                output[service] = SiteResult(milliseconds: nil, note: unresolved[service] ?? "直连超时或被阻断")
            }
        }
        if output[.gemini]?.passed == true, output[.google]?.passed == true {
            var args = baseOptions()
            for host in ["www.google.com", "gemini.google.com"] {
                guard let ip = resolve(host).first else {
                    output[.gemini] = SiteResult(milliseconds: nil, note: "直连地区未验证")
                    return output
                }
                args += ["--resolve", "\(host):443:\(ip)"]
            }
            output[.gemini] = GoogleExit.probe(options: args)
        }
        return output
    }

    /// 直连出口地区（用于 Gemini 地区限制判断）：全部候选并发尝试，取最先成功的一个。
    func region(resolve: (String) -> [String]) -> ExitRegion? {
        struct Job { let url: String; let host: String; let ip: String? }
        var jobs: [Job] = []
        for url in Self.traceURLs {
            guard let host = URL(string: url)?.host?.lowercased() else { continue }
            if Self.isIPv4(host) {
                jobs.append(Job(url: url, host: host, ip: nil))
            } else {
                for ip in resolve(host).prefix(3) { jobs.append(Job(url: url, host: host, ip: ip)) }
            }
        }
        let found = parallelMap(jobs, limit: 32) { job -> ExitRegion? in
            var options = self.baseOptions()
            if let ip = job.ip { options += ["--resolve", "\(job.host):443:\(ip)"] }
            options += ["--max-filesize", "8192"]
            guard let reply = try? HTTPResult.curl(options + [job.url]), reply.code == 200,
                  let trace = String(data: reply.content, encoding: .utf8) else { return nil }
            return ExitRegion(trace: trace)
        }
        return found.compactMap({ $0 }).first
    }

    private func request(_ url: String, host: String, ip: String) throws -> HTTPResult {
        let options = baseOptions() + ["--resolve", "\(host):443:\(ip)",
                                       "--dump-header", "-", "--output", "/dev/null"]
        return try HTTPResult.curl(options + [url])
    }

    private func baseOptions() -> [String] {
        ["--max-time", "4", "--connect-timeout", "2", "--noproxy", "*", "--interface", address,
         "--suppress-connect-headers", "--user-agent", Self.userAgent,
         "--header", "Accept: */*", "--header", "Cache-Control: no-cache"]
    }
}

/// 直连是否「可用」的判定：必须连续两轮五站全通才认定为可用，
/// 一旦有一轮失败立刻失效（宁可多切一次节点，也不漏切）。
struct DirectGate {
    private(set) var streak = 0

    mutating func update(allPassed: Bool) -> Bool {
        streak = allPassed ? streak + 1 : 0
        return streak >= 2
    }

    mutating func reset() { streak = 0 }
}

/// 跨轮次的 DNS 缓存：直连探测每 6 秒一轮，解析结果按 TTL 复用，
/// 避免每轮都串行等待 mihomo 解析器与两个 DoH。
final class ResolveCache {
    private let lock = NSLock()
    private var values: [String: (ips: [String], expires: Date)] = [:]
    private let ttl: TimeInterval

    init(ttl: TimeInterval = 300) { self.ttl = ttl }

    /// 一轮开始前把所有主机一次性并发解析，避免逐个串行等待。
    func prefetch(_ hosts: [String], using link: DirectLink, mihomo: Mihomo?) {
        _ = parallelMap(hosts, limit: 12) { host in
            _ = self.resolve(host, using: link, mihomo: mihomo)
        }
    }

    func resolve(_ host: String, using link: DirectLink, mihomo: Mihomo?) -> [String] {
        let now = Date()
        lock.lock()
        if let cached = values[host], cached.expires > now {
            lock.unlock()
            return cached.ips
        }
        lock.unlock()
        let resolved = link.resolve(host, mihomo: mihomo)
        lock.lock()
        // 解析失败时只短暂缓存，避免把一次抖动固化 5 分钟
        values[host] = (resolved, now.addingTimeInterval(resolved.isEmpty ? 15 : ttl))
        lock.unlock()
        return resolved
    }

    func flush() {
        lock.lock()
        values.removeAll()
        lock.unlock()
    }
}
