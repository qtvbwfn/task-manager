import AppKit

// MARK: - 指标卡片（能耗页样式：图标 + 标题 + 数值）

final class MetricCardView: NSView, ThemeAware {
    private let iconView = NSImageView()
    private let titleLabel = NSTextField(labelWithString: "")
    private let valueLabel = NSTextField(labelWithString: "不可用")
    private let kind: SubsystemKind

    init(symbol: String, title: String, kind: SubsystemKind) {
        self.kind = kind
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = 8
        layer?.borderWidth = 1
        translatesAutoresizingMaskIntoConstraints = false
        heightAnchor.constraint(equalToConstant: 56).isActive = true

        iconView.image = NSImage(systemSymbolName: symbol, accessibilityDescription: title)
        iconView.imageScaling = .scaleProportionallyDown
        iconView.translatesAutoresizingMaskIntoConstraints = false
        addSubview(iconView)

        titleLabel.stringValue = title
        titleLabel.font = .systemFont(ofSize: 11)
        titleLabel.lineBreakMode = .byTruncatingTail
        titleLabel.translatesAutoresizingMaskIntoConstraints = false
        addSubview(titleLabel)

        valueLabel.font = .monospacedDigitSystemFont(ofSize: 16, weight: .semibold)
        valueLabel.lineBreakMode = .byTruncatingTail
        valueLabel.translatesAutoresizingMaskIntoConstraints = false
        addSubview(valueLabel)

        NSLayoutConstraint.activate([
            iconView.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12),
            iconView.centerYAnchor.constraint(equalTo: centerYAnchor),
            iconView.widthAnchor.constraint(equalToConstant: 18),
            iconView.heightAnchor.constraint(equalToConstant: 18),

            titleLabel.leadingAnchor.constraint(equalTo: iconView.trailingAnchor, constant: 10),
            titleLabel.topAnchor.constraint(equalTo: topAnchor, constant: 9),
            titleLabel.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -10),

            valueLabel.leadingAnchor.constraint(equalTo: titleLabel.leadingAnchor),
            valueLabel.topAnchor.constraint(equalTo: titleLabel.bottomAnchor, constant: 1),
            valueLabel.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -10),
        ])
        applyTheme()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func update(_ value: String) {
        valueLabel.stringValue = value
    }

    func applyTheme() {
        let theme = Theme.shared
        layer?.backgroundColor = theme.cardBackground.withAlphaComponent(0.55).cgColor
        layer?.borderColor = theme.separator.withAlphaComponent(0.6).cgColor
        titleLabel.textColor = theme.textSecondary
        valueLabel.textColor = theme.textPrimary
        iconView.contentTintColor = theme.color(kind)
    }
}

// MARK: - 指标卡片网格（能耗页底部样式；标题不变时只刷新数值，不重建视图）

final class MetricCardGridView: NSView, ThemeAware {
    private let stack = NSStackView()
    private var cards: [MetricCardView] = []
    private var titles: [String] = []
    private let kind: SubsystemKind
    private let columns: Int

