import Foundation

struct Settings: Equatable {
    var address = ""
    var secret = ""
    var group = ""
    var automatic = false
    var guardCompanyClaude = false
    var intranetURL = ""
    var allowed: [String: Set<String>] = [:]
}

final class MonitorControls {
    private let lock = NSLock()
    private var settings: Settings
    private var revision = 0
    private var running = true

    init(_ settings: Settings) { self.settings = settings }

    func read() -> (settings: Settings, revision: Int, running: Bool) {
        lock.lock()
        defer { lock.unlock() }
        return (settings, revision, running)
    }

    func update(_ value: Settings, running: Bool) {
        lock.lock()
        defer { lock.unlock() }
        guard value != settings || running != self.running else { return }
        settings = value
        self.running = running
        revision += 1
    }

    func matches(_ value: Int, requireAutomatic: Bool = false) -> Bool {
        let snapshot = read()
        return snapshot.running && snapshot.revision == value && (!requireAutomatic || snapshot.settings.automatic)
    }
}

enum NodeDelay {
    case failed
    case measured(Int)
}

/// 当前工作方式。
enum Plan: Equatable {
    /// 正在确认直连与控制器状态。
    case connecting
    /// Wi-Fi 直连五站全通：只做实时监测，不碰节点、不碰代理。
    case directReady
    /// 直连不通且未打开「自动优选」：只做实时监测。
    case directBlocked
    /// 直连不通 + 自动优选：已接管 Clash（rule 模式 + 系统代理）并按需换节点。
    case takeover
    /// 自动优选被暂停（回退失败等）。
    case suspended

    var label: String {
        switch self {
        case .connecting: return "正在确认线路…"
        case .directReady: return "Wi-Fi 直连可用 · 仅监测"
        case .directBlocked: return "直连不通 · 仅监测"
        case .takeover: return "自动优选 · 已接管 Clash 代理"
        case .suspended: return "自动优选已暂停"
        }
    }
}

struct MonitorStatus {
    var version: String?
    var address: String?
    var group: String?
    var groups: [String] = []
    var current: String?
    var sites: [Service: SiteResult] = [:]
    var antigravity: AntigravityHealth.Status = .unverified
    var antigravityGroup: String?
    var region: ExitRegion?
    var nodes: [String] = []
    var writable: Set<String> = []
    var delays: [String: NodeDelay] = [:]
    var scanned: Date?
    var checked: Date?
    var companyClaude: String?
    var detail = "正在连接 Clash…"
    var switched: String?
    var suspendAutomatic = false

    // 直连（绕过 Clash）实时状态
    var plan: Plan = .connecting
    var link: String?
    var directSites: [Service: SiteResult] = [:]
    var directRegion: ExitRegion?
    var directStreak = 0
    var proxyEngaged = false
    var notes: [String] = []

    var directPassed: Bool {
        !directSites.isEmpty && directSites.count == Service.allCases.count
            && directSites.values.allSatisfy(\.passed)
    }

    var healthy: Bool {
        sites.count == Service.allCases.count && sites.values.allSatisfy(\.passed) && antigravity != .regionRejected
            && antigravity != .unattributedRejection
    }
}

/// 测试接缝：隔离演练时关掉真实直连探测与系统代理接管，并可替换站点探测实现。
struct MonitorOptions {
    var directProbe = true
    var proxyTakeover = true
    var probeAll: ([Service], String) -> [Service: SiteResult] = { SiteResult.probeAll($0, proxy: $1) }
    var googleProbe: ((String) -> SiteResult)? = GoogleExit.proxyProbe
    var region: ([String], String) -> ExitRegion? = { SiteResult.region(urls: $0, proxy: $1) }
    var modelReachable: (String) -> Bool = { SiteResult.antigravityReachable(proxy: $0) }
}

final class Monitor {
    var publish: (MonitorStatus) -> Void = { _ in }

