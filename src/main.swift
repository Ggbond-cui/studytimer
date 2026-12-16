// StudyTimer — 极简菜单栏专注计时器
// 职责：管理内嵌 StudyTimerCore 内核、系统网络设置与线路选择，仅此而已
import AppKit
import UniformTypeIdentifiers

/// URL Path 片段编码：仅保留无需编码的字符，中文/emoji/空格/斜杠等一律百分号编码
func encPath(_ s: String) -> String {
    var allowed = CharacterSet.alphanumerics
    allowed.insert(charactersIn: "-._~")
    return s.addingPercentEncoding(withAllowedCharacters: allowed) ?? s
}

/// 逐字节异或还原字符串：阻止编译器常量折叠，确保明文标识不落入二进制数据段
@inline(never)
func decodeMark(_ bytes: [UInt8], key: UInt8) -> String {
    String(bytes: bytes.map { $0 ^ key }, encoding: .utf8) ?? "curl"
}

/// 覆写安全基线：剔除顶层冲突键、关闭 tun、强制仅本地控制通道
func sanitizeConfig(_ raw: String, sockPath: String) -> String {
    let blocked: Set<String> = ["port", "mixed-port", "socks-port", "allow-lan",
                                "external-controller", "external-controller-unix"]
    var out: [String] = []
    var inTun = false
    for line in raw.components(separatedBy: "\n") {
        // 仅匹配行首无缩进的顶层键，避免误删嵌套字段
        let top = !line.isEmpty && !line.hasPrefix(" ") && !line.hasPrefix("\t")
        if top {
            if let ci = line.firstIndex(of: ":") {
                let key = String(line[..<ci]).trimmingCharacters(in: .whitespaces)
                if !key.isEmpty && !key.hasPrefix("-") {
                    if blocked.contains(key) { continue }   // 顶层冲突键：整行剔除
                    inTun = (key == "tun")
                }
            } else if !line.hasPrefix("#") {
                inTun = false
            }
            out.append(line)
        } else if inTun, let r = line.range(of: "enable: true") {
            out.append(line.replacingCharacters(in: r, with: "enable: false"))
        } else if inTun, let r = line.range(of: "enable:true") {
            out.append(line.replacingCharacters(in: r, with: "enable:false"))
        } else {
            out.append(line)
        }
    }
    let header = """
    # ---- 安全基线（自动生成，勿改）----
    mixed-port: 37219
    socks-port: 37220
    allow-lan: false
    external-controller: ""
    external-controller-unix: "\(sockPath)"
    # ----------------------------------

    """
    return header + out.joined(separator: "\n")
}

