import Foundation

func expect(_ condition: @autoclosure () -> Bool, _ message: String) {
    if !condition() {
        FileHandle.standardError.write(Data("失败：\(message)\n".utf8))
        exit(1)
    }
}

func proxy(_ type: String, _ now: String? = nil, _ all: [String]? = nil) -> Proxy {
    Proxy(type: type, now: now, all: all)
}

let topology = Topology(proxies: [
    "入口": proxy("Selector", "旧节点", ["旧节点", "中转", "自动", "剩余流量 1GB", "DIRECT"]),
    "中转": proxy("Selector", "当前备选", ["入口", "当前备选", "新节点/A"]),
    "自动": proxy("URLTest", "只读节点", ["只读节点"]),
    "旧节点": proxy("Trojan"),
    "当前备选": proxy("Trojan"),
    "新节点/A": proxy("Vless"),
    "只读节点": proxy("Trojan"),
    "剩余流量 1GB": proxy("Shadowsocks"),
    "DIRECT": proxy("Direct"),
])
expect(topology.leaves(of: "入口") == ["旧节点", "当前备选", "新节点/A", "只读节点"],
       "递归展开策略组，应去重并排除伪节点及 DIRECT")
expect(topology.path(from: "入口", to: "只读节点") == nil, "自动组不能作为可写的嵌套组")
expect(topology.path(from: "入口", to: "新节点/A") == [
    Change(group: "中转", before: "当前备选", after: "新节点/A"),
    Change(group: "入口", before: "旧节点", after: "中转")
], "嵌套选择按从内到外的顺序应用")
expect(topology.current(in: "中转") == "当前备选", "解析当前真实节点")
expect(Service.claude.accepts(code: 403, challenge: true), "Claude 的 Cloudflare 挑战可视作连通")
expect(!Service.claude.accepts(code: 403, challenge: false), "普通 Claude 403 应视作失败")
expect(Service.chatGPT.accepts(code: 401, challenge: false), "ChatGPT 未登录 401 应视作连通")
expect(!Service.google.accepts(code: 200, challenge: false), "Google 生成 204 端点不接受 200")
expect(ExitRegion(trace: "loc=CN\nip=203.0.113.9\n")?.geminiAllowed == false, "个人版 Gemini 地区限制")
expect(ExitRegion(trace: "loc=HK\nip=203.0.113.9\n")?.geminiAllowed == true, "香港可使用 Gemini 网页版")
expect(ExitRegion(trace: "loc=MM\nip=203.0.113.9\n")?.geminiAllowed == true, "Google 当前支持缅甸")
expect(ExitRegion(trace: "loc=CN\n") == nil, "不完整 trace 不用于地区判定")
expect(ExitRegion(trace: "loc=ZZ\nip=203.0.113.9\n")?.geminiAllowed == false, "未知地区不进入候选")
expect(ExitRegion(trace: "loc=JP\nip=203.0.113.9\n")?.geminiAllowed == true, "日本在支持名单")
expect(ExitRegion(trace: "loc=SG\nip=203.0.113.9\n")?.geminiAllowed == true, "新加坡在支持名单")
expect(!Service.gemini.accepts(code: 204, challenge: false), "Gemini 需要实际网页响应")
expect(encodedComponent("香港/ A?#") == "%E9%A6%99%E6%B8%AF%2F%20A%3F%23", "控制器路径须编码 Unicode 和保留字符")

final class Selections: SelectionStore {
    var values = ["入口": "旧节点", "中转": "当前备选"]
    var writes: [String] = []
    var failAfterWrite: String?

    func currentSelection(_ group: String) throws -> String? { values[group] }

    func setSelection(_ group: String, to node: String) throws {
        writes.append("\(group)=\(node)")
        values[group] = node
        if group == failAfterWrite {
            failAfterWrite = nil
            throw GuardError("写入后模拟断线")
        }
    }
}

