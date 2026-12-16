import Foundation

/// 系统 HTTP / HTTPS / SOCKS 代理开关（按网络服务）。
enum SystemProxy {
    struct Service {
        let name: String
        let device: String
    }

    struct State: Equatable {
        var web: Bool
        var secure: Bool
        var socks: Bool
        var server: String
        var port: Int

        var anyEnabled: Bool { web || secure || socks }

        var dictionary: [String: Any] {
            ["web": web, "secure": secure, "socks": socks, "server": server, "port": port]
        }

        init(web: Bool, secure: Bool, socks: Bool, server: String, port: Int) {
            self.web = web
            self.secure = secure
            self.socks = socks
            self.server = server
            self.port = port
        }

        init?(_ dictionary: [String: Any]) {
            guard let web = dictionary["web"] as? Bool, let secure = dictionary["secure"] as? Bool,
                  let socks = dictionary["socks"] as? Bool, let server = dictionary["server"] as? String,
                  let port = dictionary["port"] as? Int else { return nil }
            self.init(web: web, secure: secure, socks: socks, server: server, port: port)
        }
    }

    static let tool = "/usr/sbin/networksetup"

    /// 网络服务优先级及其承载的设备（解析 `listnetworkserviceorder`）。
    ///
    /// 输出形如：
    /// ```
    /// (1) Wi-Fi
    /// (Hardware Port: Wi-Fi, Device: en0)
    /// ```
    /// 注意硬件行本身也以 `(` 开头，必须先判定它，否则设备名会全部解析成空
    /// （曾导致 services() 返回 0，自动优选接管时根本不开系统代理）。
    static func serviceOrder() -> [(name: String, device: String)] {
        parseServiceOrder(Shell.run(tool, ["-listnetworkserviceorder"]).text)
    }

    /// 纯函数解析，便于测试。
    static func parseServiceOrder(_ text: String) -> [(name: String, device: String)] {
        var result: [(name: String, device: String)] = []
        for raw in text.split(whereSeparator: \.isNewline) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            guard line.hasPrefix("(") else { continue }
            if line.hasPrefix("(Hardware Port:") {
                guard !result.isEmpty, let device = device(in: line), !device.isEmpty else { continue }
                result[result.count - 1].device = device
            } else if line.contains(")") {
                // 禁用服务带前缀 "*"，去掉后才是 networksetup 认识的服务名
                let name = line.drop(while: { $0 != ")" }).dropFirst().trimmingCharacters(in: .whitespaces)
                result.append((name.hasPrefix("*") ? String(name.dropFirst()) : name, ""))
            }
        }
        return result
    }

    /// 从 `(Hardware Port: Wi-Fi, Device: en0)` 里取 `en0`。
    private static func device(in line: String) -> String? {
        guard let range = line.range(of: "Device:") else { return nil }
        let value = line[range.upperBound...]
            .trimmingCharacters(in: CharacterSet(charactersIn: " )"))
        return value.isEmpty ? nil : value
    }

    static func services() -> [Service] {
        serviceOrder().filter { !$0.device.isEmpty }.map { Service(name: $0.name, device: $0.device) }
    }

    static func state(_ service: String) -> State {
        let web = read(service, "-getwebproxy")
        let secure = read(service, "-getsecurewebproxy")
        let socks = read(service, "-getsocksfirewallproxy")
        let reference = [web, secure, socks].first { !$0.server.isEmpty && $0.port != 0 } ?? web
        return State(web: web.enabled, secure: secure.enabled, socks: socks.enabled,
                     server: reference.server, port: reference.port)
    }

    private static func read(_ service: String, _ command: String) -> (enabled: Bool, server: String, port: Int) {
        let text = Shell.run(tool, [command, service]).text
        return (Shell.field("Enabled:", in: text) == "Yes",
                Shell.field("Server:", in: text) ?? "",
                Int(Shell.field("Port:", in: text) ?? "") ?? 0)
    }

    @discardableResult
    static func enable(_ service: String, port: Int) -> Bool {
        guard (1...65535).contains(port) else { return false }
        let host = "127.0.0.1"
        return [
            ["-setwebproxy", service, host, String(port)],
            ["-setsecurewebproxy", service, host, String(port)],
            ["-setsocksfirewallproxy", service, host, String(port)],
            ["-setwebproxystate", service, "on"],
            ["-setsecurewebproxystate", service, "on"],
            ["-setsocksfirewallproxystate", service, "on"]
        ].allSatisfy { Shell.run(tool, $0).status == 0 }
    }

    @discardableResult
    static func disable(_ service: String) -> Bool {
        [
            ["-setwebproxystate", service, "off"],
            ["-setsecurewebproxystate", service, "off"],
            ["-setsocksfirewallproxystate", service, "off"]
        ].allSatisfy { Shell.run(tool, $0).status == 0 }
    }

    /// 把三个开关逐项还原到指定状态。
    @discardableResult
    static func restore(_ service: String, to state: State) -> Bool {
        guard state.anyEnabled, state.port != 0, !state.server.isEmpty else { return disable(service) }
        let host = state.server
        var ok = true
        ok = Shell.run(tool, ["-setwebproxy", service, host, String(state.port)]).status == 0 && ok
        ok = Shell.run(tool, ["-setsecurewebproxy", service, host, String(state.port)]).status == 0 && ok
        ok = Shell.run(tool, ["-setsocksfirewallproxy", service, host, String(state.port)]).status == 0 && ok
        ok = Shell.run(tool, ["-setwebproxystate", service, state.web ? "on" : "off"]).status == 0 && ok
        ok = Shell.run(tool, ["-setsecurewebproxystate", service, state.secure ? "on" : "off"]).status == 0 && ok
        ok = Shell.run(tool, ["-setsocksfirewallproxystate", service, state.socks ? "on" : "off"]).status == 0 && ok
        return ok
    }
}

