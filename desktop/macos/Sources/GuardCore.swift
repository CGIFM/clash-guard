import Foundation
import Darwin

struct GuardError: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

enum Service: String, CaseIterable {
    case chatGPT = "ChatGPT"
    case openAI = "OpenAI"
    case gemini = "Gemini"
    case claude = "Claude"
    case google = "Google"

    var urls: [String] {
        switch self {
        case .chatGPT: return ["https://chatgpt.com/backend-api/me"]
        case .openAI: return ["https://api.openai.com/v1/models"]
        case .gemini: return [GeminiWeb.page]
        case .claude: return ["https://claude.ai/login"]
        case .google: return ["https://www.gstatic.com/generate_204",
                              "https://accounts.google.com/generate_204",
                              "https://google.com/generate_204"]
        }
    }

    var delayCodes: String {
        switch self {
        case .chatGPT: return "200/401/403"
        case .openAI: return "200/401"
        case .claude: return "200/302/403"
        case .gemini: return "200"
        case .google: return "204"
        }
    }

    func accepts(code: Int, challenge: Bool) -> Bool {
        switch self {
        case .chatGPT: return code == 200 || code == 401 || (code == 403 && challenge)
        case .openAI: return code == 200 || code == 401
        case .claude: return code == 200 || code == 302 || (code == 403 && challenge)
        case .gemini: return code == 200
        case .google: return code == 204
        }
    }
}

struct ExitRegion {
    let country: String
    let address: String

    init?(trace: String) {
        let lines = trace.split(whereSeparator: \.isNewline)
        let loc = lines.first { $0.hasPrefix("loc=") }?.dropFirst(4).uppercased()
        guard let loc, loc.utf8.count == 2, loc.utf8.allSatisfy({ (65...90).contains($0) }),
              let ip = lines.first(where: { $0.hasPrefix("ip=") })?.dropFirst(3) else { return nil }
        var ipv4 = in_addr()
        var ipv6 = in6_addr()
        guard inet_pton(AF_INET, String(ip), &ipv4) == 1 ||
              inet_pton(AF_INET6, String(ip), &ipv6) == 1 else { return nil }
        country = loc
        address = String(ip)
    }

    var geminiAllowed: Bool { GeminiWeb.supportedRegions.contains(country) }
}

enum GeminiWeb {
    static let page = "https://gemini.google.com/app"
    static let dependentURLs = [
        "https://accounts.google.com/",
        "https://geminiweb-pa.clients6.google.com/",
        "https://gemini.gstatic.com/",
        "https://aistudio.google.com/",
        "https://generativelanguage.googleapis.com/"
    ]

    // Google Gemini 网页版支持地区，2026-12-07 核对。中国大陆条目仅适用于 Workspace。
    // https://support.google.com/gemini/answer/13575153
    static let supportedRegions = Set("""
        AD AE AG AI AL AM AO AQ AR AS AT AU AW AX AZ BA BB BD BE BF
        BG BH BI BJ BL BM BN BO BQ BR BS BT BW BZ CA CC CD CF CG CH
        CI CK CL CM CO CR CV CW CX CY CZ DE DJ DK DM DO DZ EC EE EG
        EH ER ES ET FI FJ FK FM FO FR GA GB GD GE GF GG GH GI GL GM
        GN GP GQ GR GS GT GU GW GY HK HM HN HR HT HU ID IE IL IM IN
        IO IQ IS IT JE JM JO JP KE KG KH KI KM KN KR KW KY KZ LA LB
        LC LI LK LR LS LT LU LV LY MA MC MD ME MF MG MH MK ML MM MN
        MO MP MQ MR MS MT MU MV MW MX MY MZ NA NC NE NF NG NI NL NO
        NP NR NU NZ OM PA PE PF PG PH PK PL PM PN PR PS PT PW PY QA
        RE RO RS RW SA SB SC SD SE SG SH SI SJ SK SL SM SN SO SR SS
        ST SV SX SZ TC TD TF TG TH TJ TK TL TM TN TO TR TT TV TW TZ
        UA UG UM US UY UZ VA VC VE VG VI VN VU WF WS XK YE YT ZA ZM
        ZW
        """.split(whereSeparator: \.isWhitespace).map(String.init))
}

extension Routes {
    var geminiUsesSingleGroup: Bool {
        guard let group = group(for: GeminiWeb.page) else { return false }
        return (GeminiWeb.dependentURLs + [GoogleExit.maps]).allSatisfy { self.group(for: $0) == group }
    }
}

extension SiteResult {
    func validatingGemini(region: ExitRegion?, routesAligned: Bool = true) -> SiteResult {
        guard routesAligned else {
            return SiteResult(milliseconds: nil, note: "Gemini 网页、登录和后台未归入同一策略组")
        }
        guard passed else { return self }
        guard let region else {
            return SiteResult(milliseconds: nil, note: "Gemini 出口地区未验证")
        }
        guard GoogleExit.allowed.contains(region.country) else {
            return SiteResult(milliseconds: nil, note: "公网出口 \(region.country) 不在美日新范围")
        }
        guard region.geminiAllowed else {
            return SiteResult(milliseconds: nil, note: "Gemini 出口地区 \(region.country) 不在支持范围")
        }
        return self
    }
}

struct Proxy: Decodable {
    let type: String
    let now: String?
    let all: [String]?
    var fixed: String?

