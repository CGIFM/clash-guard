import CFNetwork
import Foundation
import SystemConfiguration

/// 公司内网沿系统路由进入 VPN。这里维护浏览器的代理例外，并按系统 HTTPS 设置探测页面。
enum IntranetGuard {
    private struct Network: Equatable {
        let id: String
        let name: String
        let exceptions: [String]
    }

    /// 读取同一网络服务的标识、名称和原始例外清单，避免解析 networksetup 的本地化输出。
    private static func activeNetwork() -> Network? {
        guard let store = SCDynamicStoreCreate(nil, "Clash Guard" as CFString, nil, nil),
              let state = SCDynamicStoreCopyValue(store, "State:/Network/Global/IPv4" as CFString) as? [String: Any],
              let id = state[kSCDynamicStorePropNetPrimaryService as String] as? String,
              let prefs = SCPreferencesCreate(nil, "Clash Guard" as CFString, nil),
              let service = SCNetworkServiceCopy(prefs, id as CFString),
              let name = SCNetworkServiceGetName(service) as String?,
              let proxy = SCNetworkServiceCopyProtocol(service, kSCNetworkProtocolTypeProxies) else { return nil }
        let config = SCNetworkProtocolGetConfiguration(proxy) as? [String: Any] ?? [:]
        let list = config[kSCPropNetProxiesExceptionsList as String]
        guard list == nil || list is [String] else { return nil }
        return Network(id: id, name: name, exceptions: list as? [String] ?? [])
    }

    static func target(_ address: String) -> URL? {
        let input = address.contains("://") ? address : "https://" + address
        guard let url = URL(string: input), url.scheme == "https",
              url.user == nil, url.password == nil, url.query == nil, url.fragment == nil,
              let host = url.host, host.utf8.count <= 253, host.contains("."),
              host.split(separator: ".", omittingEmptySubsequences: false).allSatisfy({ label in
                  (1...63).contains(label.utf8.count) && label.first != "-" && label.last != "-" &&
                  label.utf8.allSatisfy { (97...122).contains($0) || (65...90).contains($0) ||
                                         (48...57).contains($0) || $0 == 45 }
              }) else { return nil }
        return url
    }

    static func check(address: String, repair: Bool) -> String {
        guard let url = target(address), let host = url.host else { return "请设置内网检测地址" }
        guard let network = activeNetwork() else { return "无法读取当前网络的代理例外" }
        let containsHost: (String) -> Bool = { $0.caseInsensitiveCompare(host) == .orderedSame }
        if !network.exceptions.contains(where: containsHost) {
            guard repair else { return "\(network.name) 缺少域名代理例外" }
            // networksetup 只支持整表写入；写前重新读取，遇到网络切换或并发编辑留待下一轮。
            guard activeNetwork() == network else { return "网络设置变更中，稍后复查" }
            let write = Shell.run("/usr/sbin/networksetup",
                                  ["-setproxybypassdomains", network.name] + network.exceptions + [host])
            guard write.status == 0, let updated = activeNetwork(), updated.id == network.id,
                  updated.exceptions.contains(where: containsHost),
                  Set(network.exceptions).isSubset(of: Set(updated.exceptions)) else {
                return "\(network.name) 代理例外写入失败"
            }
        }

        guard let settings = CFNetworkCopySystemProxySettings()?.takeRetainedValue(),
              let routes = CFNetworkCopyProxiesForURL(url as CFURL, settings).takeRetainedValue() as? [[String: Any]],
              routes.first?[kCFProxyTypeKey as String] as? String == kCFProxyTypeNone as String else {
            return "系统代理例外尚未生效"
        }
        // nscurl 使用系统 URLSession；HEAD 验证目标页与 TLS，禁止跟随认证页或网关跳转。
        let result = Shell.run("/usr/bin/nscurl", ["-I", "--ignore-location", "-m", "4", "-D", "-",
                                                   "-o", "/dev/null", url.absoluteString])
        let lines = result.text.components(separatedBy: .newlines)
        guard result.status == 0,
              let status = lines.first(where: { $0.hasPrefix("HTTP/") })?.split(separator: " ").dropFirst().first else {
            return "内网页面未响应，请检查企业 VPN"
        }
        guard status == "200" else { return "内网页面返回 HTTP \(status)" }
        guard lines.contains(where: { $0.lowercased().hasPrefix("content-type: text/html") }) else {
            return "内网页面响应类型异常"
        }
        return "系统直连正常 · HTTP 200"
    }
}
