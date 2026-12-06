import AppKit

/// 用户分组节点：用户名 + 该用户的进程列表与聚合资源占用。
final class UserGroupNode: NSObject {
    let name: String
    let uid: uid_t
    let active: Bool
    let children: [ProcessNode]
    let cpuPercent: Double
    let memory: UInt64
    let maxMemory: UInt64

    init(name: String, uid: uid_t, active: Bool, children: [ProcessNode], cpuPercent: Double, memory: UInt64, maxMemory: UInt64) {
        self.name = name
        self.uid = uid
        self.active = active
        self.children = children
        self.cpuPercent = cpuPercent
        self.memory = memory
        self.maxMemory = maxMemory
    }
}

/// 用户页（对标 TMOG）：每个本地用户一行，展开后平铺该用户全部进程。
final class UsersPanelViewController: PanelBaseViewController, NSOutlineViewDataSource, NSOutlineViewDelegate, NSMenuDelegate {
    private struct LocalUser {
        let name: String
        let uid: uid_t
    }

    private let outlineView = NSOutlineView()
    private let scrollView = NSScrollView()
    private let detailView = ProcessDetailView()
    private let processActions = ProcessActionController()

    private var userNodes: [UserGroupNode] = []
    private var nodeCache: [pid_t: ProcessNode] = [:]
    private var selectedPid: pid_t?
    private var collapsedUsers: Set<String> = []
    private var isApplyingTree = false
    private var isMenuOpen = false
    private var isVisiblePanel = false
    private var localUsers: [LocalUser] = []
    private var sessionUsers: Set<String> = []
    private var menuUser: UserGroupNode?
    private let iconCache = NSCache<NSString, NSImage>()

    private lazy var userIcon = NSImage(systemSymbolName: "person.crop.circle.fill", accessibilityDescription: "用户")

    init() { super.init(title: "用户") }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func viewDidLoad() {
        super.viewDidLoad()
        setupTable()
        setupDetail()
        loadAccounts()
        NotificationCenter.default.addObserver(self, selector: #selector(samplerUpdated), name: .samplerDidUpdate, object: nil)
    }

    override func viewWillAppear() {
        super.viewWillAppear()
        isVisiblePanel = true
        loadAccounts()
        reloadTree()
    }

    override func viewWillDisappear() {
        super.viewWillDisappear()
        isVisiblePanel = false
    }

    override func applyTheme() {
        super.applyTheme()
        outlineView.reloadData()
        detailView.applyTheme()
    }

    // MARK: - 布局

    private func setupTable() {
        // 列宽对齐 TMOG：用户/名称列吃掉剩余宽度，PID 收窄
        let columns: [(id: String, title: String, width: CGFloat, minWidth: CGFloat, alignment: NSTextAlignment)] = [
            ("user", "用户", 320, 180, .left),
            ("status", "状态", 100, 60, .left),
            ("count", "进程", 80, 50, .right),
            ("cpu", "CPU", 110, 60, .right),
            ("memory", "内存", 120, 70, .right),
            ("pid", "PID", 80, 50, .right),
        ]
        for column in columns {
            let tableColumn = NSTableColumn(identifier: NSUserInterfaceItemIdentifier(column.id))
            tableColumn.title = column.title
            tableColumn.width = column.width
            tableColumn.minWidth = column.minWidth
            tableColumn.resizingMask = .userResizingMask
            outlineView.addTableColumn(tableColumn)
        }
        outlineView.outlineTableColumn = outlineView.tableColumns.first
        outlineView.headerView = NSTableHeaderView()
        outlineView.rowHeight = 24
        outlineView.usesAlternatingRowBackgroundColors = false
        outlineView.style = .fullWidth
        outlineView.columnAutoresizingStyle = .firstColumnOnlyAutoresizingStyle
        outlineView.intercellSpacing = NSSize(width: 0, height: 0)
        outlineView.autoresizingMask = [.width]
        outlineView.dataSource = self
        outlineView.delegate = self

        let menu = NSMenu()
        menu.delegate = self
        outlineView.menu = menu

        scrollView.documentView = outlineView
        scrollView.hasVerticalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.drawsBackground = false
        scrollView.translatesAutoresizingMaskIntoConstraints = false
        contentContainer.addSubview(scrollView)
    }

    private func setupDetail() {
        detailView.translatesAutoresizingMaskIntoConstraints = false
        contentContainer.addSubview(detailView)

        NSLayoutConstraint.activate([
            scrollView.topAnchor.constraint(equalTo: contentContainer.topAnchor),
            scrollView.leadingAnchor.constraint(equalTo: contentContainer.leadingAnchor),
            scrollView.trailingAnchor.constraint(equalTo: contentContainer.trailingAnchor),

            detailView.topAnchor.constraint(equalTo: scrollView.bottomAnchor, constant: 8),
            detailView.leadingAnchor.constraint(equalTo: contentContainer.leadingAnchor),
            detailView.trailingAnchor.constraint(equalTo: contentContainer.trailingAnchor),
            detailView.bottomAnchor.constraint(equalTo: contentContainer.bottomAnchor),
            detailView.heightAnchor.constraint(equalToConstant: 144),
        ])
    }

    // MARK: - 账户数据

    private func loadAccounts() {
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let users = Self.loadLocalUsers()
            let sessions = Self.loadSessionUsers()
            DispatchQueue.main.async {
                guard let self else { return }
                self.localUsers = users
                self.sessionUsers = sessions
                self.reloadTree()
            }
        }
    }

