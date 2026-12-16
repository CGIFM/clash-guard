import AppKit

/// 可单独打开的实时监测面板：Wi-Fi 直连 / Clash 代理两列状态 + 自动优选开关。
final class Dashboard: NSObject, NSWindowDelegate {
    var onCheck: () -> Void = {}
    var onScan: () -> Void = {}
    var onAutomatic: (Bool) -> Void = { _ in }
    var onClose: () -> Void = {}

    private static let contentWidth: CGFloat = 680
    private static let nameWidth: CGFloat = 92
    private static let cellWidth: CGFloat = 280

    private var window: NSWindow?
    private let planLabel = NSTextField(wrappingLabelWithString: "")
    private let detailLabel = NSTextField(wrappingLabelWithString: "")
    private let linkLabel = NSTextField(wrappingLabelWithString: "")
    private let regionLabel = NSTextField(wrappingLabelWithString: "")
    private let nodeLabel = NSTextField(wrappingLabelWithString: "")
    private let coreLabel = NSTextField(wrappingLabelWithString: "")
    private let notesLabel = NSTextField(wrappingLabelWithString: "")
    private let automaticBox = NSButton(checkboxWithTitle: "自动优选（直连不通时自动连接 Clash 代理并换节点）",
                                        target: nil, action: nil)
    private let checkButton = NSButton(title: "立即检测", target: nil, action: nil)
    private let scanButton = NSButton(title: "测速全部节点", target: nil, action: nil)
    private var rows: [Service: (direct: NSTextField, proxy: NSTextField)] = [:]