/// 代理接管状态机：只在「自动优选」开启且 Wi-Fi 直连不通时把流量交给 Clash。
///
/// 接管动作：mihomo 从 direct 切到 rule、把系统代理指向本机 Mixed 端口。
/// 关闭「自动优选」或退出应用时恢复原状（mode、系统代理开关）。
///
/// 接管前的原始状态会写进 UserDefaults：进程被强杀或崩溃后，下次启动
/// 能据此把 Clash 和系统代理还原，不会把 rule 模式永远留在那里。
final class ClashTakeover {
    private static let modeKey = "takeover.mode"
    private static let servicesKey = "takeover.services"
    /// 无 bundle 的命令行进程（如测试、--check）用 UserDefaults.standard 会落到 run.plist，
    /// 必须显式指定域，才能和 .app 共享同一份接管状态。
    static let domain = "com.cgifm.clash-guard.macos"

    private let defaults: UserDefaults
    private var mode: String?
    private var services: [String: SystemProxy.State] = [:]

    init(defaults: UserDefaults? = nil) {
        let store = defaults ?? UserDefaults(suiteName: Self.domain) ?? .standard
        self.defaults = store
        mode = store.string(forKey: Self.modeKey)
        if let stored = store.dictionary(forKey: Self.servicesKey) as? [String: [String: Any]] {
            services = stored.compactMapValues(SystemProxy.State.init)
        }
    }

    var active: Bool { mode != nil }

    private func persist() {
        if let mode {
            defaults.set(mode, forKey: Self.modeKey)
            defaults.set(services.mapValues(\.dictionary), forKey: Self.servicesKey)
        } else {
            defaults.removeObject(forKey: Self.modeKey)
            defaults.removeObject(forKey: Self.servicesKey)
        }
        // 崩溃场景下不能依赖 cfprefsd 的延迟落盘，这里强制刷一次
        defaults.synchronize()
    }

    /// 记录当前状态并接管，返回本次实际改动。
    func engage(api: Mihomo, config: CoreConfig, currentMode: String) throws -> [String] {
        guard let port = config.httpProxyPort else {
            throw GuardError("Clash 未提供本地 HTTP / Mixed 代理端口，无法接管系统代理。")
        }
        if mode == nil {
            mode = currentMode
            for service in SystemProxy.services() { services[service.name] = SystemProxy.state(service.name) }
            persist()
        }
        var notes: [String] = []
        if currentMode != "rule" {
            try api.setMode("rule")
            notes.append("Clash 模式 \(currentMode) → rule")
        }
        for name in takeoverServices() {
            let state = SystemProxy.state(name)
            if state.web && state.secure && state.socks && state.server == "127.0.0.1" && state.port == port { continue }
            if SystemProxy.enable(name, port: port) {
                notes.append("系统代理已开启 · \(name) → 127.0.0.1:\(port)")
            } else {
                notes.append("系统代理开启失败 · \(name)")
            }
        }
        return notes
    }

    /// 恢复接管前的状态，返回恢复说明。
    @discardableResult
    func release(api: Mihomo?) -> [String] {
        guard let mode else { return [] }
        var notes: [String] = []
        if let api {
            let now = (try? api.config().mode?.lowercased()) ?? nil
            if now != mode {
                do {
                    try api.setMode(mode)
                    notes.append("Clash 模式恢复为 \(mode)")
                } catch {
                    notes.append("Clash 模式恢复失败：\(error.localizedDescription)")
                }
            }
        }
        for (name, state) in services where SystemProxy.state(name) != state {
            if SystemProxy.restore(name, to: state) {
                notes.append(state.anyEnabled ? "系统代理已恢复原状 · \(name)" : "系统代理已关闭 · \(name)")
            } else {
                notes.append("系统代理恢复失败 · \(name)")
            }
        }
        self.mode = nil
        services.removeAll()
        persist()
        return notes
    }

    /// 供测试与诊断使用：当前会被接管的服务名。
    func takeoverTargets() -> [String] { takeoverServices() }

    /// 只接管当前真正承载流量的物理网络服务。
    ///
    /// 不能用 `ifconfig -l` 判断活跃——它列出所有接口（含未连接的 en7、bridge0），
    /// 会给没在用的网卡也写上代理。这里以默认路由的出口网卡为准，解析不到时
    /// 退化为「有 IPv4 地址的物理网卡」。
    private func takeoverServices() -> [String] {
        let services = SystemProxy.services()
        if let primary = Shell.field("interface:", in: Shell.run("/sbin/route", ["-n", "get", "default"]).text),
           let match = services.first(where: { $0.device == primary }) {
            return [match.name]
        }
        return services.compactMap { service in
            guard !service.name.hasPrefix("Tailscale"), !service.name.hasPrefix("Thunderbolt") else { return nil }
            let address = Shell.run("/usr/sbin/ipconfig", ["getifaddr", service.device]).text
                .trimmingCharacters(in: .whitespacesAndNewlines)
            return DirectLink.isIPv4(address) ? service.name : nil
        }
    }
}
