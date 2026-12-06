import AppKit

// MARK: - 数据源

/// 服务扫描：LaunchDaemons 的 plist；"正在运行"用进程表可执行路径匹配（按需守护未运行即无进程，与 TMOG 勾选一致）
enum ServiceScanner {
    struct Item {
        let label: String
        let path: String        // plist 路径（属性列表/群组判定）
        let program: String?    // 可执行文件路径（描述列 + 运行判定 + 详情副标题）
        let group: String       // 所在目录（群组列）
        let running: Bool
    }

    static let directories: [String] = ["/Library/LaunchDaemons", "/System/Library/LaunchDaemons"]

    static func scan() -> [Item] {
        let running = runningLabels()
        var results: [Item] = []
        for dir in directories {
            guard let files = try? FileManager.default.contentsOfDirectory(atPath: dir) else { continue }
            for file in files where file.hasSuffix(".plist") {
                let path = dir + "/" + file
                guard let data = FileManager.default.contents(atPath: path),
                      let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] else { continue }
                let label = plist["Label"] as? String ?? String(file.dropLast(6))
                results.append(Item(
                    label: label,
                    path: path,
                    program: StartupScanner.programPath(in: plist),
                    group: dir,
                    running: running.contains(label)
                ))
            }
        }
        // TMOG 同款排序：按 plist 完整路径（/Library 组在前，组内按文件名）
        return results.sorted { $0.path < $1.path }
    }

    /// 权威运行态：解析 `launchctl print system` 的 `services = { PID STATUS label }` 块，PID≠0 即在运行。
    /// 单次子进程调用（~421 条），比逐 label print 快几个数量级；对 login 型守护（如 AppSSOAgent.login）
    /// 与 TMOG 一致判为未运行，而按进程路径匹配会误判（进程实际跑在用户会话里）。
    static func runningLabels() -> Set<String> {
        guard let text = StartupScanner.run("/bin/launchctl", ["print", "system"]) else { return [] }
        var running: Set<String> = []
        var inServices = false
        for raw in text.components(separatedBy: "\n") {
            let trimmed = raw.trimmingCharacters(in: .whitespaces)
            if !inServices {
                if trimmed == "services = {" { inServices = true }
                continue
            }
            if trimmed == "}" { break }
            let parts = trimmed.split(whereSeparator: { $0 == " " || $0 == "\t" })
            guard parts.count == 3, let pid = Int(parts[0]), pid > 0 else { continue }
            running.insert(String(parts[2]))
        }
        return running
    }

    /// 启停操作（launchctl，均需 root）
    static func perform(action: String, on item: Item) {
        switch action {
        case "start":
            StartupScanner.run("/bin/launchctl", ["kickstart", "system/\(item.label)"])
        case "stop":
            StartupScanner.run("/bin/launchctl", ["bootout", "system/\(item.label)"])
        case "restart":
            StartupScanner.run("/bin/launchctl", ["kickstart", "-k", "system/\(item.label)"])
        default:
            break
        }
    }
}

// MARK: - 面板

/// 服务页，对标 TMOG：正在运行复选框/名称/描述/群组 表格 + 右上筛选 + 底部"服务/注册"详情 + 右键菜单（无在线搜索）
final class ServicesPanelViewController: PanelBaseViewController, NSTableViewDataSource, NSTableViewDelegate, NSMenuDelegate {
    private let table = NSTableView()
    private let filterField = NSTextField()
    private var items: [ServiceScanner.Item] = []
    private var filtered: [ServiceScanner.Item] = []

    // 底部详情区
    private let detailBox = NSView()
    private let detailTitle = NSTextField(labelWithString: "")
    private let detailSubtitle = NSTextField(labelWithString: "")
    private let stateValue = NSTextField(labelWithString: "")
    private let kindValue = NSTextField(labelWithString: "")
    private let domainValue = NSTextField(labelWithString: "")
    private let groupValue = NSTextField(labelWithString: "")
    private let labelValue = NSTextField(labelWithString: "")
    private let plistValue = NSTextField(labelWithString: "")

    private var scrollBottomToDetail: NSLayoutConstraint!
    private var scrollBottomToContainer: NSLayoutConstraint!
    /// 调试：`--services-select <label>` 首次加载后预选某行（截图验证用）
    private var pendingDebugSelect: String?