    func show() {
        if let window {
            window.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 720, height: 620),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable],
                              backing: .buffered, defer: false)
        window.title = "线路守卫 · 实时监测"
        window.isReleasedWhenClosed = false
        window.delegate = self
        window.center()
        window.contentView = build()
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        self.window = window
    }

    func windowWillClose(_ notification: Notification) {
        window = nil
        onClose()
    }

    func update(_ status: MonitorStatus, automatic: Bool, monitoring: Bool, busy: Bool) {
        guard window != nil else { return }
        planLabel.stringValue = monitoring ? status.plan.label : "监测已暂停"
        planLabel.textColor = color(for: status.plan, monitoring: monitoring)
        detailLabel.stringValue = status.antigravity == .unverified ? status.detail
            : "\(status.detail)\nAntigravity · \(status.antigravity.rawValue)"
        if let result = status.companyClaude {
            detailLabel.stringValue += "\n公司 Claude · " + result
        }
        linkLabel.stringValue = "物理链路：" + (status.link ?? "未找到可用网卡")
        let directRegion = status.directRegion?.country ?? "未知"
        let proxyRegion = status.region?.country ?? "未知"
        regionLabel.stringValue = "出口地区：直连 \(directRegion) · 代理 \(proxyRegion)"
        nodeLabel.stringValue = "当前节点：" + (status.current ?? "未选择")
            + (status.group.map { "（策略组 \($0)）" } ?? "")
        coreLabel.stringValue = [status.version.map { "Mihomo \($0)" }, status.address,
                                 status.checked.map { "检测于 \($0.formatted(date: .omitted, time: .standard))" }]
            .compactMap { $0 }.joined(separator: " · ")
        notesLabel.stringValue = status.notes.isEmpty ? "" : status.notes.joined(separator: "\n")
        automaticBox.state = automatic ? .on : .off
        checkButton.isEnabled = monitoring && !busy
        scanButton.isEnabled = monitoring && !busy && !status.nodes.isEmpty
        for service in Service.allCases {
            guard let row = rows[service] else { continue }
            row.direct.stringValue = describe(status.directSites[service])
            row.direct.textColor = tint(status.directSites[service])
            row.proxy.stringValue = describe(status.sites[service])
            row.proxy.textColor = tint(status.sites[service])
        }
    }

    private func describe(_ result: SiteResult?) -> String {
        guard let result else { return "待检测" }
        if let milliseconds = result.milliseconds {
            return result.note == nil ? "通 · \(milliseconds) ms" : "通 · \(milliseconds) ms · \(result.note ?? "")"
        }
        return "不通 · " + (result.note ?? "无响应")
    }

    private func tint(_ result: SiteResult?) -> NSColor {
        guard let result else { return .secondaryLabelColor }
        return result.passed ? .systemGreen : .systemRed
    }

    private func color(for plan: Plan, monitoring: Bool) -> NSColor {
        guard monitoring else { return .secondaryLabelColor }
        switch plan {
        case .directReady: return .systemGreen
        case .directBlocked, .suspended: return .systemOrange
        case .takeover: return .systemBlue
        case .connecting: return .secondaryLabelColor
        }
    }

    private func build() -> NSView {
        let plan = planLabel
        plan.font = .systemFont(ofSize: 17, weight: .semibold)
        plan.isSelectable = false
        let detail = detailLabel
        detail.font = .systemFont(ofSize: 12)
        detail.textColor = .secondaryLabelColor
        detail.isSelectable = false

        var gridViews: [NSView] = [row(views: [cell("站点", width: Self.nameWidth, bold: true),
                                               cell("Wi-Fi 直连（不经 Clash）", width: Self.cellWidth, bold: true),
                                               cell("Clash 代理", width: Self.cellWidth, bold: true)])]
        for service in Service.allCases {
            let direct = cell("", width: Self.cellWidth)
            let proxy = cell("", width: Self.cellWidth)
            rows[service] = (direct, proxy)
            gridViews.append(row(views: [cell(service.rawValue, width: Self.nameWidth), direct, proxy]))
        }
        let grid = NSStackView(views: gridViews)
        grid.orientation = .vertical
        grid.alignment = .leading
        grid.spacing = 8

        automaticBox.target = self
        automaticBox.action = #selector(toggleAutomatic)
        automaticBox.setContentHuggingPriority(.defaultLow, for: .horizontal)
        checkButton.target = self
        checkButton.action = #selector(checkNow)
        scanButton.target = self
        scanButton.action = #selector(scanNow)
        let buttons = row(views: [checkButton, scanButton])

        let notes = notesLabel
        notes.font = .systemFont(ofSize: 11)
        notes.textColor = .secondaryLabelColor
        notes.isSelectable = false

        let info = [linkLabel, regionLabel, nodeLabel, coreLabel].map { field -> NSTextField in
            field.font = .systemFont(ofSize: 12)
            field.textColor = .secondaryLabelColor
            field.isSelectable = false
            return field
        }

        let stack = NSStackView(views: [plan, detail, separator(), grid, separator(),
                                        automaticBox, buttons] + info + [notes])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 12
        stack.edgeInsets = NSEdgeInsets(top: 18, left: 20, bottom: 18, right: 20)
        stack.translatesAutoresizingMaskIntoConstraints = false

        let container = NSView()
        container.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            stack.topAnchor.constraint(equalTo: container.topAnchor),
            stack.bottomAnchor.constraint(lessThanOrEqualTo: container.bottomAnchor),
            container.widthAnchor.constraint(greaterThanOrEqualToConstant: 720)
        ])
        return container
    }

    private func separator() -> NSBox {
        let box = NSBox()
        box.boxType = .separator
        box.widthAnchor.constraint(equalToConstant: Self.contentWidth).isActive = true
        return box
    }

    /// 固定高度的横向行：避免自动布局把行压成 0 高。
    private func row(views: [NSView]) -> NSStackView {
        let stack = NSStackView(views: views)
        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = 8
        stack.heightAnchor.constraint(greaterThanOrEqualToConstant: 20).isActive = true
        return stack
    }

    /// 表格单元格：定宽 + 行数上限 + 尾部截断，保证长节点名不撑破布局。
    private func cell(_ text: String, width: CGFloat, bold: Bool = false) -> NSTextField {
        let field = NSTextField(labelWithString: text)
        field.font = bold ? .systemFont(ofSize: 12, weight: .semibold)
            : .monospacedDigitSystemFont(ofSize: 12, weight: .regular)
        field.lineBreakMode = .byTruncatingTail
        field.maximumNumberOfLines = 1
        field.translatesAutoresizingMaskIntoConstraints = false
        field.widthAnchor.constraint(equalToConstant: width).isActive = true
        field.heightAnchor.constraint(greaterThanOrEqualToConstant: 18).isActive = true
        return field
    }

    @objc private func toggleAutomatic() { onAutomatic(automaticBox.state == .on) }
    @objc private func checkNow() { onCheck() }
    @objc private func scanNow() { onScan() }
}
