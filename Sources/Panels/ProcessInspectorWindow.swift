import AppKit

/// “检查”窗口：复用进程详情视图，随采样自动刷新。
final class ProcessInspectorWindowController: NSWindowController, NSWindowDelegate {
    private let pid: pid_t
    private let detailView = ProcessDetailView()
    private var observer: NSObjectProtocol?
    var onClose: (() -> Void)?

    init(pid: pid_t, name: String) {
        self.pid = pid
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1040, height: 260),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.title = "检查 — \(name) (\(pid))"
        window.minSize = NSSize(width: 820, height: 200)
        window.isReleasedWhenClosed = false
        window.center()
        super.init(window: window)
        window.delegate = self

        let container = NSView()
        detailView.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(detailView)
        NSLayoutConstraint.activate([
            detailView.topAnchor.constraint(equalTo: container.topAnchor, constant: 12),
            detailView.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 14),
            detailView.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -14),
            detailView.bottomAnchor.constraint(equalTo: container.bottomAnchor, constant: -12),
        ])
        window.contentView = container

        observer = NotificationCenter.default.addObserver(
            forName: .samplerDidUpdate,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.refresh()
        }
        refresh()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    deinit {
        if let observer { NotificationCenter.default.removeObserver(observer) }
    }

    func windowWillClose(_ notification: Notification) {
        if let observer {
            NotificationCenter.default.removeObserver(observer)
            self.observer = nil
        }
        onClose?()
    }

    private func refresh() {
        guard let info = Sampler.shared.processes.first(where: { $0.pid == pid }) else {
            window?.title = "检查 — 进程已退出 (\(pid))"
            detailView.update(info: nil, parentName: nil)
            return
        }
        let parentName = Sampler.shared.processes.first(where: { $0.pid == info.ppid })?.name
        detailView.update(info: info, parentName: parentName, detail: Sampler.shared.processDetail(pid: pid, path: info.executablePath))
    }
}
