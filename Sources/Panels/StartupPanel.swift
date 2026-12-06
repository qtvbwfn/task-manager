import AppKit

// MARK: - 数据源

/// 启动应用扫描：用户 + 本地 LaunchAgents 的 plist，启用状态取 launchctl print-disabled 覆盖表
enum StartupScanner {
    struct Item {
        let label: String
        let path: String        // plist 路径（命令列）
        let program: String?    // 可执行文件绝对路径（发布者判定用）
        let enabled: Bool       // launchd 覆盖状态，默认启用
    }

    static let directories: [String] = [
        NSHomeDirectory() + "/Library/LaunchAgents",
        "/Library/LaunchAgents",
    ]

    static func scan() -> [Item] {
        let overrides = disabledOverrides()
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
                    program: programPath(in: plist),
                    enabled: !(overrides[label] ?? false)
                ))
            }
        }
        // TMOG 同款排序：按 plist 完整路径（/Library 组在前，组内按名）
        return results.sorted { $0.path < $1.path }
    }

    /// launchctl print-disabled gui/UID 输出：`"com.example.agent" => disabled`
    static func disabledOverrides() -> [String: Bool] {
        var map: [String: Bool] = [:]
        guard let text = run("/bin/launchctl", ["print-disabled", "gui/\(getuid())"]) else { return map }
        for line in text.split(separator: "\n") {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard trimmed.hasPrefix("\""), let arrow = trimmed.range(of: "=>") else { continue }
            let labelPart = trimmed[trimmed.startIndex..<arrow.lowerBound]
                .trimmingCharacters(in: CharacterSet(charactersIn: " \"\t"))
            let valuePart = trimmed[arrow.upperBound...].trimmingCharacters(in: .whitespaces)
            guard !labelPart.isEmpty else { continue }
            map[labelPart] = valuePart.contains("disabled")
        }
        return map
    }

    /// Program / ProgramArguments 首项中的绝对路径（sh -c 之类的解释器不算）
    static func programPath(in plist: [String: Any]) -> String? {
        if let program = plist["Program"] as? String, program.hasPrefix("/") { return program }
        if let args = plist["ProgramArguments"] as? [String], let first = args.first, first.hasPrefix("/") { return first }
        return nil
    }

    /// 发布者：可执行文件代码签名证书里的组织名，无签名 → 不可用
    static func publisher(forProgramPath path: String?) -> String {
        guard let path, FileManager.default.isExecutableFile(atPath: path) else { return "不可用" }
        guard let text = run("/usr/bin/codesign", ["-dvv", path]), text.contains("Authority=") else { return "不可用" }
        let authorities = text.split(separator: "\n")
            .compactMap { line -> String? in
                guard line.hasPrefix("Authority=") else { return nil }
                return String(line.dropFirst("Authority=".count))
            }
        guard let authority = authorities.first(where: { $0.contains("Application:") }) ?? authorities.first else { return "不可用" }
        // "Developer ID Application: Bjango ApS (TEAMID)" → "Bjango ApS"
        if let colon = authority.range(of: ": ") {
            var name = String(authority[colon.upperBound...])
            if let paren = name.firstIndex(of: "(") { name = String(name[..<paren]) }
            let trimmed = name.trimmingCharacters(in: .whitespaces)
            return trimmed.isEmpty ? "不可用" : trimmed
        }
        return authority
    }

    /// 正在运行：launchctl print 的 state = running
    static func isRunning(label: String) -> Bool {
        guard let text = run("/bin/launchctl", ["print", "gui/\(getuid())/\(label)"]) else { return false }
        return text.contains("state = running")
    }

    /// "-rw-r--r-- (644)" 样式权限串
    static func permissionString(mode: Int) -> String {
        let flags: [(Int, String)] = [(0o400, "r"), (0o200, "w"), (0o100, "x"),
                                      (0o040, "r"), (0o020, "w"), (0o010, "x"),
                                      (0o004, "r"), (0o002, "w"), (0o001, "x")]
        let symbols = flags.map { (mode & $0.0) != 0 ? $0.1 : "-" }.joined()
        return "-\(symbols) (\(String(format: "%03o", mode & 0o777)))"
    }

    /// 文件大小：1024 进制一位小数（TMOG 同款 "2.3 KB"）
    static func sizeString(_ bytes: Int64) -> String {
        if bytes < 1024 { return "\(bytes) B" }
        let kb = Double(bytes) / 1024
        if kb < 1024 { return String(format: "%.1f KB", kb) }
        let mb = kb / 1024
        if mb < 1024 { return String(format: "%.1f MB", mb) }
        return String(format: "%.1f GB", mb / 1024)
    }

    @discardableResult
    static func run(_ executable: String, _ arguments: [String]) -> String? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        do {
            try process.run()
            process.waitUntilExit()
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            guard process.terminationStatus == 0 else {
                return String(data: data, encoding: .utf8) // codesign -dvv 信息走 stderr 且退出码非 0
            }
            return String(data: data, encoding: .utf8)
        } catch {
            return nil
        }
    }
}