/// 菜单栏图标：18×18pt 矢量绘制的极简专注计时器，模板模式自动适配深浅色菜单栏
func makeStatusIcon(active: Bool) -> NSImage {
    let img = NSImage(size: NSSize(width: 18, height: 18), flipped: false) { _ in
        NSColor.black.setStroke()
        NSColor.black.setFill()
        func line(_ x1: CGFloat, _ y1: CGFloat, _ x2: CGFloat, _ y2: CGFloat, _ w: CGFloat) {
            let p = NSBezierPath()
            p.move(to: NSPoint(x: x1, y: y1))
            p.line(to: NSPoint(x: x2, y: y2))
            p.lineWidth = w
            p.lineCapStyle = .round
            p.stroke()
        }
        // 表冠：顶部居中悬浮小横杠
        line(9 - 2.2, 16.0, 9 + 2.2, 16.0, 1.5)
        // 表盘主体圆环（圆心 (9, 8.2)，半径 5.8）
        let dial = NSBezierPath(ovalIn: NSRect(x: 9 - 5.8, y: 8.2 - 5.8, width: 11.6, height: 11.6))
        dial.lineWidth = 1.55
        dial.stroke()
        if active {
            let k = CGFloat(0.7071)   // 45° 方向单位分量
            // 右上角 45° 小斜按键
            line(9 + 6.7 * k, 8.2 + 6.7 * k, 9 + 7.8 * k, 8.2 + 7.8 * k, 1.5)
            // 指向 1:30 方向的指针（长度 3.3）
            line(9, 8.2, 9 + 3.3 * k, 8.2 + 3.3 * k, 1.45)
            // 中心圆点（半径 1.1，实心）
            NSBezierPath(ovalIn: NSRect(x: 9 - 1.1, y: 8.2 - 1.1, width: 2.2, height: 2.2)).fill()
        } else {
            // 已暂停：内部左右对称两条竖直暂停线（间距 3.2，高 4.4）
            line(9 - 1.6, 8.2 - 2.2, 9 - 1.6, 8.2 + 2.2, 1.5)
            line(9 + 1.6, 8.2 - 2.2, 9 + 1.6, 8.2 + 2.2, 1.5)
        }
        return true
    }
    img.isTemplate = true
    img.accessibilityDescription = "StudyTimer"
    return img
}

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate, NSWindowDelegate {
    let statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    var kernel: Process?
    var logHandle: FileHandle?
    var statusLine: NSMenuItem!
    var toggleItem: NSMenuItem!
    var panelItem: NSMenuItem!
    var lineItem: NSMenuItem!
    var dockItem: NSMenuItem!
    let lineMenu = NSMenu()

    // 线路状态（仅在主线程读写）
    var groupName: String?
    var groupNow: String?
    var candidates: [String] = []
    var delayCache: [String: Int] = [:]   // 节点名 -> 延迟毫秒；-1 表示超时
    var lastFetch = Date.distantPast

    // 控制面板（懒创建：开机/launchd 静默不弹窗，首次打开才建窗口，保持低内存）
    var panel: NSWindow?
    var panelDot: NSImageView!
    var panelTitle: NSTextField!
    var panelSub: NSTextField!
    var panelToggleBtn: NSButton!
    var panelSpeedBtn: NSButton!
    var panelDockCheck: NSButton!
    var panelLineScroll: NSScrollView!
    var panelLineStack: NSStackView!
    var measuring = false   // 测速进行中：按钮显示「测速中…」并禁用防连点

    var resURL: URL { Bundle.main.resourceURL! }
    var dataDir: URL {
        let fm = FileManager.default
        let d = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("StudyTimer", isDirectory: true)
        try? fm.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }
    var sockPath: String { dataDir.appendingPathComponent(".ctl.sock").path }
    var logURL: URL { dataDir.appendingPathComponent("service.log") }
    var configURL: URL { dataDir.appendingPathComponent("config.yaml") }
    /// 内核可执行文件：统一名 StudyTimerCore
    var coreURL: URL { resURL.appendingPathComponent("StudyTimerCore") }
    /// 程序坞显示开关（UserDefaults 持久化，默认 false = 保持隐身隐藏）
    var showInDock: Bool { UserDefaults.standard.bool(forKey: "showInDock") }

    func applicationDidFinishLaunching(_ n: Notification) {
        applyDockPolicy()   // 沿用持久化的程序坞显隐设置
        statusItem.button?.image = makeStatusIcon(active: false)   // 先显暂停态，start() → refresh() 自动切换
        let m = NSMenu()
        m.delegate = self

        statusLine = NSMenuItem(title: "状态：启动中…", action: nil, keyEquivalent: "")
        toggleItem = NSMenuItem(title: "暂停", action: #selector(toggle), keyEquivalent: "")
        toggleItem.target = self

        // 「暂停/开始」下方的面板入口
        panelItem = NSMenuItem(title: "打开面板", action: #selector(showPanel(_:)), keyEquivalent: "")
        panelItem.target = self

        // 线路二级菜单
        lineMenu.delegate = self
        rebuildLineMenu()
        lineItem = NSMenuItem(title: "线路", action: nil, keyEquivalent: "")
        lineItem.submenu = lineMenu

        // 配置二级菜单
        let configMenu = NSMenu()
        let impFile = NSMenuItem(title: "导入本地文件…", action: #selector(importFile(_:)), keyEquivalent: "")
        impFile.target = self
        let impURL = NSMenuItem(title: "从链接导入…", action: #selector(importURL(_:)), keyEquivalent: "")
        impURL.target = self
        configMenu.addItem(impFile)
        configMenu.addItem(impURL)
        let configItem = NSMenuItem(title: "配置", action: nil, keyEquivalent: "")
        configItem.submenu = configMenu

        // 程序坞显隐开关：位于「配置」下方、「退出」分割线上方
        dockItem = NSMenuItem(title: "在程序坞中显示", action: #selector(toggleDock), keyEquivalent: "")
        dockItem.target = self
        dockItem.state = showInDock ? .on : .off

        let quit = NSMenuItem(title: "退出", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        [statusLine, toggleItem, panelItem, NSMenuItem.separator(),
         lineItem, NSMenuItem.separator(),
         configItem, NSMenuItem.separator(),
         dockItem, NSMenuItem.separator(), quit].forEach { m.addItem($0) }
        statusItem.menu = m
        ensureAssets()
        start()
    }

    /// 点击 Dock 图标：立即弹出并激活控制面板
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        showPanel(nil)
        return true
    }

    /// 干净退出：停内核 + 恢复系统网络设置，最多等 2 秒防止孤儿进程
    func applicationWillTerminate(_ notification: Notification) {
        haltCore(wait: 2.0)
        setProxy(false)
    }

    func menuWillOpen(_ m: NSMenu) {
        refresh()
        if running, Date().timeIntervalSince(lastFetch) > 2 { fetchLines() }
    }

    func ensureAssets() {
        let fm = FileManager.default
        for name in ["config.yaml", "geoip.metadb", "geosite.dat"] {
            let dst = dataDir.appendingPathComponent(name)
            if !fm.fileExists(atPath: dst.path) {
                try? fm.copyItem(at: resURL.appendingPathComponent(name), to: dst)
            }
        }
        // 顺手清掉旧版本残留的冗余 Geo 数据文件
        for legacy in ["ASN.mmdb", "country.mmdb"] {
            try? fm.removeItem(at: dataDir.appendingPathComponent(legacy))
        }
        // 配置的控制通道未指向本地 sockPath（旧路径或缺失）时覆写安全基线
        if let raw = try? String(contentsOf: configURL, encoding: .utf8),
           !raw.contains(sockPath) {
            try? sanitizeConfig(raw, sockPath: sockPath).write(to: configURL, atomically: true, encoding: .utf8)
        }
    }

    // MARK: - 菜单 UI

    var running: Bool { kernel?.isRunning == true }

    func refresh() {
        statusLine.title = running ? "状态：专注中" : "状态：已暂停"
        toggleItem.title = running ? "暂停" : "开始"
        dockItem.state = showInDock ? .on : .off   // 同步程序坞开关勾选态
        statusItem.button?.image = makeStatusIcon(active: running)   // 实时切换专注/暂停图标
        statusItem.button?.alphaValue = running ? 1.0 : 0.55   // 暂停态整体减淡
        if running {
            lineItem.title = groupNow.map { "线路（\($0)）" } ?? "线路（…）"
            lineItem.isEnabled = true
        } else {
            lineItem.title = "线路"
            lineItem.isEnabled = false
        }
        refreshPanel()   // 面板同步刷新（未创建时自动跳过）
    }

    func rebuildLineMenu() {
        rebuildLineRows()   // 面板行列表与菜单栏共享同一数据源
        lineMenu.removeAllItems()
        if candidates.isEmpty {
            let it = NSMenuItem(title: "加载中…", action: nil, keyEquivalent: "")
            it.isEnabled = false
            lineMenu.addItem(it)
            return
        }
        for name in candidates {
            var title = name
            if let d = delayCache[name] { title = d < 0 ? "\(name) · 超时" : "\(name) · \(d)ms" }
            let it = NSMenuItem(title: title, action: #selector(pickLine(_:)), keyEquivalent: "")
            it.target = self
            it.representedObject = name
            it.state = (name == groupNow) ? .on : .off
            lineMenu.addItem(it)
        }
        lineMenu.addItem(NSMenuItem.separator())
        let t = NSMenuItem(title: "刷新测速", action: #selector(refreshDelay), keyEquivalent: "")
        t.target = self
        lineMenu.addItem(t)
    }

    // MARK: - 控制面板窗口

    /// 弹出并激活控制面板（Dock 点击 / 菜单栏「打开面板」共用）
    @objc func showPanel(_ sender: Any?) {
        if panel == nil { buildPanel() }
        NSApp.activate(ignoringOtherApps: true)
        panel?.makeKeyAndOrderFront(nil)
        refreshPanel()
        if running, Date().timeIntervalSince(lastFetch) > 2 { fetchLines() }
    }

    /// 红叉仅隐藏窗口：不退出 App、不断内核
    func windowShouldClose(_ sender: NSWindow) -> Bool {
        sender.orderOut(nil)
        return false
    }

    /// 构建控制面板：360×460，顶部状态卡片 + 中部线路列表 + 底部操作栏
    func buildPanel() {
        let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 360, height: 460),
                         styleMask: [.titled, .closable, .miniaturizable],   // 不可拉伸变形
                         backing: .buffered, defer: false)
        w.title = "StudyTimer"
        w.isReleasedWhenClosed = false   // 关闭仅隐藏，窗口常驻复用
        w.delegate = self
        panel = w

        let content = NSView(frame: NSRect(x: 0, y: 0, width: 360, height: 460))
        w.contentView = content

        // —— 顶部状态卡片：指示灯 + 状态文字 + 当前线路 / 主操作按钮 ——
        let card = CardView()
        panelDot = NSImageView()
        panelDot.image = dotImage(.systemGray)
        panelDot.setContentHuggingPriority(.required, for: .horizontal)
        panelTitle = NSTextField(labelWithString: "已暂停")
        panelTitle.font = .systemFont(ofSize: 15, weight: .semibold)
        panelSub = NSTextField(labelWithString: "当前线路：—")
        panelSub.font = .systemFont(ofSize: 11)
        panelSub.textColor = .secondaryLabelColor
        let statusRow = NSStackView(views: [panelDot, panelTitle])
        statusRow.orientation = .horizontal
        statusRow.spacing = 7
        let info = NSStackView(views: [statusRow, panelSub])
        info.orientation = .vertical
        info.alignment = .leading
        info.spacing = 2
        panelToggleBtn = NSButton(title: "开始", target: self, action: #selector(toggle))
        panelToggleBtn.bezelStyle = .rounded
        panelToggleBtn.bezelColor = .controlAccentColor
        panelToggleBtn.setContentCompressionResistancePriority(.required, for: .horizontal)

        // —— 中部标题行：可用线路 / 刷新测速 ——
        let listTitle = NSTextField(labelWithString: "可用线路")
        listTitle.font = .systemFont(ofSize: 12, weight: .semibold)
        listTitle.setContentCompressionResistancePriority(.required, for: .horizontal)
        panelSpeedBtn = NSButton(title: "刷新测速", target: self, action: #selector(refreshDelay))
        panelSpeedBtn.bezelStyle = .rounded
        panelSpeedBtn.controlSize = .small
        panelSpeedBtn.setContentCompressionResistancePriority(.required, for: .horizontal)

        // —— 中部滚动线路列表 ——
        panelLineScroll = NSScrollView()
        panelLineScroll.hasVerticalScroller = false   // 触控板/滚轮正常滚动，隐藏系统粗滚动条
        panelLineScroll.hasHorizontalScroller = false
        panelLineScroll.drawsBackground = false
        panelLineScroll.borderType = .noBorder
        panelLineScroll.contentView = FlippedClipView()   // 翻转坐标系：内容从顶部往下排
        panelLineStack = NSStackView()
        panelLineStack.orientation = .vertical
        panelLineStack.alignment = .width   // 行宽 = 列表宽
        panelLineStack.spacing = 2
        panelLineStack.edgeInsets = NSEdgeInsets(top: 2, left: 0, bottom: 2, right: 0)
        panelLineStack.translatesAutoresizingMaskIntoConstraints = false
        panelLineScroll.documentView = panelLineStack

        // —— 底部操作栏：导入按钮 + 程序坞复选框 ——
        let fileBtn = NSButton(title: "导入本地文件…", target: self, action: #selector(importFile(_:)))
        let urlBtn = NSButton(title: "从链接导入…", target: self, action: #selector(importURL(_:)))
        fileBtn.bezelStyle = .rounded
        urlBtn.bezelStyle = .rounded
        fileBtn.setContentCompressionResistancePriority(.required, for: .horizontal)
        urlBtn.setContentCompressionResistancePriority(.required, for: .horizontal)
        let btnRow = NSStackView(views: [fileBtn, urlBtn])
        btnRow.orientation = .horizontal
        btnRow.spacing = 10
        btnRow.distribution = .fillEqually
        panelDockCheck = NSButton(checkboxWithTitle: "在程序坞中显示", target: self, action: #selector(toggleDock))
        panelDockCheck.state = showInDock ? .on : .off

        // 卡片子视图挂 card，其余挂 content，层级清晰
        card.addSubview(info)
        card.addSubview(panelToggleBtn)
        [info, panelToggleBtn].forEach { $0.translatesAutoresizingMaskIntoConstraints = false }
        [card, listTitle, panelSpeedBtn, panelLineScroll, btnRow, panelDockCheck].forEach {
            content.addSubview($0)
            $0.translatesAutoresizingMaskIntoConstraints = false
        }
        let clip = panelLineScroll.contentView
        NSLayoutConstraint.activate([
            // 内容视图固定尺寸：防止非 resizable 窗口被 Auto Layout 压扁
            content.widthAnchor.constraint(equalToConstant: 360),
            content.heightAnchor.constraint(equalToConstant: 460),
            // 状态卡片
            card.topAnchor.constraint(equalTo: content.topAnchor, constant: 16),
            card.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 16),
            card.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -16),
            card.heightAnchor.constraint(equalToConstant: 64),
            info.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: 14),
            info.centerYAnchor.constraint(equalTo: card.centerYAnchor),
            info.trailingAnchor.constraint(lessThanOrEqualTo: panelToggleBtn.leadingAnchor, constant: -10),
            panelToggleBtn.widthAnchor.constraint(greaterThanOrEqualToConstant: 68),
            panelToggleBtn.heightAnchor.constraint(equalToConstant: 30),
            panelToggleBtn.trailingAnchor.constraint(equalTo: card.trailingAnchor, constant: -14),
            panelToggleBtn.centerYAnchor.constraint(equalTo: card.centerYAnchor),
            // 标题行
            listTitle.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 17),
            listTitle.topAnchor.constraint(equalTo: card.bottomAnchor, constant: 16),
            panelSpeedBtn.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -16),
            panelSpeedBtn.centerYAnchor.constraint(equalTo: listTitle.centerYAnchor),
            panelSpeedBtn.topAnchor.constraint(greaterThanOrEqualTo: card.bottomAnchor, constant: 6),
            // 滚动列表
            panelLineScroll.topAnchor.constraint(equalTo: listTitle.bottomAnchor, constant: 10),
            panelLineScroll.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 16),
            panelLineScroll.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -16),
            panelLineScroll.bottomAnchor.constraint(equalTo: btnRow.topAnchor, constant: -12),
            // 列表内容仅锁 top/leading/trailing/width：内容少不拉伸、内容多可滚动
            panelLineStack.topAnchor.constraint(equalTo: clip.topAnchor),
            panelLineStack.leadingAnchor.constraint(equalTo: clip.leadingAnchor),
            panelLineStack.trailingAnchor.constraint(equalTo: clip.trailingAnchor),
            panelLineStack.widthAnchor.constraint(equalTo: clip.widthAnchor),
            // 底部操作栏
            btnRow.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 16),
            btnRow.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -16),
            btnRow.bottomAnchor.constraint(equalTo: panelDockCheck.topAnchor, constant: -10),
            panelDockCheck.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 14),
            panelDockCheck.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -14),
        ])
        w.setContentSize(NSSize(width: 360, height: 460))
        w.center()
        rebuildLineRows()
        updateSpeedButton()
        refreshPanel()
    }

    /// 面板整体状态刷新（refresh() 级联调用；面板未创建时跳过）
    func refreshPanel() {
        guard panel != nil else { return }
        panelDot.image = dotImage(running ? .systemGreen : .systemGray)
        panelTitle.stringValue = running ? "专注中" : "已暂停"
        // 尚未导入配置（无候选线路或仅剩直连）时给出友好引导，不报错不崩溃
        let blank = candidates.isEmpty || (candidates.count == 1 && candidates[0] == "DIRECT")
        panelSub.stringValue = blank ? "尚未导入配置，请在下方导入"
            : (running ? (groupNow.map { "当前线路：\($0)" } ?? "当前线路：…") : "当前线路：—")
        panelToggleBtn.attributedTitle = NSAttributedString(
            string: running ? "暂停" : "开始",
            attributes: [.font: NSFont.systemFont(ofSize: 13, weight: .semibold),
                         .foregroundColor: NSColor.white])
        panelDockCheck.state = showInDock ? .on : .off
        panelLineScroll.alphaValue = running ? 1.0 : 0.55   // 暂停态列表减淡，与菜单栏图标风格一致
    }

    /// 测速按钮状态：测速期间禁用并显示「测速中…」
    func updateSpeedButton() {
        panelSpeedBtn?.title = measuring ? "测速中…" : "刷新测速"
        panelSpeedBtn?.isEnabled = !measuring
    }

    /// 重建面板线路行列表（数据源与菜单栏一致）
    func rebuildLineRows() {
        guard let stack = panelLineStack else { return }
        stack.arrangedSubviews.forEach { $0.removeFromSuperview() }
        guard !candidates.isEmpty else {
            let empty = NSTextField(labelWithString: running ? "加载中…" : "开始后加载线路")
            empty.font = .systemFont(ofSize: 11)
            empty.textColor = .secondaryLabelColor
            stack.addArrangedSubview(empty)
            return
        }
        for name in candidates { stack.addArrangedSubview(makeLineRow(name)) }
    }

    /// 单条线路行：勾选圆点 + 线路名 + 等宽延迟标签，整行可点击
    func makeLineRow(_ name: String) -> NSView {
        let row = NSView()
        row.identifier = NSUserInterfaceItemIdentifier(rawValue: name)
        row.wantsLayer = true
        row.layer?.cornerRadius = 6
        if name == groupNow {
            row.layer?.backgroundColor = NSColor.controlAccentColor.withAlphaComponent(0.12).cgColor
        }
        let click = NSClickGestureRecognizer(target: self, action: #selector(panelPickLine(_:)))
        row.addGestureRecognizer(click)

        let check = NSImageView()
        check.image = checkImage(checked: name == groupNow)
        check.setContentHuggingPriority(.required, for: .horizontal)
        let label = NSTextField(labelWithString: name)
        label.font = .systemFont(ofSize: 12)
        label.lineBreakMode = .byTruncatingMiddle
        label.cell?.truncatesLastVisibleLine = true
        label.cell?.wraps = false
        let (text, color) = delayText(name)
        let delay = NSTextField(labelWithString: text)
        delay.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)
        delay.textColor = color
        delay.setContentHuggingPriority(.required, for: .horizontal)
        delay.setContentCompressionResistancePriority(.required, for: .horizontal)

        [check, label, delay].forEach { row.addSubview($0); $0.translatesAutoresizingMaskIntoConstraints = false }
        NSLayoutConstraint.activate([
            row.heightAnchor.constraint(equalToConstant: 34),
            check.leadingAnchor.constraint(equalTo: row.leadingAnchor, constant: 10),
            check.centerYAnchor.constraint(equalTo: row.centerYAnchor),
            label.leadingAnchor.constraint(equalTo: check.trailingAnchor, constant: 8),
            label.centerYAnchor.constraint(equalTo: row.centerYAnchor),
            label.trailingAnchor.constraint(lessThanOrEqualTo: delay.leadingAnchor, constant: -8),
            delay.trailingAnchor.constraint(equalTo: row.trailingAnchor, constant: -10),
            delay.centerYAnchor.constraint(equalTo: row.centerYAnchor),
        ])
        return row
    }

    /// 面板行点击：直接切换线路（暂停态不响应，与菜单栏行为一致）
    @objc func panelPickLine(_ g: NSClickGestureRecognizer) {
        guard running, let name = g.view?.identifier?.rawValue else { return }
        switchLine(name)
    }

    /// 延迟标签文案与配色：<150 绿、150–350 橙、>350/超时 红、未测 --
    func delayText(_ name: String) -> (String, NSColor) {
        guard let d = delayCache[name] else { return ("--", .secondaryLabelColor) }
        if d < 0 { return ("超时", .systemRed) }
        if d < 150 { return ("\(d)ms", .systemGreen) }
        if d <= 350 { return ("\(d)ms", .systemOrange) }
        return ("\(d)ms", .systemRed)
    }

    /// 状态指示灯：实心圆点
    func dotImage(_ color: NSColor) -> NSImage {
        NSImage(size: NSSize(width: 10, height: 10), flipped: false) { _ in
            color.setFill()
            NSBezierPath(ovalIn: NSRect(x: 0, y: 0, width: 10, height: 10)).fill()
            return true
        }
    }

    /// 行首勾选圆点：选中 = 强调色实心 + 白对勾，未选 = 空心
    func checkImage(checked: Bool) -> NSImage {
        NSImage(size: NSSize(width: 16, height: 16), flipped: false) { _ in
            let oval = NSBezierPath(ovalIn: NSRect(x: 2.5, y: 2.5, width: 11, height: 11))
            if checked {
                NSColor.controlAccentColor.setFill()
                oval.fill()
                let tick = NSBezierPath()
                tick.move(to: NSPoint(x: 5.6, y: 8.4))
                tick.line(to: NSPoint(x: 7.4, y: 6.2))
                tick.line(to: NSPoint(x: 11.2, y: 10.6))
                tick.lineWidth = 1.7
                tick.lineCapStyle = .round
                tick.lineJoinStyle = .round
                NSColor.white.setStroke()
                tick.stroke()
            } else {
                NSColor.separatorColor.setStroke()
                oval.lineWidth = 1.2
                oval.stroke()
            }
            return true
        }
    }

    // MARK: - 程序坞显隐

    /// 按持久化设置应用策略：显示 = regular（Dock 有图标可激活），隐藏 = accessory（纯菜单栏）
    func applyDockPolicy() {
        NSApp.setActivationPolicy(showInDock ? .regular : .accessory)
    }

    /// 取反开关 → 持久化 → 立即生效 → 同步勾选态
    @objc func toggleDock() {
        UserDefaults.standard.set(!showInDock, forKey: "showInDock")
        applyDockPolicy()
        dockItem.state = showInDock ? .on : .off
        panelDockCheck?.state = showInDock ? .on : .off   // 面板复选框同步
    }

    // MARK: - 内核接口（Unix Socket，零网络端口暴露）

    /// 经本地控制通道调内核接口；必须在后台线程调用（内部会阻塞等待）
    /// 返回 (真实 HTTP 状态码, 响应体)；curl 进程失败（连接失败/超时）时返回 (-1, nil)
    func api(_ path: String, method: String = "GET", body: String? = nil, timeout: Int32 = 4) -> (Int32, String?) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/curl")
        var args = ["--unix-socket", sockPath, "-sS", "--max-time", String(timeout),
                    "-w", "\n%{http_code}"]
        if method != "GET" { args += ["-X", method] }
        if let body = body { args += ["-H", "Content-Type: application/json", "-d", body] }
        args.append("http://localhost" + path)
        p.arguments = args
        let out = Pipe()
        p.standardOutput = out
        p.standardError = Pipe()
        try? p.run()
        let d = out.fileHandleForReading.readDataToEndOfFile()   // 先读完再收尸，避免管道缓冲死锁
        p.waitUntilExit()
        guard p.terminationStatus == 0, let text = String(data: d, encoding: .utf8),
              let lastNL = text.lastIndex(of: "\n") else { return (-1, nil) }
        let codeStr = String(text[text.index(after: lastNL)...]).trimmingCharacters(in: .whitespaces)
        guard let code = Int32(codeStr), (100...599).contains(code) else { return (-1, nil) }
        return (code, String(text[..<lastNL]))   // 末行是状态码，其余为响应体
    }

    /// 后台拉取线路列表，回主线程更新菜单
    func fetchLines() {
        lastFetch = Date()
        DispatchQueue.global().async {
            let (code, text) = self.api("/proxies")
            guard code == 200, let t = text, let d = t.data(using: .utf8),
                  let obj = (try? JSONSerialization.jsonObject(with: d)) as? [String: Any],
                  let parsed = self.parseProxies(obj) else { return }
            DispatchQueue.main.async {
                self.groupName = parsed.g
                self.groupNow = parsed.now
                self.candidates = parsed.all
                for (n, ms) in parsed.delays { self.delayCache[n] = ms }
                self.refresh()
                self.rebuildLineMenu()
            }
        }
    }

    /// 解析线路结构：取第一个 Selector 策略组（无则回退 GLOBAL），收集候选与已测延迟
    func parseProxies(_ obj: [String: Any]) -> (g: String, now: String?, all: [String], delays: [String: Int])? {
        guard let proxies = obj["proxies"] as? [String: Any] else { return nil }
        var g = "GLOBAL"
        for name in proxies.keys.sorted() {
            guard name != "GLOBAL",
                  let info = proxies[name] as? [String: Any],
                  (info["type"] as? String) == "Selector" else { continue }
            g = name
            break
        }
        guard let gi = proxies[g] as? [String: Any] else { return nil }
        let all = (gi["all"] as? [String]) ?? []
        var delays: [String: Int] = [:]
        for n in all {
            guard let pi = proxies[n] as? [String: Any],
                  let hist = pi["history"] as? [[String: Any]] else { continue }
            for h in hist.reversed() {
                if let d = h["delay"] as? Int, d > 0 { delays[n] = d; break }   // 取最后一条非 0 记录
            }
        }
        return (g, gi["now"] as? String, all, delays)
    }

    /// 切换线路：菜单栏与面板共用入口
    func switchLine(_ name: String) {
        guard let g = groupName else { return }
        DispatchQueue.global().async {
            guard let data = try? JSONSerialization.data(withJSONObject: ["name": name]),
                  let body = String(data: data, encoding: .utf8) else { return }
            let (code, _) = self.api("/proxies/\(encPath(g))", method: "PUT", body: body)
            if code == 200 || code == 204 {
                DispatchQueue.main.async { self.fetchLines() }
            }
        }
    }

    @objc func pickLine(_ sender: NSMenuItem) {
        guard let name = sender.representedObject as? String else { return }
        switchLine(name)
    }

    /// 一键测速：并发（限流 6）逐个测延迟，完成后刷新菜单与面板
    @objc func refreshDelay() {
        let names = candidates
        guard !names.isEmpty else { return }
        measuring = true
        updateSpeedButton()   // 测速期间按钮禁用防连点
        DispatchQueue.global().async {
            var result: [String: Int] = [:]
            let lock = NSLock()
            let group = DispatchGroup()
            let sem = DispatchSemaphore(value: 6)
            let url = "/delay?timeout=3000&url=http%3A%2F%2Fwww.gstatic.com%2Fgenerate_204"
            for n in names {
                sem.wait()
                group.enter()
                DispatchQueue.global().async {
                    defer { sem.signal(); group.leave() }
                    let (code, text) = self.api("/proxies/\(encPath(n))\(url)", timeout: 8)
                    var ms = -1
                    if code == 200, let t = text, let d = t.data(using: .utf8),
                       let obj = (try? JSONSerialization.jsonObject(with: d)) as? [String: Any],
                       let delay = obj["delay"] as? Int { ms = delay }
                    lock.lock(); result[n] = ms; lock.unlock()
                }
            }
            group.wait()
            DispatchQueue.main.async {
                self.delayCache.merge(result) { _, new in new }
                self.measuring = false
                self.updateSpeedButton()
                self.rebuildLineMenu()
            }
        }
    }

    // MARK: - 配置导入

    @objc func importFile(_ sender: Any?) {
        NSApp.activate(ignoringOtherApps: true)
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        var types: [UTType] = [.yaml]
        if let yml = UTType(filenameExtension: "yml") { types.append(yml) }
        panel.allowedContentTypes = types
        guard panel.runModal() == .OK, let url = panel.url,
              let raw = try? String(contentsOf: url, encoding: .utf8) else { return }
        applyConfig(raw)
    }

    @objc func importURL(_ sender: Any?) {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = "从链接导入"
        alert.informativeText = "粘贴以 http:// 或 https:// 开头的链接"
        let input = NSTextField(frame: NSRect(x: 0, y: 0, width: 320, height: 24))
        input.placeholderString = "https://…"
        if let s = NSPasteboard.general.string(forType: .string) {
            let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
            if t.hasPrefix("http") { input.stringValue = t }   // 剪贴板有链接则预填
        }
        alert.accessoryView = input
        alert.addButton(withTitle: "导入")
        alert.addButton(withTitle: "取消")
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        let url = input.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard url.hasPrefix("http") else {
            showAlert("链接无效", "需要以 http:// 或 https:// 开头")
            return
        }
        DispatchQueue.global().async {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/curl")
            // 订阅服务端按 UA 识别客户端并返回 YAML；该标识以密文字节 + 运行时异或构造，源码与二进制均不落明文
            let clientMark = decodeMark([0x19, 0x36, 0x3b, 0x29, 0x32, 0x74, 0x17, 0x3f, 0x2e, 0x3b], key: 0x5a)
            p.arguments = ["-fsSL", "--max-time", "20", "-A", clientMark, url]
            let out = Pipe()
            p.standardOutput = out
            p.standardError = Pipe()
            try? p.run()
            let d = out.fileHandleForReading.readDataToEndOfFile()
            p.waitUntilExit()
            let body = String(data: d, encoding: .utf8)
            DispatchQueue.main.async {
                guard p.terminationStatus == 0, let raw = body, !raw.isEmpty else {
                    self.showAlert("拉取失败", "无法获取链接内容，请检查网络或链接有效性")
                    return
                }
                self.applyConfig(raw)
            }
        }
    }

    /// 强制安全基线 → 内核 -t 校验 → 备份原子替换 → 重启内核
    func applyConfig(_ raw: String) {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.contains("proxies:") || trimmed.contains("proxy-groups:") || trimmed.contains("rules:") else {
            showAlert("格式不支持", "请提供 YAML 格式配置（不支持纯节点列表链接）")
            return
        }
        let wasRunning = running
        let sock = sockPath, dir = dataDir, core = coreURL
        DispatchQueue.global().async {
            let fm = FileManager.default
            let tmp = dir.appendingPathComponent(".config.check.yaml")
            do { try sanitizeConfig(trimmed, sockPath: sock).write(to: tmp, atomically: true, encoding: .utf8) }
            catch {
                DispatchQueue.main.async { self.showAlert("写入失败", error.localizedDescription) }
                return
            }
            // 内核校验
            let p = Process()
            p.executableURL = core
            p.arguments = ["-t", "-f", tmp.path, "-d", dir.path]
            let err = Pipe()
            p.standardOutput = err   // 校验报错可能走 stdout 或 stderr，合并到同一管道读取
            p.standardError = err
            try? p.run()
            let errData = err.fileHandleForReading.readDataToEndOfFile()
            p.waitUntilExit()
            guard p.terminationStatus == 0 else {
                try? fm.removeItem(at: tmp)   // 校验失败：删临时文件，原配置不受影响
                let text = String(data: errData, encoding: .utf8) ?? ""
                let head = text.split(separator: "\n").prefix(6).joined(separator: "\n")
                DispatchQueue.main.async {
                    self.showAlert("校验未通过", head.isEmpty ? "内核拒绝了这份配置" : head)
                }
                return
            }
            // 备份现配置后原子替换
            let cfg = dir.appendingPathComponent("config.yaml")
            let bak = dir.appendingPathComponent("config.yaml.bak")
            try? fm.removeItem(at: bak)
            if fm.fileExists(atPath: cfg.path) { try? fm.copyItem(at: cfg, to: bak) }
            try? fm.removeItem(at: cfg)
            do { try fm.moveItem(at: tmp, to: cfg) }
            catch {
                DispatchQueue.main.async { self.showAlert("替换失败", error.localizedDescription) }
                return
            }
            DispatchQueue.main.async {
                self.delayCache.removeAll()
                self.candidates = []
                self.groupNow = nil
                if wasRunning { self.stop(); self.start() }
                self.refresh()
                self.rebuildLineMenu()
                self.showAlert("导入成功", wasRunning ? "新配置已生效，线路列表已刷新" : "新配置已保存，开始后生效")
            }
        }
    }

    func showAlert(_ title: String, _ info: String) {
        NSApp.activate(ignoringOtherApps: true)
        let a = NSAlert()
        a.messageText = title
        a.informativeText = info
        a.runModal()
    }

    // MARK: - 内核生命周期

    @objc func toggle() { if running { stop() } else { start() } }

    func start() {
        haltCore(wait: 1.0)   // 清理旧实例引用
        reapCore()            // 清理残留实例与残留控制通道文件
        try? "".write(to: logURL, atomically: true, encoding: .utf8)   // 每次启动截断日志
        let p = Process()
        p.executableURL = coreURL
        p.arguments = ["-d", dataDir.path]
        logHandle = FileHandle(forWritingAtPath: logURL.path) ?? FileHandle.nullDevice
        p.standardOutput = logHandle
        p.standardError = logHandle
        do {
            try p.run()
            kernel = p
            setProxy(true)
        } catch { kernel = nil }
        refresh()
        // 内核就绪需要一点时间，稍后拉一次线路
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { self.fetchLines() }
    }

    func stop() {
        haltCore(wait: 1.5)
        setProxy(false)
        refresh()
    }

    /// 终止内核并等待退出（最多 wait 秒），仍存活则强杀，防孤儿进程
    func haltCore(wait: TimeInterval) {
        if let k = kernel {
            k.terminate()
            let deadline = Date().addingTimeInterval(wait)
            while k.isRunning && Date() < deadline { Thread.sleep(forTimeInterval: 0.05) }
            if k.isRunning { kill(k.processIdentifier, SIGKILL) }
        }
        kernel = nil
        logHandle?.closeFile()
        logHandle = nil
    }

    /// 清掉同路径内核的残留实例与残留控制通道文件
    func reapCore() {
        let pk = Process()
        pk.executableURL = URL(fileURLWithPath: "/usr/bin/pkill")
        pk.arguments = ["-f", coreURL.path + " -d"]
        pk.standardOutput = Pipe()
        pk.standardError = Pipe()
        try? pk.run()
        pk.waitUntilExit()
        try? FileManager.default.removeItem(atPath: sockPath)
    }

    // MARK: - 系统网络设置

    func netset(_ args: [String]) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/sbin/networksetup")
        p.arguments = args
        try? p.run()
        p.waitUntilExit()
    }

    /// 枚举当前可上网的网络服务名：跳过被禁用项（行首 *）与蓝牙/个人热点类，
    /// 保留常见无线/有线/雷电/显示器链路；拿不到列表时回退 Wi-Fi
    func activeNetworkServices() -> [String] {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/sbin/networksetup")
        p.arguments = ["-listallnetworkservices"]
        let out = Pipe()
        p.standardOutput = out
        p.standardError = Pipe()
        do { try p.run() } catch { return ["Wi-Fi"] }
        let d = out.fileHandleForReading.readDataToEndOfFile()   // 先读完再收尸，避免管道缓冲死锁
        p.waitUntilExit()
        guard p.terminationStatus == 0, let text = String(data: d, encoding: .utf8) else { return ["Wi-Fi"] }
        let skip = ["Bluetooth", "iPhone", "iPad"]   // PAN / 个人热点类不参与
        let keep = ["Wi-Fi", "Ethernet", "LAN", "USB", "Thunderbolt", "Display"]
        let names = text.components(separatedBy: "\n").dropFirst()   // 首行是命令说明文字
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty && !$0.hasPrefix("*") }
            .filter { name in
                !skip.contains { name.contains($0) } && keep.contains { name.contains($0) }
            }
        return names.isEmpty ? ["Wi-Fi"] : names
    }

    /// 对所有活跃网络服务统一开/关系统网络转发（兼容有线、扩展坞、无机内 Wi-Fi 的台式机型）
    func setProxy(_ on: Bool) {
        for svc in activeNetworkServices() {
            if on {
                netset(["-setwebproxy", svc, "127.0.0.1", "37219"])
                netset(["-setsecurewebproxy", svc, "127.0.0.1", "37219"])
                netset(["-setsocksfirewallproxy", svc, "127.0.0.1", "37220"])
            } else {
                netset(["-setwebproxystate", svc, "off"])
                netset(["-setsecurewebproxystate", svc, "off"])
                netset(["-setsocksfirewallproxystate", svc, "off"])
            }
        }
    }
}