    private static func loadLocalUsers() -> [LocalUser] {
        var results: [LocalUser] = []
        var seen = Set<uid_t>()
        setpwent()
        defer { endpwent() }
        while let entry = getpwent() {
            let passwd = entry.pointee
            // 只看真实本地用户，排除 root/系统服务账户
            guard passwd.pw_uid >= 500, passwd.pw_uid < 0x8000_0000 else { continue }
            guard seen.insert(passwd.pw_uid).inserted else { continue }
            results.append(LocalUser(name: String(cString: passwd.pw_name), uid: passwd.pw_uid))
        }
        return results.sorted { $0.uid < $1.uid }
    }

    private static func loadSessionUsers() -> Set<String> {
        var results = Set<String>()
        setutxent()
        defer { endutxent() }
        while let entry = getutxent() {
            guard entry.pointee.ut_type == USER_PROCESS else { continue }
            let name = withUnsafeBytes(of: entry.pointee.ut_user) { raw in
                String(bytes: raw.prefix(while: { $0 != 0 }), encoding: .utf8) ?? ""
            }
            if !name.isEmpty { results.insert(name) }
        }
        return results
    }

    // MARK: - 数据刷新

    @objc private func samplerUpdated() {
        guard isVisiblePanel, !isMenuOpen else { return }
        reloadTree()
    }

    private func reloadTree() {
        guard isVisiblePanel, !isMenuOpen else { return }
        let processes = Sampler.shared.processes
        var byUid: [uid_t: [ProcessInfo]] = [:]
        byUid.reserveCapacity(localUsers.count)
        for info in processes {
            byUid[info.uid, default: []].append(info)
        }

        var alivePids = Set<pid_t>(minimumCapacity: processes.count)
        var newNodes: [UserGroupNode] = []
        for user in localUsers {
            let infos = (byUid[user.uid] ?? []).sorted {
                $0.name.localizedStandardCompare($1.name) == .orderedAscending
            }
            var children: [ProcessNode] = []
            var cpuPercent: Double = 0
            var memory: UInt64 = 0
            var maxMemory: UInt64 = 0
            for info in infos {
                alivePids.insert(info.pid)
                if let cached = nodeCache[info.pid] {
                    cached.info = info
                    cached.children = []
                    children.append(cached)
                } else {
                    let node = ProcessNode(info: info)
                    nodeCache[info.pid] = node
                    children.append(node)
                }
                cpuPercent += info.cpuPercent
                memory += info.footprint
                maxMemory = max(maxMemory, info.footprint)
            }
            newNodes.append(UserGroupNode(
                name: user.name,
                uid: user.uid,
                active: sessionUsers.contains(user.name),
                children: children,
                cpuPercent: cpuPercent,
                memory: memory,
                maxMemory: maxMemory
            ))
        }
        nodeCache = nodeCache.filter { alivePids.contains($0.key) }
        userNodes = newNodes

        isApplyingTree = true
        outlineView.reloadData()
        for node in userNodes where !collapsedUsers.contains(node.name) {
            outlineView.expandItem(node)
        }
        isApplyingTree = false

        restoreSelection()
        refreshSelectedDetail()
    }

    private func restoreSelection() {
        guard let pid = selectedPid else { return }
        for row in 0..<outlineView.numberOfRows {
            if let node = outlineView.item(atRow: row) as? ProcessNode, node.info.pid == pid {
                outlineView.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
                return
            }
        }
        selectedPid = nil
        detailView.update(info: nil, parentName: nil)
    }