    private var status = MonitorStatus()
    private var previousFailure = Set<Service>()
    private var rejected: [String: [String: TimeInterval]] = [:]
    private var nextAttempt: [String: TimeInterval] = [:]
    private var lastContext: Context?
    private var lastCurrent: String?
    private var googleCache: (address: String, note: String?, expires: TimeInterval)?
    private var switchBlocked = false
    private var blockedRevision: Int?
    private let controls: MonitorControls
    private let antigravityLog: AntigravityLog
    private let options: MonitorOptions
    private var antigravityHealth = AntigravityHealth()
    private var modelRoute: ModelRoute?
    private var monitoredRevision: Int?
    private var gate = DirectGate()
    private let dnsCache = ResolveCache()
    private let takeover = ClashTakeover()

    private struct Context: Equatable {
        let controller: ControllerAddress
        let group: String
        let mode: String
        let nodes: [String]
    }

    private struct ModelRoute: Equatable {
        let group: String
        let node: String
    }

    init(_ controls: MonitorControls, antigravityLog: AntigravityLog = AntigravityLog(),
         options: MonitorOptions = MonitorOptions()) {
        self.controls = controls
        self.antigravityLog = antigravityLog
        self.options = options
    }

    /// 退出或关闭自动优选时调用：把 Clash 恢复到接管前的状态。
    @discardableResult
    func releaseProxy() -> [String] {
        guard options.proxyTakeover else { return [] }
        let settings = controls.read().settings
        let api = try? Mihomo.connect(to: settings.address, secret: settings.secret).0
        let notes = takeover.release(api: api)
        status.proxyEngaged = takeover.active
        if !notes.isEmpty { status.notes = notes }
        return notes
    }

    /// 启动时调用：上次进程被强杀或崩溃可能留下未还原的接管状态，这里补做还原。
    @discardableResult
    func recoverTakeover() -> [String] {
        guard options.proxyTakeover, takeover.active else { return [] }
        return releaseProxy()
    }