    init(kind: SubsystemKind, columns: Int) {
        self.kind = kind
        self.columns = columns
        super.init(frame: .zero)
        stack.orientation = .vertical
        stack.spacing = 10
        stack.alignment = .width
        stack.distribution = .fillEqually
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: topAnchor),
            stack.leadingAnchor.constraint(equalTo: leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func configure(items: [(symbol: String, title: String, value: String)]) {
        let newTitles = items.map(\.title)
        if newTitles != titles {
            titles = newTitles
            rebuild(items)
        } else {
            for (index, card) in cards.enumerated() where index < items.count {
                card.update(items[index].value)
            }
        }
    }

    private func rebuild(_ items: [(symbol: String, title: String, value: String)]) {
        stack.arrangedSubviews.forEach {
            stack.removeArrangedSubview($0)
            $0.removeFromSuperview()
        }
        cards = items.map { MetricCardView(symbol: $0.symbol, title: $0.title, kind: kind) }

        for start in stride(from: 0, to: cards.count, by: columns) {
            let end = min(start + columns, cards.count)
            var rowViews: [NSView] = cards[start..<end].map { $0 }
            // 最后一行不足 columns 个时用空白占位，保证各列等宽
            while rowViews.count < columns { rowViews.append(NSView()) }
            let row = NSStackView(views: rowViews)
            row.orientation = .horizontal
            row.spacing = 10
            row.distribution = .fillEqually
            row.alignment = .centerY
            stack.addArrangedSubview(row)
        }
    }

    func applyTheme() {
        cards.forEach { $0.applyTheme() }
    }
}

// MARK: - 等宽指标列（滚动历史）

final class StatColumnsView: NSView, ThemeAware {
    private let stack = NSStackView()
    private var cells: [(label: NSTextField, value: NSTextField)] = []

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        stack.orientation = .horizontal
        stack.distribution = .fillEqually
        stack.alignment = .top
        stack.spacing = 12
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: topAnchor),
            stack.leadingAnchor.constraint(equalTo: leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func configure(items: [(String, String)]) {
        stack.arrangedSubviews.forEach {
            stack.removeArrangedSubview($0)
            $0.removeFromSuperview()
        }
        cells.removeAll()

        for (title, value) in items {
            let label = NSTextField(labelWithString: title)
            label.font = .systemFont(ofSize: 13)
            label.textColor = Theme.shared.textSecondary

            let valueLabel = NSTextField(labelWithString: value)
            valueLabel.font = .monospacedDigitSystemFont(ofSize: 20, weight: .semibold)
            valueLabel.textColor = Theme.shared.textPrimary
            valueLabel.lineBreakMode = .byTruncatingTail
            valueLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

            let column = NSStackView(views: [label, valueLabel])
            column.orientation = .vertical
            column.spacing = 2
            column.alignment = .leading
            stack.addArrangedSubview(column)
            cells.append((label, valueLabel))
        }
    }

    func update(values: [String]) {
        guard values.count == cells.count else { return }
        for (index, value) in values.enumerated() {
            cells[index].value.stringValue = value
        }
    }

    func applyTheme() {
        for cell in cells {
            cell.label.textColor = Theme.shared.textSecondary
            cell.value.textColor = Theme.shared.textPrimary
        }
    }
}

// MARK: - 双栏键值表（CPU 规格）

final class KeyValueColumnsView: NSView, ThemeAware {
    private let stack = NSStackView()
    private var pairs: [(label: NSTextField, value: NSTextField)] = []

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        stack.orientation = .horizontal
        stack.distribution = .fillEqually
        stack.alignment = .top
        stack.spacing = 24
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: topAnchor),
            stack.leadingAnchor.constraint(equalTo: leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    /// 每栏一组 (标签, 值)，两栏并排且行高固定，保证左右两栏逐行对齐
    func configure(columns: [[(String, String)]]) {
        stack.arrangedSubviews.forEach {
            stack.removeArrangedSubview($0)
            $0.removeFromSuperview()
        }
        pairs.removeAll()

        for items in columns where !items.isEmpty {
            var rows: [[NSView]] = []
            for (title, value) in items {
                let label = NSTextField(labelWithString: title)
                label.font = .systemFont(ofSize: 13)
                label.textColor = Theme.shared.textSecondary
                label.setContentHuggingPriority(.required, for: .horizontal)

                let valueLabel = NSTextField(labelWithString: value)
                valueLabel.font = .systemFont(ofSize: 13, weight: .medium)
                valueLabel.textColor = Theme.shared.textPrimary
                valueLabel.lineBreakMode = .byTruncatingTail
                valueLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

                rows.append([label, valueLabel])
                pairs.append((label, valueLabel))
            }

            let grid = NSGridView(views: rows)
            grid.rowSpacing = 5
            for index in 0..<rows.count {
                grid.row(at: index).height = 20
            }
            grid.columnSpacing = 10
            grid.column(at: 0).width = 90
            grid.column(at: 0).xPlacement = .leading
            stack.addArrangedSubview(grid)
        }
    }

    func applyTheme() {
        for pair in pairs {
            pair.label.textColor = Theme.shared.textSecondary
            pair.value.textColor = Theme.shared.textPrimary
        }
    }
}