let changes = topology.path(from: "入口", to: "新节点/A")!
do {
    let store = Selections()
    let accepted = try trySelection(changes, store: store, enabled: { true }) { false }
    expect(!accepted && store.values["入口"] == "旧节点" && store.values["中转"] == "当前备选",
           "站点复检失败时恢复原路径")
    expect(store.writes == ["中转=新节点/A", "入口=中转", "入口=旧节点", "中转=当前备选"],
           "回退应先改入口，再恢复子组")

    let healthy = try trySelection(changes, store: store, enabled: { true }) { true }
    expect(healthy && store.values["入口"] == "中转", "复检通过后保留选择")
} catch {
    fatalError("事务测试失败：\(error)")
}

let store = Selections()
store.failAfterWrite = "入口"
do {
    _ = try trySelection(changes, store: store, enabled: { true }) { true }
    fatalError("写入错误应报告给调用者")
} catch {
    expect(store.values["入口"] == "旧节点" && store.values["中转"] == "当前备选", "响应丢失后回滚已生效的写入")
}

let externallyChanged = Selections()
externallyChanged.values["入口"] = "手动选择"
do {
    _ = try trySelection(changes, store: externallyChanged, enabled: { true }) { true }
    fatalError("自动切换应取消")
} catch {
    expect(externallyChanged.writes.isEmpty, "测速期间手动切换后不得写入")
}

let routes = Routes(rules: [
    Rule(type: "Domain", payload: AntigravityLogParser.host, proxy: "中转", extra: nil),
    Rule(type: "DomainSuffix", payload: "chatgpt.com", proxy: "入口", extra: nil),
    Rule(type: "Domain", payload: "gemini.google.com", proxy: "入口", extra: nil),
    Rule(type: "DomainSuffix", payload: "claude.ai", proxy: "中转", extra: nil)
], mode: "rule")
expect(routes.recommendedGroup(in: topology) == "入口", "优先选择覆盖受监测站点最多的策略组")
expect(routes.group(for: AntigravityLogParser.endpoint) == "中转", "模型接口使用专属分流组")
expect(routes.traceURLs == ["https://chatgpt.com/cdn-cgi/trace"], "只使用同策略组的出口查询")
let geminiRules = ([GeminiWeb.page, GoogleExit.maps] + GeminiWeb.dependentURLs).map {
    Rule(type: "Domain", payload: URL(string: $0)!.host!, proxy: "入口", extra: nil)
}
expect(Routes(rules: geminiRules, mode: "rule").geminiUsesSingleGroup, "Gemini 相关请求共用策略组")
let conflictingRule = Rule(type: "Domain", payload: "geminiweb-pa.clients6.google.com", proxy: "中转", extra: nil)
expect(!Routes(rules: [conflictingRule] + geminiRules, mode: "rule").geminiUsesSingleGroup, "识别优先命中的后台分流冲突")
expect(!routes.geminiUsesSingleGroup, "无法确定相关域名去向时不确认 Gemini 分流")

let rejection = "ERROR: logging before google.Init: E1204 03:44:23.246758   34866 errorreport.go:282] agent executor error: generating and executing: transport error (InvalidArgument, HTTP 400): User location is not supported for the API use."
let repeatedLogLine = "E1204 03:44:23.254696   34866 errorreport.go:282] generating and executing: HTTP 400: User location is not supported for the API use."
let modelResponse = "I1209 17:56:26.027220   216284 http_helpers.go:816] URL: https://daily-cloudcode-pa.googleapis.com/v1internal:streamGenerateContent?alt=sse Trace: sample ResponseID: sample"
let modelParser = AntigravityLogParser()
expect(modelParser.event(in: rejection) == .regionRejected, "识别真实地区拒绝")
expect(modelParser.event(in: repeatedLogLine) == nil, "同一次错误的重复日志不得计入")
expect(modelParser.event(in: modelResponse.replacingOccurrences(of: "ResponseID: sample", with: "ResponseID: ")) == nil,
       "空响应 ID 不确认模型接口通过")