    func run(scanOnly: Bool = false, readOnly: Bool = false) {
        let snapshot = controls.read()
        guard snapshot.running else { return }
        if monitoredRevision != snapshot.revision {
            monitoredRevision = snapshot.revision
            resetAntigravity()
        }
        if blockedRevision != snapshot.revision { switchBlocked = false }
        let settings = snapshot.settings
        let active = { self.controls.matches(snapshot.revision) }
        let enabled = { self.controls.matches(snapshot.revision, requireAutomatic: true) && !self.switchBlocked }
        status.switched = nil
        status.suspendAutomatic = false
        status.notes = []
        let intranet = settings.guardCompanyClaude
            ? IntranetGuard.check(address: settings.intranetURL, repair: !readOnly) : nil
        guard active() else { return }
        status.companyClaude = intranet

        do {
            let (api, version) = try Mihomo.connect(to: settings.address, secret: settings.secret)
            var config = try api.config()
            var mode = config.mode?.lowercased() ?? ""
            let topology = try api.topology()
            var routes = try api.routes(mode: mode)
            let group = settings.group.isEmpty ? routes.recommendedGroup(in: topology) : settings.group
            status.version = version
            status.address = api.address.name
            let groups = topology.selectableGroups
            status.groups = groups
            guard let group, groups.contains(group) else {
                resetContext()
                status.group = group
                status.detail = "请选择含有实际节点的代理策略组。"
                publish(status)
                return
            }

            let nodes = topology.leaves(of: group)
            let context = Context(controller: api.address, group: group, mode: mode, nodes: nodes)
            if context != lastContext {
                resetContext()
                lastContext = context
            }
            let current = topology.current(in: group)
            if lastCurrent != current {
                googleCache = nil
                previousFailure.removeAll()
                lastCurrent = current
            }
            status.group = group
            status.current = current
            status.nodes = nodes
            status.writable = Set(nodes.filter { topology.path(from: group, to: $0) != nil })
            let observedMode = mode
            var modelRepeated = checkModelRoute(api: api, routes: routes, topology: topology)

            // 1) 直连实时探测（绕过 Clash TUN / 系统代理）
            let direct = checkDirect(api: api, mode: mode)
            guard active() else { return }
            let directOK = gate.update(allPassed: directPassed(direct))
            status.directSites = direct.sites
            status.directRegion = direct.region
            status.directStreak = gate.streak
            status.link = direct.link
            status.proxyEngaged = takeover.active

            // 2) 决定工作方式
            if directOK, !readOnly {
                status.plan = .directReady
                if takeover.active {
                    let notes = takeover.release(api: api)
                    status.proxyEngaged = takeover.active
                    status.notes = notes
                }
                // 仅监测：代理列留空（未走代理），主状态显示直连结果
                status.sites = [:]
                status.region = nil
                status.checked = Date()
                status.detail = "Wi-Fi 直连五站全通 · 仅监测，不切换节点"
                publish(status)
                return
            }
            if scanOnly {
                status.plan = settings.automatic ? .takeover : .directBlocked
                status.sites = [:]
                status.region = nil
                status.checked = Date()
                status.detail = "正在测速 · \(status.nodes.count) 个节点"
                publish(status)
                _ = scan(api: api, active: active)
                if active() {
                    status.detail = "节点测速完成 · \(status.nodes.count) 个节点"
                    publish(status)
                }
                return
            }
            guard settings.automatic || readOnly else {
                status.plan = .directBlocked
                if takeover.active {
                    let notes = takeover.release(api: api)
                    status.proxyEngaged = takeover.active
                    status.notes = notes
                }
                status.sites = [:]
                status.region = nil
                status.checked = Date()
                status.detail = "直连未全通 · 仅监测（打开「自动优选」可自动连接 Clash 代理）"
                publish(status)
                return
            }

            // 3) 直连不通 + 自动优选：接管 Clash 代理
            if !readOnly, options.proxyTakeover {
                do {
                    let notes = try takeover.engage(api: api, config: config, currentMode: mode)
                    status.proxyEngaged = takeover.active
                    if !notes.isEmpty {
                        status.notes = notes
                        status.detail = notes.joined(separator: " · ")
                        publish(status)
                    }
                    config = try api.config()
                    mode = config.mode?.lowercased() ?? ""
                    routes = try api.routes(mode: mode)
                    if mode != observedMode {
                        modelRepeated = checkModelRoute(api: api, routes: routes, topology: try api.topology())
                    }
                } catch {
                    status.plan = .suspended
                    status.detail = "无法接管 Clash 代理：\(error.localizedDescription)"
                    publish(status)
                    return
                }
            }
            status.plan = .takeover
            if readOnly {
                // 只读检测不接管代理，标签按实际状态给出
                status.plan = directPassed(direct) ? .directReady : (settings.automatic ? .takeover : .directBlocked)
            }
            status.directSites = direct.sites
            status.directRegion = direct.region
            guard active() else { return }

            guard let proxy = config.probeProxy else {
                status.sites = [:]
                status.region = nil
                status.checked = nil
                status.detail = "Clash 未提供本地 HTTP 或 SOCKS 代理端口。"
                publish(status)
                return
            }
            let report = check(proxy: proxy, routes: routes, allowCache: !readOnly && current != nil)
            guard active() else { return }
            update(report)
            if readOnly, modelRoute != nil, status.antigravity == .unverified, options.modelReachable(proxy) {
                status.antigravity = .awaitingResponse
            }
            let failures = Set(report.sites.filter { !$0.value.passed }.keys)
            let repeated = !previousFailure.intersection(failures).isEmpty
            previousFailure = failures
            let siteSummary = failures.isEmpty ? "五站均可达" : "异常站点：\(labels(for: failures))"
            status.detail = siteSummary
            publish(status)
            guard !readOnly, enabled(), repeated || modelRepeated else { return }
            guard mode == "rule" || mode == "global" else { return }
            let offGroup = failures.filter { site in
                let knownRoutes = site.urls.compactMap { routes.group(for: $0) }
                return knownRoutes.count == site.urls.count
                    && !knownRoutes.contains { topology.routesThrough(group, startingAt: $0) }
            }
            let now = ProcessInfo.processInfo.systemUptime
            let splitGeminiRoutes = failures.contains(.gemini) && !routes.geminiUsesSingleGroup
            let siteDue = repeated && !splitGeminiRoutes && offGroup.isEmpty && current != nil
                && now >= nextAttempt[group, default: 0]
                && (mode != "global" || group == "GLOBAL")
            let modelDue = modelRepeated && modelRoute.map { now >= nextAttempt[$0.group, default: 0] } == true
            let modelOnly = modelDue
            if !siteDue && !modelDue && repeated {
                if splitGeminiRoutes {
                    status.detail = "Gemini 分流不一致 · 检查网页、登录和后台域名规则"
                    publish(status)
                } else if !offGroup.isEmpty {
                    status.detail = "异常站点使用其他策略组：\(labels(for: offGroup))"
                    publish(status)
                }
            }
            guard siteDue || modelDue,
                  let targetGroup = modelOnly ? modelRoute?.group : group,
                  let targetNode = modelOnly ? modelRoute?.node : current else { return }
            let targetNodes = topology.leaves(of: targetGroup)
            let affectsModel = modelRoute.map { topology.routesThrough(targetGroup, startingAt: $0.group) } ?? false
            nextAttempt[targetGroup] = now + 45
            var excluded = rejected[targetGroup, default: [:]].filter { $0.value > now }
            let allowlist = settings.allowed[targetGroup]
            let available = Set(targetNodes.filter { name in
                name != targetNode && topology.path(from: targetGroup, to: name, allowURLTest: modelOnly) != nil
                    && excluded[name] == nil && allowlist?.contains(name) != false
            })
            let ranked: [String]
            if modelOnly {
                status.detail = "正在检测 Antigravity 候选 · \(targetGroup)"
                publish(status)
                let availableNodes = targetNodes.filter { available.contains($0) }
                let times = parallelMap(availableNodes) { enabled() ? api.antigravityDelay(node: $0) : nil }
                ranked = rank(availableNodes, by: times)
            } else {
                ranked = scan(api: api, active: enabled).filter { available.contains($0) }
            }
            defer { rejected[targetGroup] = excluded }

            var writesStarted = false
            do {
                for name in ranked.prefix(6) {
                    guard enabled() else { return }
                    if !modelOnly {
                        let candidateTests = parallelMap(Service.allCases) {
                            enabled() ? api.delay(node: name, service: $0) : nil
                        }
                        guard candidateTests.allSatisfy({ $0 != nil }) else {
                            excluded[name] = ProcessInfo.processInfo.systemUptime + 45
                            continue
                        }
                    }
                    guard enabled() else { return }
                    if modelOnly, !writesStarted, !checkAntigravity(api: api, group: targetGroup, node: targetNode) {
                        status.detail = siteSummary
                        publish(status)
                        return
                    }
                    let fresh = try api.topology()
                    guard fresh.current(in: targetGroup) == targetNode, fresh.leaves(of: targetGroup) == targetNodes,
                          try api.config().mode?.lowercased() == mode else {
                        throw GuardError("节点、订阅或运行模式在测速时已变更。")
                    }
                    if modelOnly, try api.routes(mode: mode).group(for: AntigravityLogParser.endpoint) != targetGroup {
                        throw GuardError("Antigravity 分流规则在测速时已变更。")
                    }
                    guard let path = fresh.path(from: targetGroup, to: name, allowURLTest: modelOnly),
                          !path.isEmpty else { continue }
                    var confirmed: Report?
                    writesStarted = true
                    let accepted = try trySelection(path, store: api, enabled: enabled) {
                        let result = modelOnly && targetGroup != group ? nil : check(proxy: proxy, routes: try api.routes(mode: mode))
                        let passed = result.map {
                            $0.sites.count == Service.allCases.count && $0.sites.values.allSatisfy(\.passed)
                        } ?? true
                        let modelPassed = !modelOnly || self.options.modelReachable(proxy)
                        guard try api.topology().current(in: targetGroup) == name else {
                            if modelOnly, fresh.proxies[targetGroup]?.urlTestSelection != nil { return false }
                            throw GuardError("Mihomo 未确认当前实际节点，或代理组刚刚被手动切换。")
                        }
                        if passed && modelPassed { confirmed = result }
                        return passed && modelPassed
                    }
                    if accepted {
                        if let confirmed { update(confirmed) }
                        if targetGroup == group {
                            status.current = name
                            lastCurrent = name
                            previousFailure.removeAll()
                        }
                        if affectsModel {
                            if modelOnly { excluded[targetNode] = ProcessInfo.processInfo.systemUptime + 900 }
                            resetAntigravity()
                            if let oldRoute = modelRoute { modelRoute = ModelRoute(group: oldRoute.group, node: name) }
                            if modelOnly {
                                antigravityHealth.awaitResponse(at: ProcessInfo.processInfo.systemUptime)
                                status.antigravity = .awaitingResponse
                                nextAttempt[targetGroup] = nil
                            }
                        }
                        status.detail = modelOnly ? "Antigravity 已换节点 · 等待模型请求" : "已切换并通过五站复检"
                        status.switched = name
                        publish(status)
                        return
                    }
                    excluded[name] = ProcessInfo.processInfo.systemUptime + 600
                    if affectsModel { _ = antigravityLog.read(skipExisting: true) }
                }
                guard enabled() else { return }
                status.detail = writesStarted ? "候选复检未通过，已恢复原节点"
                    : (modelOnly ? "暂无 Antigravity 接口可达的候选节点" : "暂无五站均可用的候选节点")
                publish(status)
            } catch {
                if writesStarted && affectsModel { resetAntigravity() }
                status.detail = error.localizedDescription
                if error is RollbackError {
                    switchBlocked = true
                    blockedRevision = snapshot.revision
                    status.suspendAutomatic = true
                    status.plan = .suspended
                    status.current = try? api.topology().current(in: group)
                }
                publish(status)
            }
        } catch {
            resetContext()
            status = MonitorStatus(companyClaude: intranet, detail: "等待控制器 · \(error.localizedDescription)")
            if active() { publish(status) }
        }
    }