// MARK: - 面板

/// 启动应用页，对标 TMOG：已启用复选框/名称/命令 表格 + 右上筛选 + 底部"启动项/文件"详情 + 右键菜单（无在线搜索）
final class StartupPanelViewController: PanelBaseViewController, NSTableViewDataSource, NSTableViewDelegate, NSMenuDelegate {
    private let table = NSTableView()
    private let filterField = NSTextField()
    private var items: [StartupScanner.Item] = []
    private var filtered: [StartupScanner.Item] = []

    // 底部详情区
    private let detailBox = NSView()
    private let detailTitle = NSTextField(labelWithString: "")
    private let detailPathLabel = NSTextField(labelWithString: "")
    private let identityValue = NSTextField(labelWithString: "")
    private let publisherValue = NSTextField(labelWithString: "")
    private let statusValue = NSTextField(labelWithString: "")
    private let runningValue = NSTextField(labelWithString: "")
    private let sizeValue = NSTextField(labelWithString: "")
    private let modifiedValue = NSTextField(labelWithString: "")
    private let createdValue = NSTextField(labelWithString: "")
    private let ownerValue = NSTextField(labelWithString: "")
    private let permissionsValue = NSTextField(labelWithString: "")

    private var scrollBottomToDetail: NSLayoutConstraint!
    private var scrollBottomToContainer: NSLayoutConstraint!
    private var detailToken = 0
    /// 调试：`--startup-select <label>` 首次加载后预选某行（截图验证用）
    private var pendingDebugSelect: String?

