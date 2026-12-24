import UIKit

/// 关于页里的开源项目致谢。列出当前 CarLink-only 版本实际保留或参考的开源项目；
/// 完整版权与许可见各项目仓库及仓库根目录的 LICENSE / THIRD_PARTY_NOTICES 文件。
final class OpenSourceCreditsViewController: UITableViewController {
    private struct Project {
        let name: String
        let note: String
        let url: String
    }

    private struct Group {
        let title: String
        let projects: [Project]
    }

    private let groups: [Group] = [
        Group(title: "CarPlay 接收端与 CarLink 协议", projects: [
            Project(name: "CarWithin",
                    note: "xmz28 · CarPlay 接收端核心与协议参考（AGPL-3.0）",
                    url: "https://github.com/xmz28/CarWithin"),
            Project(name: "PlayPort",
                    note: "youcci · MFiSAP、PairSetup、PairVerify、屏幕与音频协议（GPL-3.0）",
                    url: "https://github.com/youcci/playport"),
            Project(name: "DiPlay",
                    note: "shihabal3amri · CarPlay 接入协议参考（GPL-3.0）",
                    url: "https://github.com/shihabal3amri/DiPlay"),
            Project(name: "xcertplay",
                    note: "shilapi · CarPlay 认证协议参考（GPL-3.0）",
                    url: "https://github.com/shilapi/xcertplay"),
            Project(name: "OpenXPlay-Stream",
                    note: "OpenXPlay · oxp-core / oxp-media / oxp-clink，CarLink 直连协议栈（AGPL-3.0）",
                    url: "https://github.com/OpenXPlay/OpenXPlay-Stream"),
            Project(name: "CabinPlay",
                    note: "CabinPlay.org · 吉利车标资源、CarLink 帧桥 IDR 预滚与画中画方案参考（AGPL-3.0-only）",
                    url: "https://github.com/agrj810/Cabinplay_ios16")
        ]),
        Group(title: "基础库", projects: [
            Project(name: "BigInt",
                    note: "attaswift · SRP-6a 大整数运算（MIT）",
                    url: "https://github.com/attaswift/BigInt")
        ])
    ]

    init() {
        super.init(style: .insetGrouped)
        title = CWL("开源项目致谢")
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        navigationItem.largeTitleDisplayMode = .never
        tableView.rowHeight = UITableView.automaticDimension
        tableView.estimatedRowHeight = 64
        tableView.cellLayoutMarginsFollowReadableWidth = true
    }

    override func numberOfSections(in tableView: UITableView) -> Int { groups.count }

    override func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int {
        groups[section].projects.count
    }

    override func tableView(_ tableView: UITableView, titleForHeaderInSection section: Int) -> String? {
        CWL(groups[section].title)
    }

    override func tableView(_ tableView: UITableView, titleForFooterInSection section: Int) -> String? {
        guard section == groups.count - 1 else { return nil }
        return CWL("以上仅列出当前 CarLink-only 版本实际保留或参考的开源组件。各项目版权与许可归原作者所有。")
    }

    override func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        let cell = UITableViewCell(style: .default, reuseIdentifier: nil)
        let project = groups[indexPath.section].projects[indexPath.row]
        var content = cell.defaultContentConfiguration()
        content.text = project.name
        content.textProperties.font = .preferredFont(forTextStyle: .body)
        content.secondaryText = CWL(project.note)
        content.secondaryTextProperties.numberOfLines = 0
        content.secondaryTextProperties.color = .secondaryLabel
        content.image = UIImage(systemName: "chevron.left.forwardslash.chevron.right")
        content.imageProperties.tintColor = .systemIndigo
        cell.contentConfiguration = content
        cell.accessoryType = .disclosureIndicator
        return cell
    }

    override func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: true)
        let project = groups[indexPath.section].projects[indexPath.row]
        guard let url = URL(string: project.url) else { return }
        UIApplication.shared.open(url)
    }
}