    private func refreshSelectedDetail() {
        guard let pid = selectedPid,
              let info = Sampler.shared.processes.first(where: { $0.pid == pid }) else {
            detailView.update(info: nil, parentName: nil)
            return
        }
        let parentName = Sampler.shared.processes.first(where: { $0.pid == info.ppid })?.name
        detailView.update(info: info, parentName: parentName, detail: Sampler.shared.processDetail(pid: pid, path: info.executablePath))
    }

    // MARK: - NSOutlineViewDataSource

    func outlineView(_ outlineView: NSOutlineView, numberOfChildrenOfItem item: Any?) -> Int {
        if let user = item as? UserGroupNode { return user.children.count }
        return item == nil ? userNodes.count : 0
    }

    func outlineView(_ outlineView: NSOutlineView, child index: Int, ofItem item: Any?) -> Any {
        if let user = item as? UserGroupNode { return user.children[index] }
        return userNodes[index]
    }

    func outlineView(_ outlineView: NSOutlineView, isItemExpandable item: Any) -> Bool {
        (item as? UserGroupNode)?.children.isEmpty == false
    }

    // MARK: - NSOutlineViewDelegate

    func outlineView(_ outlineView: NSOutlineView, viewFor tableColumn: NSTableColumn?, item: Any) -> NSView? {
        guard let tableColumn else { return nil }
        let theme = Theme.shared

        if let user = item as? UserGroupNode {
            switch tableColumn.identifier.rawValue {
            case "user":
                let identifier = NSUserInterfaceItemIdentifier("username")
                let cell = (outlineView.makeView(withIdentifier: identifier, owner: self) as? NameCellView) ?? NameCellView()
                cell.identifier = identifier
                cell.update(name: user.name, icon: userIcon, color: theme.textPrimary, bold: true)
                return cell
            case "status":
                return textCell(outlineView, id: "user-status", text: user.active ? "活跃" : "未登录", alignment: .left, secondary: true)
            case "count":
                return textCell(outlineView, id: "user-count", text: "\(user.children.count)", alignment: .right, secondary: false)
            case "cpu":
                let color = user.cpuPercent >= 100 ? NSColor.systemRed : theme.color(.cpu)
                return barCell(outlineView, id: "user-cpu", text: Formats.percent(user.cpuPercent), ratio: CGFloat(min(max(user.cpuPercent / 100.0, 0), 1)), fillColor: color)
            case "memory":
                let total = Double(Foundation.ProcessInfo.processInfo.physicalMemory)
                let ratio = total > 0 ? Double(user.memory) / total : 0
                let color = ratio > 0.5 ? NSColor.systemRed : theme.color(.cpu)
                return barCell(outlineView, id: "user-memory", text: Formats.memory(user.memory), ratio: CGFloat(min(max(ratio, 0), 1)), fillColor: color)
            default:
                return nil
            }
        }

        guard let node = item as? ProcessNode else { return nil }
        let info = node.info
        switch tableColumn.identifier.rawValue {
        case "user":
            let identifier = NSUserInterfaceItemIdentifier("process-name")
            let cell = (outlineView.makeView(withIdentifier: identifier, owner: self) as? NameCellView) ?? NameCellView()
            cell.identifier = identifier
            cell.update(name: info.name, icon: icon(for: info), color: theme.textPrimary)
            return cell
        case "status":
            return textCell(outlineView, id: "process-status", text: info.statusName, alignment: .left, secondary: true)
        case "cpu":
            return barCell(
                outlineView,
                id: "process-cpu",
                text: Formats.percent(info.cpuPercent),
                ratio: CGFloat(min(max(info.cpuPercent / 100.0, 0), 1)),
                fillColor: theme.color(.cpu)
            )
        case "memory":
            let maxMemory = (outlineView.parent(forItem: node) as? UserGroupNode)?.maxMemory ?? 0
            let ratio = maxMemory > 0 ? Double(info.footprint) / Double(maxMemory) : 0
            return barCell(
                outlineView,
                id: "process-memory",
                text: Formats.memory(info.footprint),
                ratio: CGFloat(min(max(ratio, 0), 1)),
                fillColor: theme.color(.cpu)
            )
        case "pid":
            return textCell(outlineView, id: "process-pid", text: "\(info.pid)", alignment: .right, secondary: true)
        default:
            return nil
        }
    }