    private lazy var enableMenuItem = NSMenuItem(title: "启用", action: #selector(menuToggleEnabled(_:)), keyEquivalent: "")
    private lazy var disableMenuItem = NSMenuItem(title: "停用", action: #selector(menuToggleEnabled(_:)), keyEquivalent: "")

    init() { super.init(title: "启动应用") }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func viewDidLoad() {
        super.viewDidLoad()
        buildLayout()
        if let index = CommandLine.arguments.firstIndex(of: "--startup-select"),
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
        detailPathLabel.textColor = theme.textSecondary
        for label in [publisherValue, statusValue, runningValue, sizeValue, modifiedValue, createdValue, ownerValue, permissionsValue, identityValue] {
            label.textColor = theme.textPrimary
        }
        table.reloadData()
    }

    // MARK: - 布局

    private func buildLayout() {
        // 右上筛选框（与标题同行，对标 TMOG"筛选启动应用程序"）
        filterField.placeholderString = "筛选启动应用程序"
        filterField.font = .systemFont(ofSize: 13)
        filterField.bezelStyle = .squareBezel
        filterField.focusRingType = .none
        filterField.target = self
        filterField.action = #selector(filterChanged)
        filterField.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(filterField)

        // 表格：已启用（复选框）/名称/命令
        let columns: [(String, String, CGFloat)] = [
            ("enabled", "已启用", 80),
            ("name", "名称", 300),
            ("command", "命令", 460),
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
            detailBox.heightAnchor.constraint(equalToConstant: 214),
        ])

        showDetail(false)
    }

    /// 底部详情卡：标题 + 路径 + "启动项/文件" 双栏键值表
    private func buildDetailBox() {
        detailBox.wantsLayer = true
        detailBox.layer?.cornerRadius = 8
        detailBox.layer?.borderWidth = 1
        detailBox.translatesAutoresizingMaskIntoConstraints = false
        contentContainer.addSubview(detailBox)

        detailTitle.font = .systemFont(ofSize: 15, weight: .semibold)
        detailTitle.translatesAutoresizingMaskIntoConstraints = false
        detailPathLabel.font = .systemFont(ofSize: 12)
        detailPathLabel.lineBreakMode = .byTruncatingMiddle
        detailPathLabel.translatesAutoresizingMaskIntoConstraints = false
        detailBox.addSubview(detailTitle)
        detailBox.addSubview(detailPathLabel)

        let startupColumn = detailColumn(header: "启动项", rows: [
            ("身份", identityValue), ("发布者", publisherValue), ("状态", statusValue), ("正在运行", runningValue),
        ])
        let fileColumn = detailColumn(header: "文件", rows: [
            ("大小", sizeValue), ("已修改", modifiedValue), ("创建时间", createdValue), ("所有者", ownerValue), ("权限", permissionsValue),
        ])
        let columnsStack = NSStackView(views: [startupColumn, fileColumn])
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

            detailPathLabel.topAnchor.constraint(equalTo: detailTitle.bottomAnchor, constant: 3),
            detailPathLabel.leadingAnchor.constraint(equalTo: detailBox.leadingAnchor, constant: 16),
            detailPathLabel.trailingAnchor.constraint(lessThanOrEqualTo: detailBox.trailingAnchor, constant: -16),

            columnsStack.topAnchor.constraint(equalTo: detailPathLabel.bottomAnchor, constant: 12),
            columnsStack.leadingAnchor.constraint(equalTo: detailBox.leadingAnchor, constant: 16),
            columnsStack.trailingAnchor.constraint(equalTo: detailBox.trailingAnchor, constant: -16),
        ])
    }

    private func detailColumn(header: String, rows: [(String, NSTextField)]) -> NSView {
        StartupPanelSupport.detailColumn(header: header, rows: rows)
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
        for item in [enableMenuItem, disableMenuItem] {
            item.target = self
            menu.addItem(item)
        }
        menu.addItem(.separator())

        let openItem = NSMenuItem(title: "打开文件位置", action: #selector(menuOpenLocation(_:)), keyEquivalent: "")
        openItem.target = self
        menu.addItem(openItem)

        let copyItem = NSMenuItem(title: "拷贝命令行", action: #selector(menuCopyCommand(_:)), keyEquivalent: "")
        copyItem.target = self
        menu.addItem(copyItem)
        return menu
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        guard let item = selectedItem() else {
            enableMenuItem.isEnabled = false
            disableMenuItem.isEnabled = false
            return
        }
        enableMenuItem.isEnabled = !item.enabled
        disableMenuItem.isEnabled = item.enabled
    }

    @objc private func menuToggleEnabled(_ sender: NSMenuItem) {
        guard let item = selectedItem() else { return }
        setEnabled(!item.enabled, for: item)
    }

    @objc private func menuOpenLocation(_ sender: Any?) {
        guard let item = selectedItem() else { return }
        NSWorkspace.shared.selectFile(item.path, inFileViewerRootedAtPath: "")
    }

    @objc private func menuCopyCommand(_ sender: Any?) {
        guard let item = selectedItem() else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(item.path, forType: .string)
    }

    private func selectedItem() -> StartupScanner.Item? {
        let row = table.clickedRow >= 0 ? table.clickedRow : table.selectedRow
        guard row >= 0, row < filtered.count else { return nil }
        return filtered[row]
    }

    // MARK: - 启用/停用（launchctl 覆盖表，无需 root）

    private func setEnabled(_ enabled: Bool, for item: StartupScanner.Item) {
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            StartupScanner.run("/bin/launchctl", [enabled ? "enable" : "disable", "gui/\(getuid())/\(item.label)"])
            DispatchQueue.main.async { self?.reload() }
        }
    }

    // MARK: - 数据

    private func reload() {
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let items = StartupScanner.scan()
            DispatchQueue.main.async {
                guard let self else { return }
                // 选中项在扫描完成后、替换数据前抓取：并发 reload 时旧快照会丢失预选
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
                $0.label.lowercased().contains(query) || $0.path.lowercased().contains(query)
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

        if tableColumn.identifier.rawValue == "enabled" {
            let identifier = NSUserInterfaceItemIdentifier("startup-enabled")
            let cell = (tableView.makeView(withIdentifier: identifier, owner: self) as? CheckboxCellView) ?? CheckboxCellView()
            cell.identifier = identifier
            cell.update(on: item.enabled, row: row, target: self, action: #selector(checkboxToggled(_:)))
            return cell
        }

        let identifier = NSUserInterfaceItemIdentifier("startup-" + tableColumn.identifier.rawValue)
        let cell = (tableView.makeView(withIdentifier: identifier, owner: self) as? TextCellView) ?? TextCellView()
        cell.identifier = identifier
        switch tableColumn.identifier.rawValue {
        case "name": cell.update(text: item.label, alignment: .left, color: theme.textPrimary)
        case "command": cell.update(text: item.path, alignment: .left, color: theme.textSecondary)
        default: return nil
        }
        return cell
    }

    @objc private func checkboxToggled(_ sender: NSButton) {
        let row = sender.tag
        guard row >= 0, row < filtered.count else { return }
        let item = filtered[row]
        setEnabled(sender.state == .on, for: item)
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
        detailPathLabel.stringValue = item.path
        identityValue.stringValue = item.label
        statusValue.stringValue = item.enabled ? "已启用" : "已停用"
        publisherValue.stringValue = "…"
        runningValue.stringValue = "…"
        fillFileInfo(item)

        detailToken += 1
        let token = detailToken
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let running = StartupScanner.isRunning(label: item.label)
            let publisher = StartupScanner.publisher(forProgramPath: item.program)
            DispatchQueue.main.async {
                guard let self, token == self.detailToken else { return }
                self.runningValue.stringValue = running ? "是" : "否"
                self.publisherValue.stringValue = publisher
            }
        }
    }

    private func fillFileInfo(_ item: StartupScanner.Item) {
        let fallback = "不可用"
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: item.path) else {
            sizeValue.stringValue = fallback
            modifiedValue.stringValue = fallback
            createdValue.stringValue = fallback
            ownerValue.stringValue = fallback
            permissionsValue.stringValue = fallback
            return
        }
        sizeValue.stringValue = StartupScanner.sizeString(attributes[.size] as? Int64 ?? 0)
        modifiedValue.stringValue = Self.dateFormatter.string(from: attributes[.modificationDate] as? Date ?? Date())
        if let created = try? URL(fileURLWithPath: item.path).resourceValues(forKeys: [.creationDateKey]).creationDate {
            createdValue.stringValue = Self.dateFormatter.string(from: created)
        } else {
            createdValue.stringValue = fallback
        }
        let owner = attributes[.ownerAccountName] as? String ?? "?"
        let group = attributes[.groupOwnerAccountName] as? String ?? "?"
        ownerValue.stringValue = "\(owner):\(group)"
        permissionsValue.stringValue = StartupScanner.permissionString(mode: (attributes[.posixPermissions] as? Int) ?? 0)
    }

    private static let dateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy年M月d日 HH:mm"
        return formatter
    }()
}

