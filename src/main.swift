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

/// 覆写安全基线：剔除顶层冲突键、关闭 tun、强制仅本地控制通道、出站绑定 Wi-Fi（en0）
/// Wi-Fi 断开时按 Fail-Closed 策略停止出站
func sanitizeConfig(_ raw: String, sockPath: String) -> String {
    let blocked: Set<String> = ["port", "mixed-port", "socks-port", "allow-lan",
                                "external-controller", "external-controller-unix",
                                "interface-name"]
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
    interface-name: en0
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
    let configMenu = NSMenu()
    var panelProc: Process?   // 诊断面板桥（st-panel.py）子进程，随用随起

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
    var panelProfileLabel: NSTextField!
    var panelProfilePlusBtn: NSButton!
    var panelProfilePopup: NSPopUpButton!
    var panelProfileDeleteBtn: NSButton!
    // 方案行两组互斥约束：有方案 = 行占位；无方案 = 行收起、标题行直接贴状态卡
    var cRowTop: NSLayoutConstraint!        // 方案行顶 = 状态卡底 + 12
    var cListTop: NSLayoutConstraint!       // 标题行顶 = 方案行底 + 10
    var cListTopEmpty: NSLayoutConstraint!  // 标题行顶 = 状态卡底 + 12（无方案时启用）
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
    /// 多方案目录：每个方案一份独立 YAML
    var profilesDir: URL {
        let d = dataDir.appendingPathComponent("profiles", isDirectory: true)
        try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }
    /// 当前激活方案名（UserDefaults 持久化）
    var activeProfile: String {
        get { UserDefaults.standard.string(forKey: "activeProfile") ?? "" }
        set { UserDefaults.standard.set(newValue, forKey: "activeProfile") }
    }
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

        // 配置二级菜单（方案列表 + 导入/删除入口，随方案库动态重建）
        rebuildConfigMenu()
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
        // 多方案初始化：仅当方案库为空且 config.yaml 含真实节点（老用户升级）时才迁入方案库；
        // 全新安装（空白模板，无节点）保持「无方案」干净态，不造出突兀的「默认方案」
        // 注意：此处 config.yaml 已被上方基线覆写加了头部，不能与模板逐字节比对，按内容特征判断
        let hasRealProxies: Bool = {
            guard let raw = try? String(contentsOf: configURL, encoding: .utf8) else { return false }
            return raw.contains("proxies:") && !raw.contains("proxies: []")
        }()
        if listProfiles().isEmpty, fm.fileExists(atPath: configURL.path), hasRealProxies {
            try? fm.copyItem(at: configURL, to: profilesDir.appendingPathComponent("本机配置.yaml"))
            activeProfile = "本机配置"
        }
        if activeProfile.isEmpty || !listProfiles().contains(activeProfile),
           let first = listProfiles().first {
            activeProfile = first   // 记录缺失或指向已删方案时回退到第一个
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
        syncProfileUI()  // 方案列表与选择栏同步（面板未创建时仅更新菜单栏）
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

    // MARK: - 多方案管理

    /// 列出方案库全部方案名（去后缀、按名称排序）
    /// 方案订阅链接记录（subscription-urls.json：方案名 -> URL），供「更新配置链接」手动拉取。
    /// 仅手动触发使用，App 内无任何定时器（不产生周期性出网特征）
    var subURLFile: URL { dataDir.appendingPathComponent("subscription-urls.json") }

    func loadSubURLs() -> [String: String] {
        guard let d = try? Data(contentsOf: subURLFile),
              let o = try? JSONSerialization.jsonObject(with: d) as? [String: String] else { return [:] }
        return o
    }

    func saveSubURL(_ url: String, for name: String) {
        var m = loadSubURLs()
        m[name] = url
        if let d = try? JSONSerialization.data(withJSONObject: m) {
            try? d.write(to: subURLFile, options: .atomic)
        }
    }

    func dropSubURL(for name: String) {
        var m = loadSubURLs()
        guard m.removeValue(forKey: name) != nil else { return }
        if let d = try? JSONSerialization.data(withJSONObject: m) {
            try? d.write(to: subURLFile, options: .atomic)
        }
    }

    func listProfiles() -> [String] {
        let fm = FileManager.default
        guard let files = try? fm.contentsOfDirectory(atPath: profilesDir.path) else { return [] }
        return files
            .filter { ($0 as NSString).pathExtension.lowercased() == "yaml" }
            .map { ($0 as NSString).deletingPathExtension }
            .sorted()
    }

    /// 方案名净化：剔除路径分隔符与穿越片段及首尾空白，空名回退「方案」
    func sanitizeProfileName(_ raw: String) -> String {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        s = s.components(separatedBy: CharacterSet(charactersIn: "/\\:")).joined()
        while s.contains("..") { s = s.replacingOccurrences(of: "..", with: "") }
        s = s.trimmingCharacters(in: .whitespacesAndNewlines)
        return s.isEmpty ? "方案" : s
    }

    /// 当前生效方案名：记录缺失或指向已删方案时回退列表第一个
    var currentProfile: String {
        let list = listProfiles()
        return list.contains(activeProfile) ? activeProfile : (list.first ?? "")
    }

    /// 一键切换方案：净化覆写当前配置 → 清线路缓存 → 重启内核 → 菜单与面板全量刷新
    func switchProfile(_ name: String) {
        let src = profilesDir.appendingPathComponent("\(name).yaml")
        guard let raw = try? String(contentsOf: src, encoding: .utf8) else {
            showAlert("切换失败", "方案文件不存在或无法读取")
            return
        }
        do { try sanitizeConfig(raw, sockPath: sockPath).write(to: configURL, atomically: true, encoding: .utf8) }
        catch {
            showAlert("写入失败", error.localizedDescription)
            return
        }
        activeProfile = name
        delayCache.removeAll()
        candidates = []
        groupNow = nil
        if running { stop(); start() }
        refresh()
        rebuildLineMenu()
    }

    /// 删除当前方案：仅多方案时允许，二次确认后删除并自动切到剩余第一个
    @objc func deleteCurrentProfile() {
        guard listProfiles().count > 1 else { return }
        let cur = currentProfile
        NSApp.activate(ignoringOtherApps: true)
        let a = NSAlert()
        a.messageText = "删除方案"
        a.informativeText = "确定删除方案「\(cur)」？删除后无法恢复。"
        a.addButton(withTitle: "删除")
        a.addButton(withTitle: "取消")
        guard a.runModal() == .alertFirstButtonReturn else { return }
        try? FileManager.default.removeItem(at: profilesDir.appendingPathComponent("\(cur).yaml"))
        dropSubURL(for: cur)   // 同步清理订阅链接记录
        if let next = listProfiles().first { switchProfile(next) } else { refresh() }
    }

    /// 手动更新当前方案的订阅：与「从链接导入」同一条网络路径，无定时器
    @objc func updateSubscription(_ sender: Any?) {
        let name = currentProfile
        guard let url = loadSubURLs()[name], url.hasPrefix("http") else {
            showAlert("无链接记录", "当前方案不是从链接导入的，无法更新")
            return
        }
        fetchAndApply(url: url, profileName: name)
    }

    /// 打开诊断面板：随用随起 st-panel 桥（仅回环口，退出即消失），已在跑则先重启
    @objc func openDiagPanel(_ sender: Any?) {
        guard FileManager.default.fileExists(atPath: NSHomeDirectory() + "/.local/share/st-panel/panel/index.html") else {
            showAlert("面板资产缺失", "未找到 ~/.local/share/st-panel/panel，请先按 README 安装面板静态资产")
            return
        }
        if let old = panelProc, old.isRunning {
            old.terminate()
            old.waitUntilExit()
        }
        guard let res = Bundle.main.resourcePath else { return }
        let script = URL(fileURLWithPath: res).appendingPathComponent("st-panel.py")
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        p.arguments = [script.path]
        p.standardOutput = Pipe()
        p.standardError = Pipe()
        do { try p.run() } catch {
            showAlert("启动失败", error.localizedDescription)
            return
        }
        panelProc = p
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
            NSWorkspace.shared.open(URL(string: "http://127.0.0.1:37221/")!)
        }
    }

    /// 菜单栏「配置」二级菜单动态重建：方案列表 + 导入入口 +（多方案时）删除入口
    func rebuildConfigMenu() {
        let list = listProfiles()
        let cur = currentProfile
        configMenu.removeAllItems()
        if list.isEmpty {
            let hint = NSMenuItem(title: "尚未导入配置", action: nil, keyEquivalent: "")
            hint.isEnabled = false
            configMenu.addItem(hint)
        }
        for name in list {
            let it = NSMenuItem(title: name, action: #selector(pickProfile(_:)), keyEquivalent: "")
            it.target = self
            it.representedObject = name
            it.state = (name == cur) ? .on : .off
            configMenu.addItem(it)
        }
        configMenu.addItem(NSMenuItem.separator())
        let impFile = NSMenuItem(title: "导入本地文件…", action: #selector(importFile(_:)), keyEquivalent: "")
        impFile.target = self
        let impURL = NSMenuItem(title: "从链接导入…", action: #selector(importURL(_:)), keyEquivalent: "")
        impURL.target = self
        configMenu.addItem(impFile)
        configMenu.addItem(impURL)
        if loadSubURLs()[cur] != nil {
            let upd = NSMenuItem(title: "更新配置链接", action: #selector(updateSubscription(_:)), keyEquivalent: "")
            upd.target = self
            configMenu.addItem(upd)   // 仅从链接导入过的方案才显示
        }
        let diag = NSMenuItem(title: "打开诊断面板", action: #selector(openDiagPanel(_:)), keyEquivalent: "")
        diag.target = self
        configMenu.addItem(diag)
        if list.count > 1 {
            configMenu.addItem(NSMenuItem.separator())
            let del = NSMenuItem(title: "删除当前方案…", action: #selector(deleteCurrentProfile), keyEquivalent: "")
            del.target = self
            configMenu.addItem(del)
        }
    }

    /// 方案 UI 双端同步：菜单栏二级菜单与面板选择栏共享同一数据源；无方案时整行收起
    func syncProfileUI() {
        rebuildConfigMenu()
        guard let popup = panelProfilePopup, cRowTop != nil else { return }
        let has = !listProfiles().isEmpty
        panelProfileLabel?.isHidden = !has
        panelProfilePopup?.isHidden = !has
        panelProfilePlusBtn?.isHidden = !has
        panelProfileDeleteBtn?.isHidden = !has
        // 两组纵向互斥约束先断后合，避免短暂共存产生冲突
        if has {
            cListTopEmpty.isActive = false
            cRowTop.isActive = true
            cListTop.isActive = true
        } else {
            cRowTop.isActive = false
            cListTop.isActive = false
            cListTopEmpty.isActive = true
        }
        let list = listProfiles()
        if popup.itemTitles != list {
            popup.removeAllItems()
            popup.addItems(withTitles: list)
        }
        popup.selectItem(withTitle: currentProfile)
        panelProfileDeleteBtn?.isEnabled = list.count > 1
    }

    @objc func pickProfile(_ sender: NSMenuItem) {
        guard let name = sender.representedObject as? String else { return }
        switchProfile(name)
    }

    @objc func profilePopupChanged(_ sender: NSPopUpButton) {
        guard let name = sender.titleOfSelectedItem else { return }
        switchProfile(name)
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

    /// 构建控制面板：360×480，顶部状态卡片 + 方案选择栏 + 中部线路列表 + 底部操作栏
    func buildPanel() {
        let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 360, height: 480),
                         styleMask: [.titled, .closable, .miniaturizable],   // 不可拉伸变形
                         backing: .buffered, defer: false)
        w.title = "StudyTimer"
        w.isReleasedWhenClosed = false   // 关闭仅隐藏，窗口常驻复用
        w.delegate = self
        panel = w

        let content = NSView(frame: NSRect(x: 0, y: 0, width: 360, height: 480))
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

        // —— 方案选择栏：当前方案标签 + 下拉一键切换 + 加号导入 + 删除小按钮（无方案时整行收起）——
        panelProfileLabel = NSTextField(labelWithString: "当前方案")
        panelProfileLabel.font = .systemFont(ofSize: 12, weight: .semibold)
        panelProfileLabel.setContentHuggingPriority(.required, for: .horizontal)
        panelProfileLabel.setContentCompressionResistancePriority(.required, for: .horizontal)
        panelProfilePopup = NSPopUpButton(frame: .zero, pullsDown: false)
        panelProfilePopup.target = self
        panelProfilePopup.action = #selector(profilePopupChanged(_:))
        panelProfilePlusBtn = NSButton(title: "＋", target: self, action: #selector(importChoices(_:)))
        panelProfilePlusBtn.bezelStyle = .rounded
        panelProfilePlusBtn.controlSize = .small
        panelProfilePlusBtn.toolTip = "导入配置"
        panelProfileDeleteBtn = NSButton(title: "删除", target: self, action: #selector(deleteCurrentProfile))
        panelProfileDeleteBtn.bezelStyle = .rounded
        panelProfileDeleteBtn.controlSize = .small
        panelProfileDeleteBtn.setContentCompressionResistancePriority(.required, for: .horizontal)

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

        // —— 底部：仅程序坞复选框（导入入口收进方案行「＋」与菜单栏「配置」，不做常驻大按钮）——
        panelDockCheck = NSButton(checkboxWithTitle: "在程序坞中显示", target: self, action: #selector(toggleDock))
        panelDockCheck.state = showInDock ? .on : .off

        // 卡片子视图挂 card，其余挂 content，层级清晰
        card.addSubview(info)
        card.addSubview(panelToggleBtn)
        [info, panelToggleBtn].forEach { $0.translatesAutoresizingMaskIntoConstraints = false }
        [card, panelProfileLabel, panelProfilePopup, panelProfilePlusBtn, panelProfileDeleteBtn,
         listTitle, panelSpeedBtn, panelLineScroll, panelDockCheck].forEach {
            content.addSubview($0)
            $0.translatesAutoresizingMaskIntoConstraints = false
        }
        let clip = panelLineScroll.contentView
        NSLayoutConstraint.activate([
            // 内容视图固定尺寸：防止非 resizable 窗口被 Auto Layout 压扁
            content.widthAnchor.constraint(equalToConstant: 360),
            content.heightAnchor.constraint(equalToConstant: 480),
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
            // 方案选择栏（纵向占位由 cRowTop/cListTop 与 cListTopEmpty 两组互斥约束控制）
            panelProfileLabel.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 17),
            panelProfilePopup.leadingAnchor.constraint(equalTo: panelProfileLabel.trailingAnchor, constant: 8),
            panelProfilePopup.centerYAnchor.constraint(equalTo: panelProfileLabel.centerYAnchor),
            panelProfilePopup.trailingAnchor.constraint(lessThanOrEqualTo: panelProfilePlusBtn.leadingAnchor, constant: -8),
            panelProfilePlusBtn.centerYAnchor.constraint(equalTo: panelProfileLabel.centerYAnchor),
            panelProfileDeleteBtn.leadingAnchor.constraint(equalTo: panelProfilePlusBtn.trailingAnchor, constant: 8),
            panelProfileDeleteBtn.centerYAnchor.constraint(equalTo: panelProfileLabel.centerYAnchor),
            panelProfileDeleteBtn.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -16),
            // 标题行
            listTitle.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 17),
            panelSpeedBtn.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -16),
            panelSpeedBtn.centerYAnchor.constraint(equalTo: listTitle.centerYAnchor),
            panelSpeedBtn.topAnchor.constraint(greaterThanOrEqualTo: card.bottomAnchor, constant: 6),
            // 滚动列表（底部直接压到程序坞复选框，导入不再占常驻按钮位）
            panelLineScroll.topAnchor.constraint(equalTo: listTitle.bottomAnchor, constant: 10),
            panelLineScroll.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 16),
            panelLineScroll.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -16),
            panelLineScroll.bottomAnchor.constraint(equalTo: panelDockCheck.topAnchor, constant: -12),
            // 列表内容仅锁 top/leading/trailing/width：内容少不拉伸、内容多可滚动
            panelLineStack.topAnchor.constraint(equalTo: clip.topAnchor),
            panelLineStack.leadingAnchor.constraint(equalTo: clip.leadingAnchor),
            panelLineStack.trailingAnchor.constraint(equalTo: clip.trailingAnchor),
            panelLineStack.widthAnchor.constraint(equalTo: clip.widthAnchor),
            panelDockCheck.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 14),
            panelDockCheck.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -14),
        ])
        // 方案行纵向约束二选一：默认「有方案」组；「无方案」组先建好不启用，由 syncProfileUI 切换
        panelProfilePopup.setContentHuggingPriority(.defaultLow, for: .horizontal)
        panelProfilePlusBtn.setContentHuggingPriority(.required, for: .horizontal)
        panelProfileDeleteBtn.setContentHuggingPriority(.required, for: .horizontal)
        cRowTop = panelProfileLabel.topAnchor.constraint(equalTo: card.bottomAnchor, constant: 12)
        cListTop = listTitle.topAnchor.constraint(equalTo: panelProfileLabel.bottomAnchor, constant: 10)
        cListTopEmpty = listTitle.topAnchor.constraint(equalTo: card.bottomAnchor, constant: 12)
        cRowTop.isActive = true
        cListTop.isActive = true
        w.setContentSize(NSSize(width: 360, height: 480))
        w.center()
        rebuildLineRows()
        updateSpeedButton()
        syncProfileUI()   // 面板选择栏初始填充与选中
        refreshPanel()
    }

    /// 面板整体状态刷新（refresh() 级联调用；面板未创建时跳过）
    func refreshPanel() {
        guard panel != nil else { return }
        panelDot.image = dotImage(running ? .systemGreen : .systemGray)
        panelTitle.stringValue = running ? "专注中" : "已暂停"
        // 从未导入配置时提示去列表区导入；其余照常显示当前线路
        panelSub.stringValue = listProfiles().isEmpty ? "尚未导入配置"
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
            if listProfiles().isEmpty {
                // 从未导入过配置：列表区给一个低调的一次性入口（导入仅作首启设置）
                let hint = NSTextField(labelWithString: "尚未导入配置")
                hint.font = .systemFont(ofSize: 11)
                hint.textColor = .secondaryLabelColor
                let btn = NSButton(title: "导入配置…", target: self, action: #selector(importChoices(_:)))
                btn.bezelStyle = .rounded
                btn.controlSize = .small
                let col = NSStackView(views: [hint, btn])
                col.orientation = .vertical
                col.alignment = .centerX
                col.spacing = 8
                stack.addArrangedSubview(col)
            } else {
                let empty = NSTextField(labelWithString: running ? "加载中…" : "开始后加载线路")
                empty.font = .systemFont(ofSize: 11)
                empty.textColor = .secondaryLabelColor
                stack.addArrangedSubview(empty)
            }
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

    /// 「＋」与空态按钮共用：弹出二选一小菜单（本地文件 / 链接），导入入口保持低调
    @objc func importChoices(_ sender: NSButton) {
        NSApp.activate(ignoringOtherApps: true)
        let m = NSMenu()
        let f = NSMenuItem(title: "导入本地文件…", action: #selector(importFile(_:)), keyEquivalent: "")
        f.target = self
        let u = NSMenuItem(title: "从链接导入…", action: #selector(importURL(_:)), keyEquivalent: "")
        u.target = self
        [f, u].forEach { m.addItem($0) }
        m.popUp(positioning: nil, at: NSPoint(x: 0, y: sender.bounds.height + 4), in: sender)
    }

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
        // 取原文件名（去扩展名）净化后作为方案名
        applyConfig(raw, profileName: sanitizeProfileName(url.deletingPathExtension().lastPathComponent))
    }

    @objc func importURL(_ sender: Any?) {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = "从链接导入"
        alert.informativeText = "粘贴以 http:// 或 https:// 开头的链接"
        // 垂直双输入框：第一行方案名称（可选），第二行配置链接
        let nameInput = NSTextField(frame: NSRect(x: 0, y: 0, width: 320, height: 24))
        nameInput.placeholderString = "方案名称（可选，留空自动命名）"
        let urlInput = NSTextField(frame: NSRect(x: 0, y: 0, width: 320, height: 24))
        urlInput.placeholderString = "https://…"
        if let s = NSPasteboard.general.string(forType: .string) {
            let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
            if t.hasPrefix("http") { urlInput.stringValue = t }   // 剪贴板有链接则预填
        }
        let rows = NSStackView(views: [nameInput, urlInput])
        rows.orientation = .vertical
        rows.spacing = 8
        alert.accessoryView = rows
        alert.addButton(withTitle: "导入")
        alert.addButton(withTitle: "取消")
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        let url = urlInput.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard url.hasPrefix("http") else {
            showAlert("链接无效", "需要以 http:// 或 https:// 开头")
            return
        }
        // 方案名留空：自动取链接 host，仍取不到则用通用名
        let typed = nameInput.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        let name = sanitizeProfileName(typed.isEmpty ? (URL(string: url)?.host ?? "链接方案") : typed)
        saveSubURL(url, for: name)   // 记录来源链接，供「更新配置链接」手动拉取
        fetchAndApply(url: url, profileName: name)
    }

    /// curl 拉取订阅配置 → applyConfig（sanitize + 内核校验 + 原子替换）。
    /// 仅由导入/手动更新触发，App 无定时器，不产生周期性出网
    func fetchAndApply(url: String, profileName: String) {
        DispatchQueue.global().async {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/curl")
            // 配置服务端按 UA 识别客户端并返回 YAML；该标识以密文字节 + 运行时异或构造，源码与二进制均不落明文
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
                self.applyConfig(raw, profileName: profileName)
            }
        }
    }

    /// 强制安全基线 → 内核 -t 校验 → 备份原子替换 + 存入方案库 → 重启内核
    func applyConfig(_ raw: String, profileName: String) {
        let profileName = sanitizeProfileName(profileName)   // 入口兜底净化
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
            // 校验通过的净化配置同步存入方案库（同名列覆盖为最新）
            let profDir = dir.appendingPathComponent("profiles", isDirectory: true)
            try? fm.createDirectory(at: profDir, withIntermediateDirectories: true)
            let prof = profDir.appendingPathComponent("\(profileName).yaml")
            try? fm.removeItem(at: prof)
            try? fm.copyItem(at: cfg, to: prof)
            DispatchQueue.main.async {
                self.delayCache.removeAll()
                self.candidates = []
                self.groupNow = nil
                self.activeProfile = profileName
                if wasRunning { self.stop(); self.start() }
                self.refresh()
                self.rebuildLineMenu()
                self.showAlert("导入成功", wasRunning ? "方案「\(profileName)」已生效，线路列表已刷新" : "方案「\(profileName)」已保存，开始后生效")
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