    private func textCell(_ outlineView: NSOutlineView, id: String, text: String, alignment: NSTextAlignment, secondary: Bool) -> NSView {
        let identifier = NSUserInterfaceItemIdentifier("text-" + id)
        let cell = (outlineView.makeView(withIdentifier: identifier, owner: self) as? TextCellView) ?? TextCellView()
        cell.identifier = identifier
        cell.update(text: text, alignment: alignment, color: secondary ? Theme.shared.textSecondary : Theme.shared.textPrimary)
        return cell
    }

    private func barCell(_ outlineView: NSOutlineView, id: String, text: String, ratio: CGFloat, fillColor: NSColor) -> NSView {
        let identifier = NSUserInterfaceItemIdentifier("bar-" + id)
        let cell = (outlineView.makeView(withIdentifier: identifier, owner: self) as? CPUCellView) ?? CPUCellView()
        cell.identifier = identifier
        cell.update(text: text, alignment: .right, color: Theme.shared.textPrimary, ratio: ratio, fillColor: fillColor)
        return cell
    }

    private func icon(for info: ProcessInfo) -> NSImage? {
        if let bundle = info.appBundlePath {
            if let cached = iconCache.object(forKey: bundle as NSString) { return cached }
            let image = Self.downsampleIcon(NSWorkspace.shared.icon(forFile: bundle))
            iconCache.setObject(image, forKey: bundle as NSString)
            return image
        }
        return NSImage(systemSymbolName: "gearshape.fill", accessibilityDescription: nil)
    }

    private static func downsampleIcon(_ source: NSImage) -> NSImage {
        let side = 32
        guard let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: side,
            pixelsHigh: side,
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        ) else { return source }

        rep.size = NSSize(width: 16, height: 16)
        NSGraphicsContext.saveGraphicsState()
        if let context = NSGraphicsContext(bitmapImageRep: rep) {
            NSGraphicsContext.current = context
            source.draw(in: NSRect(x: 0, y: 0, width: 16, height: 16))
            context.flushGraphics()
        }
        NSGraphicsContext.restoreGraphicsState()

        let image = NSImage(size: NSSize(width: 16, height: 16))
        image.addRepresentation(rep)
        return image
    }

    func outlineView(_ outlineView: NSOutlineView, shouldSelectItem item: Any) -> Bool {
        item is ProcessNode
    }

    func outlineViewSelectionDidChange(_ notification: Notification) {
        let row = outlineView.selectedRow
        guard row >= 0, let node = outlineView.item(atRow: row) as? ProcessNode else { return }
        selectedPid = node.info.pid
        refreshSelectedDetail()
    }

    func outlineViewItemDidExpand(_ notification: Notification) {
        guard !isApplyingTree, let user = notification.userInfo?["NSObject"] as? UserGroupNode else { return }
        collapsedUsers.remove(user.name)
    }

    func outlineViewItemDidCollapse(_ notification: Notification) {
        guard !isApplyingTree, let user = notification.userInfo?["NSObject"] as? UserGroupNode else { return }
        collapsedUsers.insert(user.name)
    }

    // MARK: - 右键菜单

    func menuWillOpen(_ menu: NSMenu) {
        isMenuOpen = true
    }

    func menuDidClose(_ menu: NSMenu) {
        isMenuOpen = false
        reloadTree()
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        menu.autoenablesItems = false
        menuUser = nil

        let row = outlineView.clickedRow >= 0 ? outlineView.clickedRow : outlineView.selectedRow
        guard row >= 0, let item = outlineView.item(atRow: row) else { return }

        if let node = item as? ProcessNode {
            // 右键同时选中该行，详情面板与菜单操作保持一致
            if outlineView.clickedRow >= 0, outlineView.clickedRow != outlineView.selectedRow {
                outlineView.selectRowIndexes(IndexSet(integer: outlineView.clickedRow), byExtendingSelection: false)
            }
            processActions.populate(menu, for: node.info)
        } else if let user = item as? UserGroupNode {
            menuUser = user
            addItem(to: menu, title: "管理用户帐户", action: #selector(openUserAccounts))
            addItem(to: menu, title: "拷贝用户名", action: #selector(copyUserName))
        }
    }

    private func addItem(to menu: NSMenu, title: String, action: Selector) {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
        item.target = self
        menu.addItem(item)
    }

    @objc private func openUserAccounts() {
        guard menuUser != nil,
              let url = URL(string: "x-apple.systempreferences:com.apple.Users-Groups-Settings.extension") else { return }
        NSWorkspace.shared.open(url)
    }

    @objc private func copyUserName() {
        guard let user = menuUser else { return }
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(user.name, forType: .string)
    }
}