expect(modelParser.event(in: modelResponse.replacingOccurrences(of: "streamGenerateContent", with: "loadCodeAssist")) == nil,
       "非生成接口响应不确认模型接口通过")
expect(modelParser.event(in: modelResponse) == .response, "新版 Antigravity 无 Sonar 标记也能确认实际流式响应")
let rateLimit = "E1204 03:44:23.246758   34866 errorreport.go:282] agent executor error: generating and executing: HTTP 429: RATE_LIMIT_EXCEEDED"
expect(modelParser.event(in: rateLimit) == .rateLimited, "限流应单独提示")
var modelHealth = AntigravityHealth()
modelHealth.record(.regionRejected, at: 0, onCurrentNode: true)
expect(!modelHealth.shouldSwitch(at: 0), "第一次地区拒绝先观察")
modelHealth.record(.regionRejected, at: 6, onCurrentNode: false)
expect(!modelHealth.shouldSwitch(at: 6), "归属不明的请求不能触发切换")
modelHealth.record(.regionRejected, at: 12, onCurrentNode: true)
modelHealth.record(.regionRejected, at: 20, onCurrentNode: true)
expect(modelHealth.shouldSwitch(at: 20) && !modelHealth.shouldSwitch(at: 111), "只使用近期连续拒绝")
modelHealth.record(.rateLimited, at: 21, onCurrentNode: true)
expect(!modelHealth.shouldSwitch(at: 21), "限流中断地区拒绝计数")
modelHealth.record(.response, at: 22, onCurrentNode: true)
expect(modelHealth.status(at: 22) == .verified && modelHealth.status(at: 323) == .unverified,
       "真实模型响应后显示通过，超过有效期后恢复未验证")
modelHealth.reset()
expect(modelHealth.status(at: 23) == .unverified, "换节点后应等待新请求")

let currentModel = ModelConnection(metadata: .init(host: AntigravityLogParser.host), chains: ["候选 A", "入口"])
let oldModel = ModelConnection(metadata: .init(host: AntigravityLogParser.host), chains: ["旧节点", "入口"])
let otherSite = ModelConnection(metadata: .init(host: "google.com"), chains: ["旧节点", "其他组"])
expect(ModelConnection.antigravityUses([currentModel, otherSite], group: "入口", node: "候选 A"),
       "同节点、同组的模型连接可用于归因")
expect(!ModelConnection.antigravityUses([currentModel, oldModel], group: "入口", node: "候选 A"),
       "新旧模型连接并存时不得把结果归到新节点")
expect(!ModelConnection.antigravityUses([currentModel], group: "其他组", node: "候选 A"),
       "命中其他策略组时不得触发本组的自动切换")

do {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: folder) }
    let file = folder.appendingPathComponent("language_server.log")
    try Data((rejection + "\n").utf8).write(to: file)
    let tail = AntigravityLog(url: file)
    expect(tail.read().isEmpty, "启动时跳过历史拒绝")
    let writer = try FileHandle(forWritingTo: file)
    let fixtureNow = Calendar.current.date(from: DateComponents(year: 2026, month: 12, day: 4, hour: 4))!
    try writer.seekToEnd()
    try writer.write(contentsOf: Data(rejection.utf8))
    expect(tail.read(now: fixtureNow).isEmpty, "等待未写完的日志行")
    try writer.write(contentsOf: Data(("\n" + repeatedLogLine + "\n").utf8))
    try writer.close()
    let observations = tail.read(now: fixtureNow)
    expect(observations.map(\.event) == [.regionRejected], "同一次拒绝只读取一次")
    expect(observations.first?.date == fixtureNow.addingTimeInterval(-937), "以实际日志时间计算拒绝窗口")
    expect(tail.read(now: fixtureNow).isEmpty, "同一行不会跨轮重复计算")
    try Data((modelResponse + "\n").utf8).write(to: file, options: .atomic)
    expect(tail.read(now: fixtureNow).map(\.event) == [.response], "日志轮替后读到新的模型响应")
} catch {
    fatalError("Antigravity 日志读取测试失败：\(error)")
}
expect(!topology.routesThrough("中转", startingAt: "入口"), "未选中的子策略组不会承载当前请求")
expect(tryCheckManualChangesDuringVerification(), "复检期间发生手动切换时保留用户的节点选择")