    private lazy var startMenuItem = NSMenuItem(title: "开始", action: #selector(menuPerformAction(_:)), keyEquivalent: "")
    private lazy var stopMenuItem = NSMenuItem(title: "停止", action: #selector(menuPerformAction(_:)), keyEquivalent: "")
    private lazy var restartMenuItem = NSMenuItem(title: "重新启动", action: #selector(menuPerformAction(_:)), keyEquivalent: "")
    private lazy var detailsMenuItem = NSMenuItem(title: "前往详细信息", action: #selector(menuNoop), keyEquivalent: "")

    /// launchctl 启停系统守护进程需 root；非 root 时菜单项与复选框置灰（TMOG 未授权时同样灰）
    private let isRoot = getuid() == 0

    init() { super.init(title: "服务") }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func viewDidLoad() {
        super.viewDidLoad()
        buildLayout()
        if let index = CommandLine.arguments.firstIndex(of: "--services-select"),
           index + 1 < CommandLine.arguments.count {
            pendingDebugSelect = CommandLine.arguments[index + 1]
        }
        reload()
    }

    override func viewWillAppear() {
        super.viewWillAppear()
        reload()
    }

    override func applyTheme() {
        super.applyTheme()
        let theme = Theme.shared
        filterField.textColor = theme.textPrimary
        filterField.backgroundColor = theme.cardBackground
        detailBox.layer?.backgroundColor = theme.cardBackground.cgColor
        detailBox.layer?.borderColor = theme.separator.cgColor
        detailTitle.textColor = theme.textPrimary
        detailSubtitle.textColor = theme.textSecondary
        for label in [stateValue, kindValue, domainValue, groupValue, labelValue, plistValue] {
            label.textColor = theme.textPrimary
        }
        table.reloadData()
    }

    // MARK: - 布局

    private func buildLayout() {
        filterField.placeholderString = "筛选服务"
        filterField.font = .systemFont(ofSize: 13)
        filterField.bezelStyle = .squareBezel
        filterField.focusRingType = .none
        filterField.target = self
        filterField.action = #selector(filterChanged)
        filterField.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(filterField)

        let columns: [(String, String, CGFloat)] = [
            ("running", "正在运行", 80),
            ("name", "名称", 300),
            ("description", "描述", 420),
            ("group", "群组", 240),
        ]
        for column in columns {
            let tableColumn = NSTableColumn(identifier: NSUserInterfaceItemIdentifier(column.0))
            tableColumn.title = column.1
            tableColumn.width = column.2
            tableColumn.minWidth = 60
            table.addTableColumn(tableColumn)
        }
        table.headerView = NSTableHeaderView()
        table.rowHeight = 24
        table.dataSource = self
        table.delegate = self
        table.style = .fullWidth
        table.usesAlternatingRowBackgroundColors = true
        table.columnAutoresizingStyle = .lastColumnOnlyAutoresizingStyle
        table.allowsMultipleSelection = false
        table.menu = buildContextMenu()

        let scroll = NSScrollView()
        scroll.documentView = table
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.drawsBackground = false
        scroll.translatesAutoresizingMaskIntoConstraints = false
        contentContainer.addSubview(scroll)

        buildDetailBox()

        scrollBottomToDetail = scroll.bottomAnchor.constraint(equalTo: detailBox.topAnchor, constant: -10)
        scrollBottomToContainer = scroll.bottomAnchor.constraint(equalTo: contentContainer.bottomAnchor)

        NSLayoutConstraint.activate([
            filterField.topAnchor.constraint(equalTo: view.topAnchor, constant: 18),
            filterField.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -16),
            filterField.widthAnchor.constraint(equalToConstant: 240),
            filterField.heightAnchor.constraint(equalToConstant: 22),

            scroll.topAnchor.constraint(equalTo: contentContainer.topAnchor),
            scroll.leadingAnchor.constraint(equalTo: contentContainer.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: contentContainer.trailingAnchor),
            scrollBottomToDetail,

            detailBox.leadingAnchor.constraint(equalTo: contentContainer.leadingAnchor),
            detailBox.trailingAnchor.constraint(equalTo: contentContainer.trailingAnchor),
            detailBox.bottomAnchor.constraint(equalTo: contentContainer.bottomAnchor),
            detailBox.heightAnchor.constraint(equalToConstant: 190),
        ])

        showDetail(false)
    }

    private func buildDetailBox() {
        detailBox.wantsLayer = true
        detailBox.layer?.cornerRadius = 8
        detailBox.layer?.borderWidth = 1
        detailBox.translatesAutoresizingMaskIntoConstraints = false
        contentContainer.addSubview(detailBox)

        detailTitle.font = .systemFont(ofSize: 15, weight: .semibold)
        detailTitle.translatesAutoresizingMaskIntoConstraints = false
        detailSubtitle.font = .systemFont(ofSize: 12)
        detailSubtitle.lineBreakMode = .byTruncatingMiddle
        detailSubtitle.translatesAutoresizingMaskIntoConstraints = false
        detailBox.addSubview(detailTitle)
        detailBox.addSubview(detailSubtitle)

        let serviceColumn = StartupPanelSupport.detailColumn(header: "服务", rows: [
            ("状态", stateValue), ("类型", kindValue), ("域", domainValue), ("群组", groupValue),
        ])
        let registrationColumn = StartupPanelSupport.detailColumn(header: "注册", rows: [
            ("标签", labelValue), ("属性列表", plistValue),
        ])
        let columnsStack = NSStackView(views: [serviceColumn, registrationColumn])
        columnsStack.orientation = .horizontal
        columnsStack.distribution = .fillEqually
        columnsStack.alignment = .top
        columnsStack.spacing = 24
        columnsStack.translatesAutoresizingMaskIntoConstraints = false
        detailBox.addSubview(columnsStack)

        NSLayoutConstraint.activate([
            detailTitle.topAnchor.constraint(equalTo: detailBox.topAnchor, constant: 12),
            detailTitle.leadingAnchor.constraint(equalTo: detailBox.leadingAnchor, constant: 16),
            detailTitle.trailingAnchor.constraint(lessThanOrEqualTo: detailBox.trailingAnchor, constant: -16),

            detailSubtitle.topAnchor.constraint(equalTo: detailTitle.bottomAnchor, constant: 3),
            detailSubtitle.leadingAnchor.constraint(equalTo: detailBox.leadingAnchor, constant: 16),
            detailSubtitle.trailingAnchor.constraint(lessThanOrEqualTo: detailBox.trailingAnchor, constant: -16),

            columnsStack.topAnchor.constraint(equalTo: detailSubtitle.bottomAnchor, constant: 12),
            columnsStack.leadingAnchor.constraint(equalTo: detailBox.leadingAnchor, constant: 16),
            columnsStack.trailingAnchor.constraint(equalTo: detailBox.trailingAnchor, constant: -16),
        ])
    }

    private func showDetail(_ visible: Bool) {
        detailBox.isHidden = !visible
        scrollBottomToDetail.isActive = visible
        scrollBottomToContainer.isActive = !visible
    }

    // MARK: - 右键菜单（对标 TMOG，去掉在线搜索）

    private func buildContextMenu() -> NSMenu {
        let menu = NSMenu()
        menu.delegate = self
        for item in [startMenuItem, stopMenuItem, restartMenuItem] {
            item.target = self
            menu.addItem(item)
        }
        menu.addItem(.separator())

        detailsMenuItem.target = self
        menu.addItem(detailsMenuItem)

        let copyItem = NSMenuItem(title: "拷贝服务名称", action: #selector(menuCopyName(_:)), keyEquivalent: "")
        copyItem.target = self
        menu.addItem(copyItem)
        return menu
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        let item = selectedItem()
        startMenuItem.isEnabled = isRoot && item != nil && !item!.running
        stopMenuItem.isEnabled = isRoot && item != nil && item!.running
        restartMenuItem.isEnabled = isRoot && item != nil && item!.running
        detailsMenuItem.isEnabled = false // TMOG 同款：PRO 详情入口，未授权时置灰
    }

    @objc private func menuPerformAction(_ sender: NSMenuItem) {
        guard isRoot, let item = selectedItem() else { return }
        let action = sender === startMenuItem ? "start" : (sender === stopMenuItem ? "stop" : "restart")
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            ServiceScanner.perform(action: action, on: item)
            DispatchQueue.main.async { self?.reload() }
        }
    }

    @objc private func menuNoop(_ sender: Any?) {}

    @objc private func menuCopyName(_ sender: Any?) {
        guard let item = selectedItem() else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(item.label, forType: .string)
    }

    private func selectedItem() -> ServiceScanner.Item? {
        let row = table.clickedRow >= 0 ? table.clickedRow : table.selectedRow
        guard row >= 0, row < filtered.count else { return nil }
        return filtered[row]
    }

    // MARK: - 数据

    private func reload() {
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let items = ServiceScanner.scan()
            DispatchQueue.main.async {
                guard let self else { return }
                let keepLabel = self.selectedItem()?.label
                self.items = items
                self.applyFilter(keepLabel: keepLabel)
            }
        }
    }

    @objc private func filterChanged() {
        applyFilter(keepLabel: selectedItem()?.label)
    }

    private func applyFilter(keepLabel: String? = nil) {
        let query = filterField.stringValue.trimmingCharacters(in: .whitespaces).lowercased()
        if query.isEmpty {
            filtered = items
        } else {
            filtered = items.filter {
                $0.label.lowercased().contains(query)
                    || $0.program?.lowercased().contains(query) == true
                    || $0.path.lowercased().contains(query)
            }
        }
        table.reloadData()
        let targetLabel = keepLabel ?? pendingDebugSelect
        if let targetLabel, let index = filtered.firstIndex(where: { $0.label == targetLabel }) {
            table.selectRowIndexes(IndexSet(integer: index), byExtendingSelection: false)
        }
        pendingDebugSelect = nil
        updateDetails()
    }

    // MARK: - 表格

    func numberOfRows(in tableView: NSTableView) -> Int {
        filtered.count
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard row < filtered.count, let tableColumn else { return nil }
        let item = filtered[row]
        let theme = Theme.shared

        if tableColumn.identifier.rawValue == "running" {
            let identifier = NSUserInterfaceItemIdentifier("service-running")
            let cell = (tableView.makeView(withIdentifier: identifier, owner: self) as? CheckboxCellView) ?? CheckboxCellView()
            cell.identifier = identifier
            // 复选框反映运行态；启停需 root，未授权时不可点（与 TMOG 一致）
            if isRoot {
                cell.update(on: item.running, row: row, target: self, action: #selector(checkboxToggled(_:)))
            } else {
                cell.update(on: item.running, row: row, target: nil, action: nil)
            }
            return cell
        }

        let identifier = NSUserInterfaceItemIdentifier("service-" + tableColumn.identifier.rawValue)
        let cell = (tableView.makeView(withIdentifier: identifier, owner: self) as? TextCellView) ?? TextCellView()
        cell.identifier = identifier
        switch tableColumn.identifier.rawValue {
        case "name": cell.update(text: item.label, alignment: .left, color: theme.textPrimary)
        case "description": cell.update(text: item.program ?? "—", alignment: .left, color: theme.textSecondary)
        case "group": cell.update(text: item.group, alignment: .left, color: theme.textSecondary)
        default: return nil
        }
        return cell
    }

    @objc private func checkboxToggled(_ sender: NSButton) {
        let row = sender.tag
        guard isRoot, row >= 0, row < filtered.count else { return }
        let item = filtered[row]
        let action = item.running ? "stop" : "start"
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            ServiceScanner.perform(action: action, on: item)
            DispatchQueue.main.async { self?.reload() }
        }
    }

    func tableViewSelectionDidChange(_ notification: Notification) {
        updateDetails()
    }

    // MARK: - 详情区

    private func updateDetails() {
        let row = table.selectedRow
        guard row >= 0, row < filtered.count else {
            showDetail(false)
            return
        }
        showDetail(true)
        let item = filtered[row]

        detailTitle.stringValue = item.label
        detailSubtitle.stringValue = item.program ?? item.path
        stateValue.stringValue = item.running ? "正在运行" : "已停止"
        kindValue.stringValue = "系统守护进程"
        domainValue.stringValue = "system"
        groupValue.stringValue = item.group
        labelValue.stringValue = item.label
        plistValue.stringValue = item.path
    }
}

extension ServicesPanelViewController: SearchFocusable {
    @objc func focusSearch(_ sender: Any?) {
        view.window?.makeFirstResponder(filterField)
    }
}