    private typealias Report = (sites: [Service: SiteResult], region: ExitRegion?)
    private typealias DirectReport = (sites: [Service: SiteResult], region: ExitRegion?, link: String?)

    /// 直连探测：五站 + 出口地区，全部绕过 Clash。
    ///
    /// 探测把源地址绑定到物理网卡并用 `--resolve` 指向真实 A 记录，因此走的是
    /// 网卡作用域路由（`route -n get -ifscope en0 default`），mihomo 的 TUN 看不到这些连接，
    /// 探测到的出口 IP 就是 Wi-Fi 自己的出口，与 Clash 模式无关。
    private func checkDirect(api: Mihomo, mode: String) -> DirectReport {
        guard options.directProbe, let link = DirectLink.current() else {
            return ([:], nil, nil)
        }
        _ = mode
        let cache = dnsCache
        let services = Service.allCases
        // 先一次性并发解析全部主机（跨轮次有 TTL 缓存，稳态下不再等待 DNS）
        cache.prefetch(DirectLink.hosts(for: services), using: link, mihomo: api)
        let lookup: (String) -> [String] = { cache.resolve($0, using: link, mihomo: api) }
        // 站点探测与出口查询并发进行，整轮耗时只等于一次超时
        let pair = parallelMap([0, 1]) { index -> ([Service: SiteResult], ExitRegion?) in
            index == 0 ? (link.probeAll(services, resolve: lookup), nil) : ([:], link.region(resolve: lookup))
        }
        let region = pair[1].1
        var sites = pair[0].0
        sites[.gemini] = sites[.gemini]?.validatingGemini(region: region)
        return (sites, region, "\(link.interface) · \(link.address)")
    }

