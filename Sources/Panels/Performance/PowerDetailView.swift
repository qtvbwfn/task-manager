import AppKit

// MARK: - 能耗详情（对标 TMOG：温度状态副标题 + 功耗曲线 + 可用指标卡片网格）

final class PowerDetailView: NSView, ThemeAware {
    private let titleLabel = NSTextField(labelWithString: "能耗")
    private let subtitleLabel = NSTextField(labelWithString: "")
    private let valueLabel = NSTextField(labelWithString: "")
    private let chartTitle = NSTextField(labelWithString: "功耗")
    private let chart = ChartView()
    private let rollingTitle = NSTextField(labelWithString: "滚动历史")
    private let grid = MetricCardGridView(kind: .power, columns: 3)
    private let definitions: [(symbol: String, title: String)] = [
        ("bolt.circle.fill", "实时功耗"),
        ("speedometer", "电源模式"),
        ("powerplug", "电源"),
        ("battery.75", "电量"),
        ("bolt.fill", "充电状态"),
        ("powerplug.fill", "适配器"),
        ("heart.text.square", "电池健康"),
        ("arrow.2.circlepath", "循环计数"),
        ("thermometer", "温度状态"),
    ]
    private let color: NSColor

    init(color: NSColor) {
        self.color = color
        super.init(frame: .zero)

        titleLabel.font = .systemFont(ofSize: 32, weight: .light)
        titleLabel.translatesAutoresizingMaskIntoConstraints = false
        addSubview(titleLabel)

        subtitleLabel.font = .systemFont(ofSize: 13)
        subtitleLabel.lineBreakMode = .byTruncatingTail
        subtitleLabel.translatesAutoresizingMaskIntoConstraints = false
        addSubview(subtitleLabel)

        valueLabel.font = .monospacedDigitSystemFont(ofSize: 28, weight: .semibold)
        valueLabel.alignment = .right
        valueLabel.translatesAutoresizingMaskIntoConstraints = false
        addSubview(valueLabel)

        chartTitle.font = .systemFont(ofSize: 13)
        chartTitle.translatesAutoresizingMaskIntoConstraints = false
        addSubview(chartTitle)

        chart.showsGrid = true
        chart.yMin = 0
        chart.translatesAutoresizingMaskIntoConstraints = false
        addSubview(chart)

        rollingTitle.font = .systemFont(ofSize: 13)
        rollingTitle.translatesAutoresizingMaskIntoConstraints = false
        addSubview(rollingTitle)

        grid.translatesAutoresizingMaskIntoConstraints = false
        addSubview(grid)

        NSLayoutConstraint.activate([
            titleLabel.topAnchor.constraint(equalTo: topAnchor),
            titleLabel.leadingAnchor.constraint(equalTo: leadingAnchor),

            valueLabel.centerYAnchor.constraint(equalTo: titleLabel.centerYAnchor),
            valueLabel.leadingAnchor.constraint(greaterThanOrEqualTo: titleLabel.trailingAnchor, constant: 12),
            valueLabel.trailingAnchor.constraint(equalTo: trailingAnchor),

            subtitleLabel.topAnchor.constraint(equalTo: titleLabel.bottomAnchor, constant: 2),
            subtitleLabel.leadingAnchor.constraint(equalTo: leadingAnchor),
            subtitleLabel.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor),

            chartTitle.topAnchor.constraint(equalTo: subtitleLabel.bottomAnchor, constant: 14),
            chartTitle.leadingAnchor.constraint(equalTo: leadingAnchor),

            chart.topAnchor.constraint(equalTo: chartTitle.bottomAnchor, constant: 6),
            chart.leadingAnchor.constraint(equalTo: leadingAnchor),
            chart.trailingAnchor.constraint(equalTo: trailingAnchor),
            chart.heightAnchor.constraint(greaterThanOrEqualToConstant: 140),

            rollingTitle.topAnchor.constraint(equalTo: chart.bottomAnchor, constant: 8),
            rollingTitle.leadingAnchor.constraint(equalTo: leadingAnchor),

            grid.topAnchor.constraint(equalTo: rollingTitle.bottomAnchor, constant: 10),
            grid.leadingAnchor.constraint(equalTo: leadingAnchor),
            grid.trailingAnchor.constraint(equalTo: trailingAnchor),
            grid.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -2),
        ])
        applyTheme()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func update(history: HistorySnapshot, iokit: IOKitSample?) {
        let watts = iokit?.watts
        let value = watts.map { String(format: "%.1f W", $0) } ?? "不可用"
        valueLabel.stringValue = value
        valueLabel.textColor = color

        let thermal = thermalText(Foundation.ProcessInfo.processInfo.thermalState)
        subtitleLabel.stringValue = "\(thermal) · \(iokit?.powerSource ?? "不可用")"

        chart.series = [.init(values: history.watts, color: color, fill: true)]
        let maxWatts = max(history.watts.max() ?? 0, watts ?? 0)
        chart.yMax = Self.niceMax(maxWatts)

        let charging = iokit?.hasBattery == true
            ? (iokit?.isCharging == true ? "充电中" : "未充电")
            : "不可用"
        let batteryText = iokit?.batteryPercent.map { String(format: "%.1f%%", Double($0)) } ?? "不可用"
        let adapterText = iokit?.adapterWatts.map { "\($0) W" } ?? "不可用"
        let healthText = iokit?.batteryHealthPercent.map { String(format: "%.0f%%", $0) } ?? "不可用"
        let cycleText = iokit?.cycleCount.map { "\($0)" } ?? "不可用"
        let powerMode = Foundation.ProcessInfo.processInfo.isLowPowerModeEnabled ? "低电量模式" : "正常"
        let values = [
            value,
            powerMode,
            iokit?.powerSource ?? "不可用",
            batteryText,
            charging,
            adapterText,
            healthText,
            cycleText,
            thermal,
        ]
        grid.configure(items: definitions.enumerated().map { (index, definition) in
            (symbol: definition.symbol, title: definition.title, value: values[index])
        })
    }

    private static func niceMax(_ value: Double) -> Double {
        let minimum = 10.0
        let target = max(value, minimum)
        let magnitude = pow(10, floor(log10(target)))
        let normalized = target / magnitude
        let nice: Double
        if normalized <= 1 {
            nice = 1
        } else if normalized <= 2 {
            nice = 2
        } else if normalized <= 5 {
            nice = 5
        } else {
            nice = 10
        }
        return max(nice * magnitude, minimum)
    }

    private func thermalText(_ state: Foundation.ProcessInfo.ThermalState) -> String {
        switch state {
        case .nominal: return "正常"
        case .fair: return "偏高"
        case .serious: return "较高"
        case .critical: return "过高"
        @unknown default: return "未知"
        }
    }

    func applyTheme() {
        let theme = Theme.shared
        titleLabel.textColor = theme.textPrimary
        subtitleLabel.textColor = theme.textSecondary
        valueLabel.textColor = color
        chartTitle.textColor = theme.textSecondary
        rollingTitle.textColor = theme.textSecondary
        grid.applyTheme()
        chart.needsDisplay = true
    }
}