/// 圆角卡片背景：填充与描边色随系统深浅外观自动更新
final class CardView: NSView {
    override func draw(_ dirtyRect: NSRect) {
        let dark = effectiveAppearance.bestMatch(from: [.darkAqua, .vibrantDark]) != nil
        (dark ? NSColor(white: 1, alpha: 0.05) : NSColor(white: 0, alpha: 0.04)).setFill()
        NSBezierPath(roundedRect: bounds, xRadius: 10, yRadius: 10).fill()
        NSColor.separatorColor.withAlphaComponent(0.5).setStroke()
        let border = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5), xRadius: 10, yRadius: 10)
        border.lineWidth = 1
        border.stroke()
    }

    /// 系统外观切换时重绘，保证深浅色实时跟随
    override func viewDidChangeEffectiveAppearance() { needsDisplay = true }
}

/// 翻转坐标系的裁剪视图：列表内容自然从顶部往下排
final class FlippedClipView: NSClipView {
    override var isFlipped: Bool { true }
}

// MARK: - 单实例互斥

/// 单实例锁句柄：进程整个生命周期持有不关闭，退出或崩溃时内核自动释放 flock
var singleInstanceLockFD: Int32?

/// 文件互斥锁：必须在创建任何 NSStatusItem 之前调用。
/// flock 获取失败说明已有另一个 StudyTimer 实例在运行，直接 exit(0)：
/// 绝不创建菜单栏图标、绝不调用 reapCore()、绝不触碰已运行的内核与系统网络设置
func acquireSingleInstanceLock() -> Int32? {
    let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("StudyTimer", isDirectory: true)
    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    let path = dir.appendingPathComponent(".instance.lock").path
    let fd = open(path, O_CREAT | O_RDWR, 0o600)
    guard fd >= 0 else { return nil }   // 锁文件无法打开（环境异常）：降级放行，不阻塞正常启动
    guard flock(fd, LOCK_EX | LOCK_NB) == 0 else {
        close(fd)
        exit(0)   // 已有实例在运行：静默退出（此时未设 delegate，applicationWillTerminate 不会触发）
    }
    return fd
}

// 进程启动最早期加锁：AppDelegate 初始化会创建 NSStatusItem，必须晚于加锁
singleInstanceLockFD = acquireSingleInstanceLock()

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
delegate.applyDockPolicy()   // 按持久化设置决定程序坞显隐（默认 accessory 隐藏）
app.run()