    private func directPassed(_ report: DirectReport) -> Bool {
        report.sites.count == Service.allCases.count && report.sites.values.allSatisfy(\.passed)
    }

    private func checkModelRoute(api: Mihomo, routes: Routes, topology: Topology) -> Bool {
        let group = routes.group(for: AntigravityLogParser.endpoint)
        let target = group.flatMap { group in topology.current(in: group).map { ModelRoute(group: group, node: $0) } }
        if target != modelRoute {
            modelRoute = target
            resetAntigravity()
        }
        status.antigravityGroup = group
        guard let target else { return false }
        return checkAntigravity(api: api, group: target.group, node: target.node)
    }

    private func checkAntigravity(api: Mihomo, group: String, node: String) -> Bool {
        let now = Date()
        let uptime = ProcessInfo.processInfo.systemUptime
        let recent = antigravityLog.read(now: now).filter {
            let age = now.timeIntervalSince($0.date)
            return age >= -2 && age <= 300
        }
        let onCurrentNode = !recent.isEmpty && api.antigravityUses(group: group, node: node)
        for observation in recent {
            let age = max(0, now.timeIntervalSince(observation.date))
            antigravityHealth.record(observation.event, at: uptime - age, onCurrentNode: onCurrentNode)
        }
        status.antigravity = antigravityHealth.status(at: uptime)
        return antigravityHealth.shouldSwitch(at: uptime)
    }