// MARK: - 详情双栏键值组件（启动应用/服务页共用）

enum StartupPanelSupport {
    static func detailColumn(header: String, rows: [(String, NSTextField)]) -> NSView {
        let headerLabel = NSTextField(labelWithString: header)
        headerLabel.font = .systemFont(ofSize: 13)
        headerLabel.textColor = Theme.shared.textSecondary

        var gridRows: [[NSView]] = []
        for (title, value) in rows {
            let label = NSTextField(labelWithString: title)
            label.font = .systemFont(ofSize: 13)
            label.textColor = Theme.shared.textSecondary
            label.setContentHuggingPriority(.required, for: .horizontal)

            value.font = .systemFont(ofSize: 13, weight: .medium)
            value.textColor = Theme.shared.textPrimary
            value.lineBreakMode = .byTruncatingTail
            value.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            gridRows.append([label, value])
        }
        let grid = NSGridView(views: gridRows)
        grid.rowSpacing = 5
        for index in 0..<gridRows.count { grid.row(at: index).height = 19 }
        grid.columnSpacing = 10
        grid.column(at: 0).width = 64
        grid.column(at: 0).xPlacement = .leading

        let stack = NSStackView(views: [headerLabel, grid])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 8
        return stack
    }
}

// MARK: - 复选框单元格

final class CheckboxCellView: NSTableCellView {
    private let checkbox = NSButton(checkboxWithTitle: "", target: nil, action: nil)

    init() {
        super.init(frame: .zero)
        checkbox.translatesAutoresizingMaskIntoConstraints = false
        addSubview(checkbox)
        NSLayoutConstraint.activate([
            checkbox.centerXAnchor.constraint(equalTo: centerXAnchor),
            checkbox.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    /// target/action 可为 nil（如服务页非 root 时复选框仅反映状态、不可操作，外观不变）
    func update(on: Bool, row: Int, target: AnyObject?, action: Selector?) {
        checkbox.state = on ? .on : .off
        checkbox.tag = row
        checkbox.target = target
        checkbox.action = action
    }
}

extension StartupPanelViewController: SearchFocusable {
    @objc func focusSearch(_ sender: Any?) {
        view.window?.makeFirstResponder(filterField)
    }
}
