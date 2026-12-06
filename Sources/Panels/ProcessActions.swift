import AppKit
import Darwin

/// 进程行右键菜单与动作。进程页和用户页共用，保证两处行为一致。
final class ProcessActionController: NSObject {
    private var targetPid: pid_t?
    /// “检查”窗口按 PID 保留，关闭时移除
    private var inspectors: [pid_t: ProcessInspectorWindowController] = [:]

    /// 为指定进程填充菜单；菜单项 action 全部指向本控制器。
    func populate(_ menu: NSMenu, for info: ProcessInfo) {
        targetPid = info.pid
        menu.removeAllItems()
        menu.autoenablesItems = false

        addItem(to: menu, title: "检查", action: #selector(inspectSelectedProcess))

        menu.addItem(.separator())
        addItem(to: menu, title: "结束任务", action: #selector(terminateSelectedProcess))
        addItem(to: menu, title: "强制退出", action: #selector(forceTerminateSelectedProcess))
        addItem(to: menu, title: "结束进程树", action: #selector(terminateSelectedProcessTree))
        addItem(to: menu, title: "强制退出进程树", action: #selector(forceTerminateSelectedProcessTree))

        let stopped = info.status == 4 // SSTOP
        addItem(to: menu, title: "挂起", action: #selector(suspendSelectedProcess), enabled: !stopped)
        addItem(to: menu, title: "继续", action: #selector(resumeSelectedProcess), enabled: stopped)

        menu.addItem(signalSubmenu())
        menu.addItem(prioritySubmenu(for: info))
        addItem(to: menu, title: "创建进程采样", action: #selector(createProcessSample))

        menu.addItem(.separator())
        addItem(to: menu, title: "打开文件位置", action: #selector(revealSelectedProcess), enabled: !info.executablePath.isEmpty)
        addItem(to: menu, title: "拷贝进程名称", action: #selector(copySelectedProcessName))
    }

    private func addItem(to menu: NSMenu, title: String, action: Selector, enabled: Bool = true) {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
        item.target = self
        item.isEnabled = enabled
        menu.addItem(item)
    }

    private func signalSubmenu() -> NSMenuItem {
        let parent = NSMenuItem(title: "发送信号", action: nil, keyEquivalent: "")
        let menu = NSMenu()
        menu.autoenablesItems = false
        for option in Self.signalOptions {
            let item = NSMenuItem(title: option.title, action: #selector(sendSignalMenuItem(_:)), keyEquivalent: "")
            item.target = self
            item.tag = Int(option.signal)
            menu.addItem(item)
        }
        parent.submenu = menu
        return parent
    }

    private func prioritySubmenu(for info: ProcessInfo) -> NSMenuItem {
        let parent = NSMenuItem(title: "设置优先级", action: nil, keyEquivalent: "")
        let menu = NSMenu()
        menu.autoenablesItems = false
        var currentNice: Int32 = 0
        errno = 0
        let value = getpriority(PRIO_PROCESS, id_t(info.pid))
        if value != -1 || errno == 0 { currentNice = value }
        for option in Self.priorityOptions {
            let item = NSMenuItem(title: option.title, action: #selector(setPriorityMenuItem(_:)), keyEquivalent: "")
            item.target = self
            item.tag = Int(option.nice)
            item.state = option.nice == currentNice ? .on : .off
            menu.addItem(item)
        }
        parent.submenu = menu
        return parent
    }

    private static let signalOptions: [(title: String, signal: Int32)] = [
        ("SIGHUP　挂断 (1)", SIGHUP),
        ("SIGINT　中断 (2)", SIGINT),
        ("SIGQUIT　退出 (3)", SIGQUIT),
        ("SIGABRT　中止 (6)", SIGABRT),
        ("SIGKILL　强制终止 (9)", SIGKILL),
        ("SIGPIPE　管道断开 (13)", SIGPIPE),
        ("SIGALRM　闹钟 (14)", SIGALRM),
        ("SIGTERM　终止 (15)", SIGTERM),
        ("SIGSTOP　暂停 (17)", SIGSTOP),
        ("SIGCONT　继续 (19)", SIGCONT),
        ("SIGUSR1　用户信号 1 (30)", SIGUSR1),
        ("SIGUSR2　用户信号 2 (31)", SIGUSR2),
    ]

    private static let priorityOptions: [(title: String, nice: Int32)] = [
        ("最高 (-20)", -20),
        ("高 (-10)", -10),
        ("较高 (-5)", -5),
        ("正常 (0)", 0),
        ("低 (5)", 5),
        ("较低 (10)", 10),
        ("最低 (20)", 20),
    ]

    /// 菜单目标进程；期间进程可能已退出。
    private func targetProcess() -> ProcessInfo? {
        guard let pid = targetPid else { return nil }
        guard let info = Sampler.shared.processes.first(where: { $0.pid == pid }) else {
            showAlert(message: "进程已退出", info: "PID \(pid) 已不存在。")
            return nil
        }
        return info
    }

    /// 系统启动进程和当前应用自身不允许被结束。
    private func canOperate(_ info: ProcessInfo) -> Bool {
        if info.pid <= 1 {
            showAlert(message: "无法操作该进程", info: "PID \(info.pid) 是系统启动进程。")
            return false
        }
        if info.pid == getpid() {
            showAlert(message: "无法操作当前应用", info: "不能从应用内部结束自身进程。")
            return false
        }
        return true
    }

    private func confirm(_ info: ProcessInfo, title: String, detail: String) -> Bool {
        guard canOperate(info) else { return false }
        let alert = NSAlert()
        alert.messageText = "\(title)“\(info.name)”(PID \(info.pid))？"
        alert.informativeText = info.uid == 0 || info.pid <= 100
            ? "该进程属于系统关键进程或 root 用户，需要管理员授权。\(detail)"
            : detail
        alert.alertStyle = .warning
        alert.addButton(withTitle: "确定")
        alert.addButton(withTitle: "取消")
        return alert.runModal() == .alertFirstButtonReturn
    }

    // MARK: - 进程操作

    @objc private func inspectSelectedProcess() {
        guard let info = targetProcess() else { return }
        if let existing = inspectors[info.pid] {
            existing.window?.makeKeyAndOrderFront(nil)
            return
        }
        let controller = ProcessInspectorWindowController(pid: info.pid, name: info.name)
        controller.onClose = { [weak self] in self?.inspectors.removeValue(forKey: info.pid) }
        inspectors[info.pid] = controller
        controller.showWindow(nil)
        controller.window?.makeKeyAndOrderFront(nil)
    }

    @objc private func terminateSelectedProcess() {
        guard let info = targetProcess(),
              confirm(info, title: "结束任务", detail: "未保存的数据可能丢失。") else { return }
        terminate(pid: info.pid, signal: SIGTERM)
    }

    @objc private func forceTerminateSelectedProcess() {
        guard let info = targetProcess(),
              confirm(info, title: "强制退出", detail: "进程将立即被结束，未保存的数据可能丢失。") else { return }
        sendSignal(SIGKILL, to: info.pid)
    }

    @objc private func terminateSelectedProcessTree() {
        terminateTree(signal: SIGTERM, title: "结束进程树", detail: "未保存的数据可能丢失。")
    }

    @objc private func forceTerminateSelectedProcessTree() {
        terminateTree(signal: SIGKILL, title: "强制退出进程树", detail: "进程将立即被结束，未保存的数据可能丢失。")
    }

    @objc private func suspendSelectedProcess() {
        guard let info = targetProcess() else { return }
        sendSignal(SIGSTOP, to: info.pid)
    }

    @objc private func resumeSelectedProcess() {
        guard let info = targetProcess() else { return }
        sendSignal(SIGCONT, to: info.pid)
    }

    @objc private func sendSignalMenuItem(_ sender: NSMenuItem) {
        guard let info = targetProcess() else { return }
        sendSignal(Int32(sender.tag), to: info.pid)
    }

    @objc private func setPriorityMenuItem(_ sender: NSMenuItem) {
        guard let info = targetProcess() else { return }
        setNice(Int32(sender.tag), for: info.pid)
    }

    @objc private func createProcessSample() {
        guard let info = targetProcess() else { return }
        let path = NSTemporaryDirectory() + "TaskManager-\(info.pid)-\(Int(Date().timeIntervalSince1970)).txt"
        let arguments = ["\(info.pid)", "3", "-file", path]
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/sample")
            process.arguments = arguments
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            var ok = false
            do {
                try process.run()
                process.waitUntilExit()
                ok = process.terminationStatus == 0
            } catch {}
            // 其他用户的进程需要管理员权限
            if !ok {
                ok = Self.runPrivileged(tool: "/usr/bin/sample", arguments: arguments)
            }
            let exists = FileManager.default.fileExists(atPath: path)
            DispatchQueue.main.async {
                guard ok, exists else {
                    self?.showAlert(message: "创建进程采样失败", info: "采样工具未能完成，可能该进程已退出或无权访问。")
                    return
                }
                NSWorkspace.shared.open(URL(fileURLWithPath: path))
            }
        }
    }

    @objc private func revealSelectedProcess() {
        guard let info = targetProcess() else { return }
        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: info.executablePath)])
    }

    @objc private func copySelectedProcessName() {
        guard let info = targetProcess() else { return }
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(info.name, forType: .string)
    }

    // MARK: - 信号 / 优先级 / 进程树

    /// 按 ppid 递归收集目标及其全部后代。
    private static func processTree(root: pid_t) -> [pid_t] {
        var children: [pid_t: [pid_t]] = [:]
        for info in Sampler.shared.processes where info.pid != info.ppid {
            children[info.ppid, default: []].append(info.pid)
        }
        var result: [pid_t] = []
        var seen: Set<pid_t> = []
        var queue = [root]
        while let pid = queue.popLast() {
            guard seen.insert(pid).inserted else { continue }
            result.append(pid)
            queue.append(contentsOf: children[pid] ?? [])
        }
        return result
    }

    private func terminateTree(signal: Int32, title: String, detail: String) {
        guard let info = targetProcess(), canOperate(info) else { return }
        let pids = Self.processTree(root: info.pid).filter { $0 > 1 && $0 != getpid() }

        let alert = NSAlert()
        alert.messageText = "\(title)（共 \(pids.count) 个进程）？"
        alert.informativeText = "将从“\(info.name)”(PID \(info.pid)) 开始结束其全部子进程。\(detail)"
        alert.alertStyle = .warning
        alert.addButton(withTitle: "确定")
        alert.addButton(withTitle: "取消")
        guard alert.runModal() == .alertFirstButtonReturn else { return }

        // 先结束叶子再结束父进程，避免父进程先退出导致子进程被重新挂到 launchd
        for pid in pids.reversed() {
            sendSignal(signal, to: pid)
        }
    }

    private func terminate(pid: pid_t, signal: Int32) {
        sendSignal(signal, to: pid) { [weak self] ok in
            guard ok, signal == SIGTERM else { return }
            DispatchQueue.main.asyncAfter(deadline: .now() + 3) { self?.checkTerminated(pid: pid) }
        }
    }

    private func sendSignal(_ signal: Int32, to pid: pid_t, completion: ((Bool) -> Void)? = nil) {
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            func finish(_ ok: Bool) {
                DispatchQueue.main.async { completion?(ok) }
            }
            if kill(pid, signal) == 0 {
                finish(true)
                return
            }
            let code = errno
            guard code == EPERM else {
                DispatchQueue.main.async { self?.showAlert(message: "无法发送信号", info: "错误码 \(code)") }
                finish(false)
                return
            }
            // 权限不足：先 sudo（pam_tid → TouchID），失败回退 osascript（密码框）
            if Self.runPrivileged(tool: "/bin/kill", arguments: ["-\(signal)", "\(pid)"]) {
                finish(true)
            } else {
                DispatchQueue.main.async { self?.showAlert(message: "无法获得授权", info: "未能向进程 \(pid) 发送信号。") }
                finish(false)
            }
        }
    }

    private func setNice(_ nice: Int32, for pid: pid_t) {
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            errno = 0
            if setpriority(PRIO_PROCESS, id_t(pid), nice) == 0 { return }
            let code = errno
            guard code == EPERM else {
                DispatchQueue.main.async { self?.showAlert(message: "无法设置优先级", info: "错误码 \(code)") }
                return
            }
            // 提升优先级（nice < 0）需要管理员权限
            if Self.runPrivileged(tool: "/usr/bin/renice", arguments: ["-n", "\(nice)", "-p", "\(pid)"]) { return }
            DispatchQueue.main.async { self?.showAlert(message: "无法设置优先级", info: "未能获得授权。") }
        }
    }

    private func checkTerminated(pid: pid_t) {
        var buffer = [CChar](repeating: 0, count: 1024)
        if proc_pidpath(pid, &buffer, 1024) > 0 {
            let alert = NSAlert()
            alert.messageText = "进程 \(pid) 未退出"
            alert.informativeText = "是否强制结束(SIGKILL)?"
            alert.addButton(withTitle: "强制结束")
            alert.addButton(withTitle: "取消")
            alert.alertStyle = .warning
            if alert.runModal() == .alertFirstButtonReturn {
                sendSignal(SIGKILL, to: pid)
            }
        }
    }

    private func showAlert(message: String, info: String) {
        let alert = NSAlert()
        alert.messageText = message
        alert.informativeText = info
        alert.runModal()
    }

    private static func runPrivileged(tool: String, arguments: [String]) -> Bool {
        runSudo(tool: tool, arguments: arguments) || runOsascript(tool: tool, arguments: arguments)
    }

    private static func runSudo(tool: String, arguments: [String]) -> Bool {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/sudo")
        process.arguments = [tool] + arguments
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
            process.waitUntilExit()
            return process.terminationStatus == 0
        } catch {
            return false
        }
    }

    private static func runOsascript(tool: String, arguments: [String]) -> Bool {
        let command = ([tool] + arguments).joined(separator: " ")
        let script = "do shell script \"\(command)\" with administrator privileges"
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        process.arguments = ["-e", script]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
            process.waitUntilExit()
            return process.terminationStatus == 0
        } catch {
            return false
        }
    }
}