// 并发映射：每个输入必须恰好执行一次（concurrentPerform 线程数可能少于请求值）
let many = Array(0..<500)
for limit in [1, 2, 3, 7, 16, 64] {
    let visited = parallelMap(many, limit: limit) { $0 }
    expect(visited == many, "parallelMap(limit: \(limit)) 必须保序且不漏任务")
}
let counted = NSLock()
var hits = Set<Int>()
let lockForHits = counted
_ = parallelMap(Array(0..<300), limit: 32) { value -> Int in
    lockForHits.lock(); hits.insert(value); lockForHits.unlock()
    return value
}
expect(hits.count == 300, "parallelMap 每个输入恰好执行一次（实际 \(hits.count)/300）")

// 网络服务解析：硬件行本身也以 "(" 开头，必须先判定它，否则设备名会全部解析成空
// （曾导致 services() 返回 0，自动优选接管时根本不开系统代理）。
let orderSample = """
An asterisk (*) denotes that a network service is disabled.
(1) OPPO Find X8 Ultra
(Hardware Port: OPPO Find X8 Ultra, Device: en7)

(2) Thunderbolt Bridge
(Hardware Port: Thunderbolt Bridge, Device: bridge0)

(3) Wi-Fi
(Hardware Port: Wi-Fi, Device: en0)

(4) Tailscale
(Hardware Port: io.tailscale.ipn.macsys, Device: )

"""
let parsed = SystemProxy.parseServiceOrder(orderSample)
expect(parsed.count == 4, "解析出全部网络服务（实际 \(parsed.count)）")
expect(parsed[0].name == "OPPO Find X8 Ultra" && parsed[0].device == "en7", "解析服务名与设备 en7")
expect(parsed[2].name == "Wi-Fi" && parsed[2].device == "en0", "解析 Wi-Fi → en0")
expect(parsed[3].name == "Tailscale" && parsed[3].device.isEmpty, "无设备的服务保留空设备名")
let disabledSample = """
(*) Old Service
(Hardware Port: Ethernet, Device: en5)
"""
let disabled = SystemProxy.parseServiceOrder(disabledSample)
expect(disabled.first?.name == "Old Service", "禁用服务去掉前导星号")
expect(SystemProxy.parseServiceOrder("").isEmpty, "空输出不产生服务")

// 接管状态持久化：进程被强杀后重启必须能还原
let suiteName = "clash-guard-takeover-test"
let takeoverDefaults = UserDefaults(suiteName: suiteName)!
takeoverDefaults.removePersistentDomain(forName: suiteName)
let restored = SystemProxy.State(web: true, secure: false, socks: true, server: "127.0.0.1", port: 7897)
let roundTrip = SystemProxy.State(restored.dictionary)
expect(roundTrip == restored, "代理状态可无损序列化")
expect(SystemProxy.State(["web": true]) == nil, "缺字段的代理状态判为无效")