    private func resetAntigravity() {
        antigravityHealth.reset()
        status.antigravity = .unverified
        _ = antigravityLog.read(skipExisting: true)
    }

    private func check(proxy: String, routes: Routes, allowCache: Bool = false) -> Report {
        let now = ProcessInfo.processInfo.systemUptime
        let cached = allowCache && (googleCache?.expires ?? 0) > now
        let services = Service.allCases.filter { $0 != .gemini || cached || options.googleProbe == nil }
        let pair = parallelMap([0, 1]) { index -> ([Service: SiteResult], ExitRegion?) in
            if index == 1 { return ([:], self.options.region(routes.traceURLs, proxy)) }
            if cached || self.options.googleProbe == nil { return (self.options.probeAll(services, proxy), nil) }
            let both = parallelMap([0, 1]) { i -> [Service: SiteResult] in
                i == 0 ? self.options.probeAll(services, proxy) : [.gemini: self.options.googleProbe?(proxy)].compactMapValues { $0 }
            }
            return (both[0].merging(both[1]) { _, new in new }, nil)
        }
        let region = pair[1].1
        var sites = pair[0].0
        // 只复用同一节点、同一公网 IP 的成功结果。切换候选与命令行诊断始终实测。
        if cached, let probe = options.googleProbe {
            if let region, region.address == googleCache?.address, let web = sites[.gemini], web.passed {
                sites[.gemini] = SiteResult(milliseconds: web.milliseconds, note: googleCache?.note)
            } else {
                sites[.gemini] = probe(proxy)
                googleCache = nil
            }
        }
        sites[.gemini] = sites[.gemini]?.validatingGemini(
            region: region, routesAligned: routes.geminiUsesSingleGroup)
        if !cached, allowCache, let region, let result = sites[.gemini], result.passed {
            googleCache = (region.address, result.note, now + 90)
        } else if !allowCache || sites[.gemini]?.passed != true {
            googleCache = nil
        }
        return (sites, region)
    }

    private func update(_ report: Report) {
        status.sites = report.sites
        status.region = report.region
        status.checked = Date()
    }

    private func scan(api: Mihomo, active: () -> Bool) -> [String] {
        status.detail = "正在测速 · \(status.nodes.count) 个节点"
        publish(status)
        let nodes = status.nodes
        let times = parallelMap(nodes, limit: 12) { active() ? api.delay(node: $0, service: .google) : nil }
        guard active() else { return [] }
        for (name, time) in zip(nodes, times) {
            status.delays[name] = time.map(NodeDelay.measured) ?? .failed
        }
        status.scanned = Date()
        return rank(nodes, by: times)
    }

    private func rank(_ nodes: [String], by delays: [Int?]) -> [String] {
        let passed = zip(nodes, delays).compactMap { name, time in time.map { (name, $0) } }
        return passed.sorted { lhs, rhs in
            lhs.1 == rhs.1 ? lhs.0 < rhs.0 : lhs.1 < rhs.1
        }.map(\.0)
    }

    private func labels(for failures: Set<Service>) -> String {
        Service.allCases.filter { failures.contains($0) }.map(\.rawValue).joined(separator: "、")
    }

    private func resetContext() {
        googleCache = nil
        dnsCache.flush()
        lastContext = nil
        lastCurrent = nil
        previousFailure.removeAll()
        rejected.removeAll()
        nextAttempt.removeAll()
        modelRoute = nil
        status.antigravityGroup = nil
        status.current = nil
        status.sites = [:]
        status.region = nil
        status.nodes = []
        status.writable = []
        status.delays = [:]
        status.scanned = nil
        status.checked = nil
        resetAntigravity()
    }
}