    var isSelector: Bool { type.caseInsensitiveCompare("Selector") == .orderedSame }
    var urlTestSelection: String? { type.caseInsensitiveCompare("URLTest") == .orderedSame ? fixed : nil }
    var configuredSelection: String? { isSelector ? now : urlTestSelection }
    var isNode: Bool {
        all == nil && !["direct", "reject", "rejectdrop", "pass", "compatible", "dns",
                        "selector", "urltest", "fallback", "loadbalance", "relay"].contains(type.lowercased())
    }
}

struct Change: Equatable {
    let group: String
    let before: String
    let after: String
}

struct Topology {
    let proxies: [String: Proxy]

    func leaves(of group: String) -> [String] {
        var queue = proxies[group]?.all ?? []
        var index = 0
        var visited: Set<String> = [group]
        var result: [String] = []
        while index < queue.count {
            let name = queue[index]
            index += 1
            guard visited.insert(name).inserted, let proxy = proxies[name] else { continue }
            if let members = proxy.all {
                queue.append(contentsOf: members)
            } else if proxy.isNode && !Self.isInfo(name) {
                result.append(name)
            }
        }
        return result
    }

    func current(in group: String) -> String? {
        var name = group
        var visited = Set<String>()
        while visited.insert(name).inserted {
            guard let proxy = proxies[name] else { return name == group ? nil : name }
            guard let next = proxy.now, !next.isEmpty else { return name == group ? nil : name }
            name = next
        }
        return nil
    }

    func routesThrough(_ target: String, startingAt source: String) -> Bool {
        var name = source
        var visited = Set<String>()
        while visited.insert(name).inserted {
            if name == target { return true }
            guard let next = proxies[name]?.now else { return false }
            name = next
        }
        return false
    }

    func path(from group: String, to node: String, allowURLTest: Bool = false) -> [Change]? {
        guard proxies[node]?.isNode == true, !Self.isInfo(node) else { return nil }
        if allowURLTest, let proxy = proxies[group], let fixed = proxy.urlTestSelection,
           proxy.all?.contains(node) == true {
            return fixed == node ? [] : [Change(group: group, before: fixed, after: node)]
        }
        var queue: [(String, [Change])] = [(group, [])]
        var index = 0
        var visited: Set<String> = [group]
        while index < queue.count {
            let (name, path) = queue[index]
            index += 1
            guard let proxy = proxies[name], proxy.isSelector,
                  let selected = proxy.now, !selected.isEmpty, let members = proxy.all else { continue }
            if members.contains(node) {
                return ([Change(group: name, before: selected, after: node)] + path.reversed())
                    .filter { $0.before != $0.after }
            }
            for member in members where proxies[member]?.isSelector == true && visited.insert(member).inserted {
                queue.append((member, path + [Change(group: name, before: selected, after: member)]))
            }
        }
        return nil
    }

    var selectableGroups: [String] {
        proxies.keys.filter { name in
            proxies[name]?.isSelector == true && !leaves(of: name).isEmpty
        }.sorted()
    }

    static func isInfo(_ name: String) -> Bool {
        if name.range(of: "[🇦-🇿]{2}|vless|vmess|trojan|hysteria|hy2|tuic",
                      options: [.regularExpression, .caseInsensitive]) != nil { return false }
        return name.range(of: "剩余流量|到期|距离下次|重置|套餐|官网|客服|购买|订阅|续费|公告|流量|过期|expire|traffic|remaining|reset",
                          options: [.regularExpression, .caseInsensitive]) != nil
    }
}

func encodedComponent(_ value: String) -> String {
    value.addingPercentEncoding(withAllowedCharacters: CharacterSet(charactersIn:
        "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")) ?? ""
}

struct RollbackError: LocalizedError {
    let groups: [String]
    var errorDescription: String? { "无法确认回退：\(groups.joined(separator: "、"))。自动切换已暂停。" }
}

protocol SelectionStore {
    func currentSelection(_ group: String) throws -> String?
    func setSelection(_ group: String, to node: String) throws
}

func trySelection(_ changes: [Change], store: SelectionStore, enabled: () -> Bool,
                  verify: () throws -> Bool) throws -> Bool {
    var attempted: [Change] = []

    func rollback() throws {
        var unresolved: [String] = []
        for change in attempted.reversed() {
            do {
                if try store.currentSelection(change.group) == change.after {
                    try store.setSelection(change.group, to: change.before)
                    guard try store.currentSelection(change.group) == change.before else {
                        unresolved.append(change.group)
                        continue
                    }
                }
            } catch {
                unresolved.append(change.group)
            }
        }
        if !unresolved.isEmpty {
            throw RollbackError(groups: unresolved)
        }
    }

    do {
        for change in changes {
            guard try store.currentSelection(change.group) == change.before else {
                throw GuardError("代理组在测速时已变更，取消本次切换。")
            }
        }
        for change in changes {
            guard enabled(), try store.currentSelection(change.group) == change.before else {
                throw GuardError("自动切换已取消或代理组已变更。")
            }
            attempted.append(change)
            try store.setSelection(change.group, to: change.after)
            guard try store.currentSelection(change.group) == change.after else {
                throw GuardError("Mihomo 未确认节点选择。")
            }
        }
        if enabled(), try verify(), enabled() {
            for change in changes {
                guard try store.currentSelection(change.group) == change.after else {
                    throw GuardError("复检期间代理组已变更。")
                }
            }
            return true
        }
    } catch {
        try rollback()
        throw error
    }
    try rollback()
    return false
}