// 直连判定与直连通道
var gate = DirectGate()
expect(!gate.update(allPassed: true), "第一轮直连全通只累计，不立刻认定可用")
expect(gate.update(allPassed: true), "连续两轮直连全通才认定 Wi-Fi 直连可用")
expect(!gate.update(allPassed: false) && gate.streak == 0, "任意一轮失败立刻判定直连不可用")
expect(!gate.update(allPassed: true), "失败后需要重新累计两轮")
expect(gate.update(allPassed: true), "重新累计两轮后再次认定可用")
gate.reset()
expect(gate.streak == 0, "重置后重新计数")
expect(DirectLink.isFake("198.18.0.120") && DirectLink.isFake("198.19.4.1"), "mihomo fake-ip 段不得当作真实目标")
expect(!DirectLink.isFake("172.64.155.209") && !DirectLink.isFake("198.51.100.1"), "真实公网地址不应被判为 fake-ip")
expect(DirectLink.isIPv4("160.79.104.10") && !DirectLink.isIPv4("2001:db8::1") && !DirectLink.isIPv4("nope"),
       "只接受 IPv4 字面量")
expect(SiteResult.hasChallenge(Data("HTTP/2 403\r\nserver: cloudflare\r\ncf-mitigated: challenge\r\n\r\n".utf8)),
       "识别 Cloudflare 人机验证响应头")
expect(!SiteResult.hasChallenge(Data("HTTP/2 403\r\nserver: cloudflare\r\n\r\n".utf8)), "普通 403 不算验证页")
expect(!SiteResult.hasChallenge(Data("HTTP/2 200\r\nserver: cloudflare\r\n\r\ncf-mitigated: challenge".utf8)),
       "正文里的同名字段不算响应头")
expect(Plan.directReady.label.contains("仅监测") && Plan.takeover.label.contains("Clash"),
       "工作方式文案区分直连监测与代理接管")

func tryCheckManualChangesDuringVerification() -> Bool {
    let store = Selections()
    do {
        _ = try trySelection(changes, store: store, enabled: { true }) {
            store.values["入口"] = "手动选择"
            return true
        }
        return false
    } catch {
        return store.values["入口"] == "手动选择" && store.values["中转"] == "当前备选"
    }
}

let regionHTML = #"this.gbar_={CONFIG:[[[0,"www.gstatic.com","og.qtm.en_US.hash","cn","en","658"]]]}"#
expect(GoogleExit.country(Data(regionHTML.utf8)) == "CN", "忽略资源语言 en_US，提取实际地区")
expect(GoogleExit.country(Data("en_US".utf8)) == nil, "缺失地区字段不能猜测")
let hkRedirect = HTTPResult(code: 302, milliseconds: 60, content: Data("location: https://www.google.com.hk/url?pref=hkredirect\r\n".utf8))
let okPage = HTTPResult(code: 200, milliseconds: 60, content: Data())
expect(GoogleExit.verdict(google: "US", gemini: "US", preferences: hkRedirect)?.contains("香港") == true, "拒绝香港跳转")
expect(GoogleExit.verdict(google: "CN", gemini: "US", preferences: okPage) != nil, "Google 判为大陆时拒绝")
expect(GoogleExit.verdict(google: "JP", gemini: "HK", preferences: okPage) != nil, "拒绝 Gemini 香港")
expect(GoogleExit.verdict(google: nil, gemini: "JP", preferences: okPage) != nil, "未知地区不通过")
expect(GoogleExit.verdict(google: "SG", gemini: "JP", preferences: okPage) == nil, "两端都在范围内")
let hk = ExitRegion(trace: "loc=HK\nip=203.0.113.9\n")
expect(!SiteResult(milliseconds: 1, note: nil).validatingGemini(region: hk).passed, "支持网页也不能放行香港出口")

let mapsHTML = #"gl\u003dus"],null,null,null,null,["en","us","United States"]"#
expect(GoogleExit.country(Data(mapsHTML.utf8), mapsPage: true) == "US", "核对地图国家和 gl")
expect(GoogleExit.country(Data(mapsHTML.replacingOccurrences(of: "003dus", with: "003dcn").utf8), mapsPage: true) == nil, "地图信号冲突不能通过")
for (suffix, code) in [("com","US"), ("co.jp","JP"), ("com.sg","SG"), ("com.hk","HK")] {
    expect(GoogleExit.country(Data(regionHTML.replacingOccurrences(of: "cn", with: suffix).utf8)) == code, "识别 Google 地区后缀")
}

