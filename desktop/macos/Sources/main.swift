import AppKit
import Security
import ServiceManagement

private enum Preferences {
    static let defaults = UserDefaults.standard
    static let secretQuery: [String: Any] = [
        kSecClass as String: kSecClassGenericPassword,
        kSecAttrService as String: "com.cgifm.clash-guard.macos",
        kSecAttrAccount as String: "mihomo-controller"
    ]

    static func load() -> Settings {
        let address = defaults.string(forKey: "controller") ?? ""
        let allowed = (defaults.dictionary(forKey: "allowedNodes") as? [String: [String]]) ?? [:]
        return Settings(address: address, secret: address.hasPrefix("127.0.0.1:") ? loadSecret() : "",
                        group: defaults.string(forKey: "group") ?? "",
                        automatic: defaults.bool(forKey: "automatic"),
                        guardCompanyClaude: defaults.bool(forKey: "guardCompanyClaude"),
                        intranetURL: defaults.string(forKey: "intranetURL") ?? "", allowed: allowed.mapValues { Set($0) })
    }

    static func save(_ settings: Settings) {
        defaults.set(settings.intranetURL, forKey: "intranetURL")
        defaults.set(settings.address, forKey: "controller")
        defaults.set(settings.group, forKey: "group")
        defaults.set(settings.guardCompanyClaude, forKey: "guardCompanyClaude")
        defaults.set(settings.automatic, forKey: "automatic")
        defaults.set(settings.allowed.mapValues { $0.sorted() }, forKey: "allowedNodes")
    }

    static func loadSecret() -> String {
        var query = secretQuery
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
              let data = result as? Data else { return "" }
        return String(data: data, encoding: .utf8) ?? ""
    }

    static func saveSecret(_ value: String) throws {
        let status: OSStatus
        if value.isEmpty {
            let result = SecItemDelete(secretQuery as CFDictionary)
            status = result == errSecItemNotFound ? errSecSuccess : result
        } else {
            let data = Data(value.utf8)
            let result = SecItemUpdate(secretQuery as CFDictionary, [kSecValueData as String: data] as CFDictionary)
            if result == errSecItemNotFound {
                var query = secretQuery
                query[kSecValueData as String] = data
                status = SecItemAdd(query as CFDictionary, nil)
            } else {
                status = result
            }
        }
        guard status == errSecSuccess else { throw GuardError("无法保存控制器密钥到钥匙串（\(status)）。") }
    }
}

