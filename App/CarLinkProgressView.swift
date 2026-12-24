import UIKit

/// CarLink 首页连接过程的 8 个状态节点。
enum CarLinkStep: Int, CaseIterable, Hashable {
    case prepare, bluetooth, auth, hotspotInfo, joinHotspot, controlChannel, deviceSession, ready

    var title: String {
        switch self {
        case .prepare: return CWL("准备")
        case .bluetooth: return CWL("蓝牙")
        case .auth: return CWL("认证")
        case .hotspotInfo: return CWL("热点信息")
        case .joinHotspot: return CWL("接入热点")
        case .controlChannel: return CWL("控制通道")
        case .deviceSession: return CWL("设备会话")
        case .ready: return CWL("就绪")
        }
    }
}

enum CarLinkStepState: Equatable, Hashable {
    case pending, active, success, failure
}

/// 单个状态胶囊：圆点 + 文字，颜色对应未开始/进行中/成功/失败。
final class CarLinkStepPill: UIView {
    private let dot = UIView()
    private let titleLabel = UILabel()

    init(step: CarLinkStep) {
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        layer.cornerRadius = 16
        layer.cornerCurve = .continuous
        isAccessibilityElement = true
        accessibilityLabel = step.title

        dot.translatesAutoresizingMaskIntoConstraints = false
        dot.layer.cornerRadius = 4
        dot.setContentHuggingPriority(.required, for: .horizontal)
        dot.setContentCompressionResistancePriority(.required, for: .horizontal)
        NSLayoutConstraint.activate([
            dot.widthAnchor.constraint(equalToConstant: 8),
            dot.heightAnchor.constraint(equalToConstant: 8)
        ])

        titleLabel.text = step.title
        titleLabel.font = .preferredFont(forTextStyle: .footnote)
        titleLabel.adjustsFontForContentSizeCategory = true
        titleLabel.adjustsFontSizeToFitWidth = true
        titleLabel.minimumScaleFactor = 0.7
        titleLabel.numberOfLines = 1
        titleLabel.textAlignment = .center

        let row = UIStackView(arrangedSubviews: [dot, titleLabel])
        row.axis = .horizontal
        row.alignment = .center
        row.spacing = 4
        row.translatesAutoresizingMaskIntoConstraints = false
        addSubview(row)
        NSLayoutConstraint.activate([
            row.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 6),
            row.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -6),
            row.centerYAnchor.constraint(equalTo: centerYAnchor),
            heightAnchor.constraint(greaterThanOrEqualToConstant: 32)
        ])
        apply(.pending)
    }

    required init?(coder: NSCoder) { fatalError(CWL("不支持从 Storyboard 创建 CarLinkStepPill")) }

    func apply(_ state: CarLinkStepState) {
        switch state {
        case .pending:
            dot.backgroundColor = .systemGray3
            titleLabel.textColor = .secondaryLabel
            backgroundColor = UIColor.secondarySystemFill
            accessibilityValue = CWL("未开始")
        case .active:
            dot.backgroundColor = .systemBlue
            titleLabel.textColor = .systemBlue
            backgroundColor = UIColor.systemBlue.withAlphaComponent(0.10)
            accessibilityValue = CWL("进行中")
        case .success:
            dot.backgroundColor = .systemGreen
            titleLabel.textColor = .label
            backgroundColor = UIColor.systemGreen.withAlphaComponent(0.08)
            accessibilityValue = CWL("成功")
        case .failure:
            dot.backgroundColor = .systemRed
            titleLabel.textColor = .systemRed
            backgroundColor = UIColor.systemRed.withAlphaComponent(0.10)
            accessibilityValue = CWL("失败")
        }
    }
}

/// 两行四列的状态节点面板。
final class CarLinkProgressView: UIStackView {
    private var pills: [CarLinkStep: CarLinkStepPill] = [:]
    private var states: [CarLinkStep: CarLinkStepState] = [:]
    private(set) var currentStep: CarLinkStep?
    private(set) var lastStep: CarLinkStep?

    override init(frame: CGRect) {
        super.init(frame: frame)
        axis = .vertical
        spacing = 8
        let first = UIStackView()
        let second = UIStackView()
        for (index, row) in [first, second].enumerated() {
            row.axis = .horizontal
            row.spacing = 6
            row.distribution = .fillEqually
            row.alignment = .fill
            let steps = Array(CarLinkStep.allCases[(index * 4)..<(index * 4 + 4)])
            for step in steps {
                let pill = CarLinkStepPill(step: step)
                pills[step] = pill
                states[step] = .pending
                row.addArrangedSubview(pill)
            }
            addArrangedSubview(row)
        }
    }

    required init(coder: NSCoder) { fatalError(CWL("不支持从 Storyboard 创建 CarLinkProgressView")) }

    func reset() {
        dispatchPrecondition(condition: .onQueue(.main))
        for step in CarLinkStep.allCases {
            states[step] = .pending
            pills[step]?.apply(.pending)
        }
        currentStep = nil
        lastStep = nil
    }

    func mark(_ step: CarLinkStep, _ state: CarLinkStepState) {
        dispatchPrecondition(condition: .onQueue(.main))
        states[step] = state
        pills[step]?.apply(state)
        if state == .active { currentStep = step }
        if state != .pending { lastStep = step }
        if currentStep == step, state == .success || state == .failure { currentStep = nil }
    }

    /// 把最近一个进行中/已完成的节点标红；返回被标红的节点。
    @discardableResult
    func failCurrent() -> CarLinkStep? {
        dispatchPrecondition(condition: .onQueue(.main))
        let target = currentStep ?? lastStep ?? .prepare
        mark(target, .failure)
        return target
    }
}