precondition(IntranetGuard.target("portal.example.org")?.host == "portal.example.org")
precondition(IntranetGuard.target("https://portal.example.org/test")?.path == "/test")
for invalid in ["", "http://portal.example.org", "*.example.org", "https://user@example.org", "example.org/?key=test", "-bad.example.org"] {
    precondition(IntranetGuard.target(invalid) == nil)
}
print("核心测试通过")

// 端到端演练：隔离的假控制器 + 注入的探测实现，不触碰真实 Clash / 系统代理 / 外网。
// 用法：guard-tests --exercise-socket <unix-socket> [antigravity-log]
if CommandLine.arguments.count >= 3, CommandLine.arguments[1] == "--exercise-socket" {
    let socket = CommandLine.arguments[2]
    let logURL = CommandLine.arguments.count >= 4
        ? URL(fileURLWithPath: CommandLine.arguments[3])
        : FileManager.default.temporaryDirectory.appendingPathComponent("guard-exercise.log")
    if CommandLine.arguments.count < 4 { try? Data().write(to: logURL) }
    let api = try Mihomo.connect(to: socket, secret: "").0
    let initial = try api.currentSelection("SITE")
    expect(initial == "fixture-broken", "隔离核心的初始节点应该是故障节点")

    // 站点可达性由当前 SITE 节点决定（fixture-broken 不通，fixture-working 通）
    let probeAll: ([Service], String) -> [Service: SiteResult] = { services, _ in
        let node = (try? api.currentSelection("SITE")) ?? ""
        return Dictionary(uniqueKeysWithValues: services.map { service in
            node == "fixture-working"
                ? (service, SiteResult(milliseconds: 42, note: nil))
                : (service, SiteResult(milliseconds: nil, note: "故障节点"))
        })
    }
    var options = MonitorOptions(directProbe: false, proxyTakeover: false)
    options.googleProbe = nil
    options.probeAll = probeAll
    options.region = { _, _ in ExitRegion(trace: "loc=US\nip=203.0.113.9\n") }
    options.modelReachable = { _ in true }

    let controls = MonitorControls(Settings(address: socket, automatic: true))
    var rejectedGoogle = options
    rejectedGoogle.googleProbe = { _ in
        SiteResult(milliseconds: nil, note: GoogleExit.verdict(google: "CN", gemini: "CN", preferences: hkRedirect))
    }
    let rejectedMonitor = Monitor(controls, antigravityLog: AntigravityLog(url: logURL), options: rejectedGoogle)
    rejectedMonitor.run()
    rejectedMonitor.run()
    let afterGoogle = try api.currentSelection("SITE")
    expect(afterGoogle == "fixture-broken", "公网 US 但 Google 跳香港的候选必须回退")
    var unknownRegionOptions = options
    unknownRegionOptions.region = { _, _ in nil }
    let unknownRegionMonitor = Monitor(controls, antigravityLog: AntigravityLog(url: logURL),
                                       options: unknownRegionOptions)
    unknownRegionMonitor.run()
    unknownRegionMonitor.run()
    let afterUnknownRegion = try api.currentSelection("SITE")
    expect(afterUnknownRegion == "fixture-broken", "候选节点 HTTP 可达但出口地区未知时应回滚")

    let monitor = Monitor(controls, antigravityLog: AntigravityLog(url: logURL), options: options)
    var final = MonitorStatus()
    monitor.publish = { report in
        final = report
        print("  · \(report.plan.label) | \(report.detail)")
    }

    monitor.run()
    let afterFirst = try api.currentSelection("SITE")
    expect(afterFirst == "fixture-broken", "第一次检测故障时保持原节点")
    expect(final.plan == .takeover && !final.healthy, "直连探测关闭 + 自动优选 → 走代理接管分支并报告故障")

    monitor.run()
    let now = try api.currentSelection("SITE")
    expect(now == "fixture-working", "连续故障后应切换到预先验证的备用节点")
    expect(final.healthy && final.switched == now, "切换后五站复检通过并反馈给界面")

    // 关闭自动优选 → 回到仅监测；再次打开 → 重新进入接管分支
    controls.update(Settings(address: socket, automatic: false), running: true)
    monitor.run()
    expect(final.plan == .directBlocked, "关闭自动优选后只做监测")
    controls.update(Settings(address: socket, automatic: true), running: true)
    monitor.run()
    expect(final.plan == .takeover, "重新打开自动优选后回到接管分支")

    // Antigravity 地区拒绝触发 MODEL 组切换（与五站策略组不同）
    let formatter = DateFormatter()
    formatter.locale = Locale(identifier: "en_US_POSIX")
    formatter.dateFormat = "MMdd HH:mm:ss"
    func append(_ line: String) throws {
        let stamp = formatter.string(from: Date())
        let handle = try FileHandle(forWritingTo: logURL)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data("\(line.replacingOccurrences(of: "<TS>", with: stamp)).\n".utf8))
        try handle.close()
    }
    func reject() throws {
        try append("E<TS>.123456   34866 errorreport.go:282] agent executor error: generating and executing: HTTP 400: User location is not supported for the API use.")
        try append("E<TS>.123456   34866 errorreport.go:282] generating and executing: HTTP 400: User location is not supported for the API use.")
    }
    let fixedBefore = try api.currentSelection("MODEL")
    expect(fixedBefore == "", "自动测速组开始时没有固定节点")
    let rejectedCandidate = try trySelection([Change(group: "MODEL", before: "", after: "fixture-next")],
                                             store: api, enabled: { true }, verify: { false })
    expect(!rejectedCandidate, "复检失败应回退")
    let fixedAfterRollback = try api.currentSelection("MODEL")
    expect(fixedAfterRollback == "", "自动测速组选错候选后应恢复自动选择")
    let modelStart = try api.topology().current(in: "MODEL")
    expect(modelStart == "fixture-original", "模型组初始节点")
    try reject()
    monitor.run()
    let modelAfterOne = try api.topology().current(in: "MODEL")
    expect(modelAfterOne == "fixture-original", "第一次地区拒绝先观察")
    try reject()
    monitor.run()
    let modelAfterTwo = try api.currentSelection("MODEL")
    expect(modelAfterTwo == "fixture-next", "连续两次地区拒绝后切换模型组节点")
    let siteAfterModel = try api.currentSelection("SITE")
    expect(siteAfterModel == "fixture-working", "模型组切换不影响五站策略组")
    expect(final.antigravity.rawValue == "接口可达 · 等待模型响应", "匿名复检通过后显示待验证")
    monitor.run()
    expect(final.antigravity.rawValue == "接口可达 · 等待模型响应", "等待真实响应的状态应跨后台轮次保留")

    try reject()
    monitor.run()
    let modelAfterCandidateFailure = try api.currentSelection("MODEL")
    expect(modelAfterCandidateFailure == "fixture-reserve", "候选收到真实地区拒绝后立即尝试下一条线路")
    expect(final.antigravity.rawValue == "接口可达 · 等待模型响应", "新候选仍须通过真实模型验证")
    try append("I<TS>.123456   35407 http_helpers.go:816] URL: https://daily-cloudcode-pa.googleapis.com/v1internal:streamGenerateContent?alt=sse Trace: sample ResponseID: sample")
    monitor.run()
    expect(final.antigravity == .verified, "已归属到新节点的真实模型流式响应确认复检通过")
    print("隔离控制器端到端通过：故障保持 → 自动切换 → 开关自动优选 → Antigravity 模型组切换")
}