private final class GuardApp: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private var settings = Preferences.load()
    private lazy var controls = MonitorControls(settings)
    private lazy var monitor = Monitor(controls)
    private let work = DispatchQueue(label: "com.cgifm.clash-guard.monitor", qos: .utility)
    private var timer: DispatchSourceTimer?
    private var statusItem: NSStatusItem!
    private let rootMenu = NSMenu()
    private var status = MonitorStatus()
    private var lastSwitch: (node: String, date: Date)?
    private var monitoring = true
    private var queuedCheck = false
    private var quitting = false
    private lazy var dashboard = makeDashboard()

    func applicationDidFinishLaunching(_ notification: Notification) {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        rootMenu.delegate = self
        statusItem.menu = rootMenu
        updateIcon()
        monitor.publish = { [weak self] report in
            DispatchQueue.main.async { self?.show(report) }
        }
        // 上次进程被强杀/崩溃可能留下未还原的接管状态，启动时补做还原
        work.async { [weak self] in
            let notes = self?.monitor.recoverTakeover() ?? []
            guard !notes.isEmpty else { return }
            DispatchQueue.main.async { self?.showRecovery(notes) }
        }
        let timer = DispatchSource.makeTimerSource(queue: work)
        // 10 秒一轮：直连探测 + 代理探测在慢网下最长约 8 秒，留出余量避免任务堆积
        timer.schedule(deadline: .now(), repeating: .seconds(10), leeway: .milliseconds(500))
        timer.setEventHandler { [weak self] in self?.monitor.run() }
        timer.resume()
        self.timer = timer
        if CommandLine.arguments.dropFirst().contains("--panel") { openDashboard() }
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if quitting { return .terminateLater }
        quitting = true
        monitoring = false
        controls.update(settings, running: false)
        timer?.cancel()
        work.async { [weak self] in
            _ = self?.monitor.releaseProxy()
            DispatchQueue.main.async { sender.reply(toApplicationShouldTerminate: true) }
        }
        return .terminateLater
    }

    private func makeDashboard() -> Dashboard {
        let panel = Dashboard()
        panel.onCheck = { [weak self] in self?.queueCheck(scan: false) }
        panel.onScan = { [weak self] in self?.queueCheck(scan: true) }
        panel.onAutomatic = { [weak self] value in
            guard let self, value != self.settings.automatic else { return }
            self.settings.automatic = value
            self.applySettings()
            if self.monitoring { self.queueCheck(scan: false) }
        }
        return panel
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        guard menu === rootMenu else { return }
        menu.removeAllItems()
        let heading = monitoring ? status.plan.label : "监测已暂停"
        let summary = add(heading, to: menu)
        summary.attributedTitle = NSAttributedString(string: heading, attributes: [
            .font: NSFont.systemFont(ofSize: 13, weight: .semibold),
            .foregroundColor: NSColor.labelColor
        ])
        if monitoring { add(status.detail, to: menu) }
        if let version = status.version, let address = status.address {
            add("Mihomo \(version) · \(address)", to: menu)
        }
        if let link = status.link { add("物理链路 · \(link)", to: menu) }
        if let group = status.group { add("策略组 · \(group)", to: menu) }
        if let current = status.current {
            let abbreviated = current.count > 48 ? String(current.prefix(46)) + "…" : current
            let item = add("当前节点 · \(abbreviated)", to: menu)
            item.toolTip = current
        }
        if let checked = status.checked {
            let directRegion = status.directRegion?.country ?? "未知"
            let proxyRegion = status.region?.country ?? "未知"
            add("出口地区 直连 \(directRegion) · 代理 \(proxyRegion) · \(checked.formatted(date: .omitted, time: .standard))", to: menu)
        }
        if status.proxyEngaged { add("已接管 Clash 代理（rule + 系统代理）", to: menu) }
        if let lastSwitch {
            let time = lastSwitch.date.formatted(date: .omitted, time: .shortened)
            let item = add("上次切换 · \(time)", to: menu)
            item.toolTip = lastSwitch.node
        }
        menu.addItem(.separator())
        add("直连（Wi-Fi，不经 Clash）", to: menu)
        for service in Service.allCases {
            let item = add("  \(service.rawValue) · \(describe(status.directSites[service]))", to: menu)
            if let result = status.directSites[service] {
                let name = result.passed ? "checkmark.circle.fill" : "xmark.circle.fill"
                let color: NSColor = result.passed ? .systemGreen : .systemRed
                item.image = NSImage(systemSymbolName: name, accessibilityDescription: result.passed ? "可达" : "异常")?
                    .withSymbolConfiguration(.init(paletteColors: [color]))
            }
        }
        menu.addItem(.separator())
        add("Clash 代理", to: menu)
        for service in Service.allCases {
            let item = add("  \(service.rawValue) · \(describe(status.sites[service]))", to: menu)
            if let result = status.sites[service] {
                let name = result.passed ? "checkmark.circle.fill" : "xmark.circle.fill"
                let color: NSColor = result.passed ? .systemGreen : .systemRed
                item.image = NSImage(systemSymbolName: name, accessibilityDescription: result.passed ? "可达" : "异常")?
                    .withSymbolConfiguration(.init(paletteColors: [color]))
            }
        }
        let modelGroup = status.antigravityGroup.map { " · \($0)" } ?? ""
        add("Antigravity · \(status.antigravity.rawValue)\(modelGroup)", to: menu)
        add("设置内网检测地址…", to: menu, action: #selector(configureIntranet))
        let intranet = add("守护公司 Claude 内网直连", to: menu, action: #selector(toggleCompanyClaude))
        intranet.state = settings.guardCompanyClaude ? .on : .off
        if settings.guardCompanyClaude { add(status.companyClaude ?? "等待内网页面检测", to: menu) }
        if !status.notes.isEmpty {
            menu.addItem(.separator())
            for note in status.notes.prefix(4) { add(note, to: menu) }
        }
        menu.addItem(.separator())
        let open = add("打开监测面板…", to: menu, action: #selector(openDashboard))
        open.keyEquivalent = "o"
        let automatic = add("自动优选（直连不通时自动连接 Clash 代理）", to: menu, action: #selector(toggleAutomatic))
        automatic.state = settings.automatic ? .on : .off
        add(monitoring ? "暂停监测" : "恢复监测", to: menu, action: #selector(toggleMonitoring))
        let check = add("立即检测", to: menu, action: #selector(checkNow))
        check.isEnabled = monitoring && !queuedCheck
        let scan = add("测速全部节点", to: menu, action: #selector(scanNow))
        scan.isEnabled = monitoring && !queuedCheck && !status.nodes.isEmpty
        addGroupMenu(to: menu)
        if let group = status.group, !status.nodes.isEmpty { addNodeMenu(to: menu, group: group) }
        menu.addItem(.separator())
        add("控制器设置…", to: menu, action: #selector(controllerSettings))
        let login = add("登录时启动", to: menu, action: #selector(toggleLogin))
        switch SMAppService.mainApp.status {
        case .enabled: login.state = .on
        case .requiresApproval: login.state = .mixed
        default: break
        }
        let quit = add("退出线路守卫", to: menu, action: #selector(quitApp))
        quit.keyEquivalent = "q"
    }

    private func describe(_ result: SiteResult?) -> String {
        guard let result else { return "待检测" }
        if let milliseconds = result.milliseconds {
            return result.note == nil ? "\(milliseconds) ms" : "\(milliseconds) ms · \(result.note ?? "")"
        }
        return result.note ?? "异常"
    }

    private func addGroupMenu(to menu: NSMenu) {
        let item = add("切换策略组", to: menu)
        let groups = NSMenu()
        let automatic = add("自动识别", to: groups, action: #selector(selectGroup(_:)))
        automatic.representedObject = ""
        automatic.state = settings.group.isEmpty ? .on : .off
        for name in status.groups {
            let option = add(name, to: groups, action: #selector(selectGroup(_:)))
            option.representedObject = name
            option.state = settings.group == name ? .on : .off
        }
        item.submenu = groups
        item.isEnabled = true
    }

    private func addNodeMenu(to menu: NSMenu, group: String) {
        let selected = settings.allowed[group]
        let menuLabel = selected.map { "候选节点 · 已勾选 \($0.intersection(status.writable).count) 个" }
            ?? "候选节点 · 全部"
        let item = add(menuLabel, to: menu)
        let nodes = NSMenu()
        let all = add("使用全部可切换节点", to: nodes, action: #selector(useAllNodes))
        all.state = selected == nil ? .on : .off
        if let scanned = status.scanned {
            add("测速于 \(scanned.formatted(date: .omitted, time: .shortened))", to: nodes)
        }
        nodes.addItem(.separator())
        for name in status.nodes {
            let writable = status.writable.contains(name)
            let delay: String
            switch status.delays[name] {
            case .measured(let milliseconds): delay = "\(milliseconds) ms"
            case .failed: delay = "不通"
            case nil: delay = "未测速"
            }
            let short = name.count > 42 ? String(name.prefix(40)) + "…" : name
            let option = add("\(short) · \(delay)" + (writable ? "" : " · 只读"),
                             to: nodes, action: writable ? #selector(toggleNode(_:)) : nil)
            option.toolTip = name
            option.representedObject = name
            if writable && selected?.contains(name) != false { option.state = .on }
        }
        item.submenu = nodes
        item.isEnabled = true
    }

    @discardableResult
    private func add(_ title: String, to menu: NSMenu, action: Selector? = nil) -> NSMenuItem {
        menu.autoenablesItems = false
        let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
        item.target = self
        item.isEnabled = action != nil
        menu.addItem(item)
        if action == nil { item.target = nil }
        return item
    }

    private func show(_ report: MonitorStatus) {
        if report.suspendAutomatic && settings.automatic {
            settings.automatic = false
            applySettings()
        }
        guard monitoring else { return }
        if let node = report.switched { lastSwitch = (node, Date()) }
        status = report
        updateIcon()
        dashboard.update(status, automatic: settings.automatic, monitoring: monitoring, busy: queuedCheck)
    }

    /// 启动时发现上次遗留的接管状态并已还原，给用户一条可见提示。
    private func showRecovery(_ notes: [String]) {
        status.notes = notes
        status.detail = "已还原上次未释放的 Clash 代理接管"
        updateIcon()
        dashboard.update(status, automatic: settings.automatic, monitoring: monitoring, busy: queuedCheck)
    }

    private func updateIcon() {
        let symbol: String
        if !monitoring { symbol = "pause.circle" }
        else if status.directSites.isEmpty && status.sites.isEmpty { symbol = "shield" }
        else if status.plan == .directReady || (status.plan == .takeover && status.healthy) { symbol = "checkmark.shield.fill" }
        else if status.plan == .takeover { symbol = "bolt.shield.fill" }
        else { symbol = "exclamationmark.shield.fill" }
        statusItem.button?.image = NSImage(systemSymbolName: symbol, accessibilityDescription: "线路守卫")
        statusItem.button?.image?.isTemplate = true
        statusItem.button?.toolTip = monitoring ? "线路守卫 · \(status.plan.label)" : "线路守卫 · 已暂停"
    }

    private func applySettings() {
        Preferences.save(settings)
        controls.update(settings, running: monitoring)
    }

    private func queueCheck(scan: Bool) {
        guard !queuedCheck else { return }
        queuedCheck = true
        work.async { [weak self] in
            self?.monitor.run(scanOnly: scan)
            DispatchQueue.main.async { self?.queuedCheck = false }
        }
    }

    @objc private func openDashboard() {
        dashboard.show()
        dashboard.update(status, automatic: settings.automatic, monitoring: monitoring, busy: queuedCheck)
    }

    @objc private func configureIntranet() {
        let alert = NSAlert()
        alert.messageText = "设置内网检测地址"
        alert.informativeText = "填写域名或 HTTPS 页面地址。保存后开启直连守护，清空则关闭。"
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 350, height: 24))
        field.stringValue = settings.intranetURL
        alert.accessoryView = field
        alert.window.initialFirstResponder = field
        alert.addButton(withTitle: "保存")
        alert.addButton(withTitle: "取消")
        NSApp.activate(ignoringOtherApps: true)
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        let value = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard value.isEmpty || IntranetGuard.target(value) != nil else {
            let warning = NSAlert()
            warning.messageText = "请填写有效域名或 HTTPS 地址，不含账号、查询参数和片段"
            warning.runModal()
            return
        }
        settings.intranetURL = value
        settings.guardCompanyClaude = !value.isEmpty
        status.companyClaude = nil
        applySettings()
        if monitoring { queueCheck(scan: false) }
    }

    @objc private func toggleCompanyClaude() {
        if !settings.guardCompanyClaude && settings.intranetURL.isEmpty {
            configureIntranet()
            return
        }
        settings.guardCompanyClaude.toggle()
        status.companyClaude = nil
        applySettings()
        if monitoring { queueCheck(scan: false) }
    }

    @objc private func checkNow() { queueCheck(scan: false) }
    @objc private func scanNow() { queueCheck(scan: true) }
    @objc private func quitApp() { NSApp.terminate(self) }

    @objc private func toggleAutomatic() {
        settings.automatic.toggle()
        applySettings()
        if monitoring { queueCheck(scan: false) }
    }

    @objc private func toggleMonitoring() {
        monitoring.toggle()
        applySettings()
        updateIcon()
        if monitoring { queueCheck(scan: false) }
    }

    @objc private func selectGroup(_ sender: NSMenuItem) {
        settings.group = sender.representedObject as? String ?? ""
        applySettings()
        if monitoring { queueCheck(scan: false) }
    }

    @objc private func useAllNodes() {
        guard let group = status.group else { return }
        settings.allowed[group] = nil
        applySettings()
    }

    @objc private func toggleNode(_ sender: NSMenuItem) {
        guard let group = status.group, let name = sender.representedObject as? String else { return }
        var selected = settings.allowed[group] ?? status.writable
        if selected.remove(name) == nil { selected.insert(name) }
        settings.allowed[group] = selected
        applySettings()
    }

    @objc private func toggleLogin() {
        do {
            let service = SMAppService.mainApp
            switch service.status {
            case .enabled: try service.unregister()
            case .requiresApproval: SMAppService.openSystemSettingsLoginItems()
            default:
                try service.register()
                if service.status == .requiresApproval { SMAppService.openSystemSettingsLoginItems() }
            }
        } catch {
            alert(title: "无法设置登录时启动", detail: "请将线路守卫放入「应用程序」后再试。\n\(error.localizedDescription)")
        }
    }

    @objc private func controllerSettings() {
        let window = NSAlert()
        window.messageText = "Mihomo 控制器"
        window.informativeText = "留空自动识别 Clash Verge。也可填写 Unix Socket 路径或 127.0.0.1:端口。"
        window.addButton(withTitle: "保存")
        window.addButton(withTitle: "取消")
        let address = NSTextField(string: settings.address)
        address.placeholderString = "自动识别"
        let secret = NSSecureTextField(string: settings.secret)
        secret.placeholderString = "TCP 控制器密钥（可选）"
        let stack = NSStackView(views: [address, secret])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 8
        address.widthAnchor.constraint(equalToConstant: 290).isActive = true
        secret.widthAnchor.constraint(equalTo: address.widthAnchor).isActive = true
        stack.frame.size = stack.fittingSize
        window.accessoryView = stack
        NSApp.activate(ignoringOtherApps: true)
        window.window.initialFirstResponder = address
        guard window.runModal() == .alertFirstButtonReturn else { return }
        let value = address.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        do {
            let endpoint = value.isEmpty ? nil : try ControllerAddress.parse(value)
            var newSecret = ""
            if case .loopback = endpoint {
                newSecret = secret.stringValue
                guard !newSecret.contains(where: \.isNewline), newSecret.utf8.count <= 4096 else {
                    throw GuardError("控制器密钥格式无效。")
                }
                if newSecret != settings.secret { try Preferences.saveSecret(newSecret) }
            }
            settings.address = value
            settings.secret = newSecret
            applySettings()
            if monitoring { queueCheck(scan: false) }
        } catch {
            alert(title: "控制器设置未保存", detail: error.localizedDescription)
        }
    }

    private func alert(title: String, detail: String) {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = detail
        NSApp.activate(ignoringOtherApps: true)
        alert.runModal()
    }
}

if CommandLine.arguments.dropFirst().first == "--check" {
    var settings = Settings()
    let stored = UserDefaults.standard.persistentDomain(forName: ClashTakeover.domain)
    settings.intranetURL = stored?["intranetURL"] as? String ?? ""
    settings.guardCompanyClaude = stored?["guardCompanyClaude"] as? Bool ?? false
    let monitor = Monitor(MonitorControls(settings))
    var report = MonitorStatus()
    monitor.publish = { report = $0 }
    monitor.run(readOnly: true)
    print("Mihomo \(report.version ?? "未连接") · \(report.address ?? "未知")")
    print("工作方式：\(report.plan.label)")
    print("物理链路：\(report.link ?? "无")")
    print("策略组：\(report.group ?? "未知")")
    print("当前节点：\(report.current ?? "未知")")
    print("出口地区：直连 \(report.directRegion?.country ?? "未知") · 代理 \(report.region?.country ?? "未知")")
    for service in Service.allCases {
        let direct = report.directSites[service]
        let proxy = report.sites[service]
        print("\(service.rawValue)  直连 \(direct?.milliseconds.map { "\($0) ms" } ?? "异常") \(direct?.note ?? "")"
            + "  |  代理 \(proxy?.milliseconds.map { "\($0) ms" } ?? "异常") \(proxy?.note ?? "")")
    }
    let modelGroup = report.antigravityGroup.map { " · \($0)" } ?? ""
    print("Antigravity \(report.antigravity.rawValue)\(modelGroup)")
    if let result = report.companyClaude { print("公司 Claude · " + result) }
    print(report.detail)
    exit(report.directPassed || report.healthy ? 0 : 1)
}

let app = NSApplication.shared
private let delegate = GuardApp()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
