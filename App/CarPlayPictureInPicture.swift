import AVFoundation
import AVKit
import UIKit

/// 画中画保活（静态“保持中”卡片版）：
/// - 不再以 `AVSampleBufferDisplayLayer` 作为内容源，画中画与视频解码管线彻底脱钩；
/// - 小窗只显示一张自绘的 CarMode CarLink / 保持中 卡片，后台不会持续渲染 CarPlay 视频；
/// - 不采集麦克风、不切换通话音频模式，音频会话沿用 .playback + .mixWithOthers；
/// - 源视图由 ReceiverViewController 作为正常界面成员托管的透明视图提供。
final class CarPlayPictureInPicture: NSObject {
    private weak var anchorView: UIView?
    private var controller: AVPictureInPictureController?
    private var contentViewController: KeepAliveContentViewController?
    private var possibleObservation: NSKeyValueObservation?
    private var startDeadline: DispatchWorkItem?
    private var waitingForReadiness = false
    private var awaitingSystemStart = false
    private var acceptsStarts = true
    private var autoWanted = false
    private(set) var isStarting = false
    private var stopPending = false
    private var stopCompletions: [() -> Void] = []
    private var stopFallback: DispatchWorkItem?

    var isActive: Bool { controller?.isPictureInPictureActive == true }
    var canKeepSessionInBackground: Bool { isStarting || isActive || awaitingSystemStart }
    var onLog: ((String) -> Void)?
    var onFailure: (() -> Void)?
    var onStopped: (() -> Void)?
    var onRestore: (() -> Void)?

    init(anchorView: UIView) {
        self.anchorView = anchorView
        super.init()
    }

    deinit {
        stopFallback?.cancel()
        possibleObservation?.invalidate()
        controller?.delegate = nil
        controller?.contentSource = nil
        controller = nil
    }

    private func ensureController() -> AVPictureInPictureController? {
        if let controller { return controller }
        guard AVPictureInPictureController.isPictureInPictureSupported(),
              let anchorView, anchorView.window != nil else { return nil }
        let content = KeepAliveContentViewController()
        contentViewController = content
        let source = AVPictureInPictureController.ContentSource(
            activeVideoCallSourceView: anchorView,
            contentViewController: content)
        let controller = AVPictureInPictureController(contentSource: source)
        controller.delegate = self
        controller.requiresLinearPlayback = true
        controller.canStartPictureInPictureAutomaticallyFromInline = autoWanted
        self.controller = controller
        possibleObservation = controller.observe(\.isPictureInPicturePossible, options: [.new]) { [weak self] _, _ in
            DispatchQueue.main.async { [weak self] in self?.pipMayBeReady() }
        }
        return controller
    }

    private func discardController() {
        possibleObservation?.invalidate()
        possibleObservation = nil
        controller?.delegate = nil
        controller?.contentSource = nil
        controller = nil
        contentViewController = nil
    }

    func setAutomatic(_ enabled: Bool) {
        autoWanted = enabled
        if enabled && !stopPending { acceptsStarts = true }
        guard let controller = enabled ? ensureController() : controller else { return }
        if enabled { prepareAudioSession() }
        if controller.canStartPictureInPictureAutomaticallyFromInline != enabled {
            controller.canStartPictureInPictureAutomaticallyFromInline = enabled
        }
    }

    /// iOS 接管 Home 手势退后台；等待系统自动拉起静态画中画。
    func awaitAutomaticStart() {
        guard !stopPending, autoWanted, ensureController() != nil,
              !isStarting, !isActive, !awaitingSystemStart else { return }
        waitingForReadiness = false
        awaitingSystemStart = true
        setStartDeadline(after: 4, message: CWL("iOS 未自动开启画中画，请检查系统的自动画中画设置"))
    }

    func returnedToForeground() {
        guard awaitingSystemStart else { return }
        awaitingSystemStart = false
        cancelStartDeadline()
    }

    func cancelPendingStart() {
        guard !isStarting, waitingForReadiness || awaitingSystemStart else { return }
        clearStartState()
    }

    /// 静态画中画没有视频管线状态，保留该入口兼容界面调用。
    func contentDidChange() {}
    func sourceMayBeReady() {}

    @discardableResult
    func start() -> Bool {
        guard !stopPending else { return false }
        guard AVPictureInPictureController.isPictureInPictureSupported() else {
            onLog?(CWL("当前设备不支持系统画中画"))
            return false
        }
        guard ensureController() != nil else {
            onLog?(CWL("画中画未就绪：界面锚点还没就位"))
            return false
        }
        guard !isActive, !isStarting, !waitingForReadiness, !awaitingSystemStart else { return true }
        acceptsStarts = true
        prepareAudioSession()
        waitingForReadiness = true
        setStartDeadline(after: 6, message: CWL("画中画未就绪：系统尚未允许启动"))
        onLog?(CWL("请求画中画（静态保持卡片）"))
        pipMayBeReady()
        return true
    }

    private func pipMayBeReady() {
        guard waitingForReadiness, let controller,
              controller.isPictureInPicturePossible,
              UIApplication.shared.applicationState == .active else { return }
        waitingForReadiness = false
        isStarting = true
        setStartDeadline(after: 4, message: CWL("系统画中画 4 秒内没有启动"))
        controller.startPictureInPicture()
    }

    private func prepareAudioSession() {
        #if os(iOS)
        do {
            let session = AVAudioSession.sharedInstance()
            if session.category != .playback && session.category != .playAndRecord {
                try session.setCategory(.playback, mode: .default, options: [.mixWithOthers])
            }
            try session.setActive(true)
        } catch {
            onLog?(CWL("画中画音频会话准备失败：{1}", [String(describing: error.localizedDescription)]))
        }
        #endif
    }

    private func setStartDeadline(after delay: TimeInterval, message: String) {
        cancelStartDeadline()
        let work = DispatchWorkItem { [weak self] in
            guard let self, !self.isActive else { return }
            self.clearStartState()
            self.onLog?(message)
            self.onFailure?()
        }
        startDeadline = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    private func cancelStartDeadline() {
        startDeadline?.cancel()
        startDeadline = nil
    }

    private func clearStartState() {
        waitingForReadiness = false
        awaitingSystemStart = false
        isStarting = false
        cancelStartDeadline()
    }

    func stop() {
        stop(completion: {})
    }

    func stop(completion: @escaping () -> Void) {
        onLog?(CWL("停止画中画：活动={1}，启动中={2}，等待就绪={3}，等待系统={4}",
                   [String(describing: isActive), String(describing: isStarting),
                    String(describing: waitingForReadiness), String(describing: awaitingSystemStart)]))
        acceptsStarts = false
        autoWanted = false
        if stopPending {
            stopCompletions.append(completion)
            return
        }
        let wasStarting = isStarting || waitingForReadiness || awaitingSystemStart
        clearStartState()
        guard let controller, controller.isPictureInPictureActive || wasStarting else {
            discardController()
            completion()
            return
        }
        stopPending = true
        stopCompletions.append(completion)
        let work = DispatchWorkItem { [weak self, weak controller] in
            guard let self, let controller, self.controller === controller, self.stopPending else { return }
            self.finishStop()
        }
        stopFallback = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5, execute: work)
        controller.stopPictureInPicture()
    }

    private func finishStop() {
        clearStartState()
        stopPending = false
        stopFallback?.cancel()
        stopFallback = nil
        discardController()
        let completions = stopCompletions
        stopCompletions.removeAll()
        completions.forEach { $0() }
    }
}

extension CarPlayPictureInPicture: AVPictureInPictureControllerDelegate {
    func pictureInPictureControllerWillStartPictureInPicture(_ pictureInPictureController: AVPictureInPictureController) {
        guard acceptsStarts else { return }
        waitingForReadiness = false
        awaitingSystemStart = false
        isStarting = true
        setStartDeadline(after: 4, message: CWL("系统画中画 4 秒内没有启动"))
    }

    func pictureInPictureControllerDidStartPictureInPicture(_ pictureInPictureController: AVPictureInPictureController) {
        clearStartState()
        guard acceptsStarts else {
            pictureInPictureController.stopPictureInPicture()
            return
        }
        onLog?(CWL("系统画中画已开启（静态保持卡片）"))
    }

    func pictureInPictureController(_ pictureInPictureController: AVPictureInPictureController,
                                    failedToStartPictureInPictureWithError error: Error) {
        clearStartState()
        guard acceptsStarts else { return }
        onLog?(CWL("系统画中画启动失败：{1}", [String(describing: error.localizedDescription)]))
        onFailure?()
    }

    func pictureInPictureControllerDidStopPictureInPicture(_ pictureInPictureController: AVPictureInPictureController) {
        clearStartState()
        if stopPending {
            finishStop()
            return
        }
        guard acceptsStarts else { return }
        onLog?(CWL("系统画中画已关闭"))
        discardController()
        onStopped?()
    }

    func pictureInPictureController(_ pictureInPictureController: AVPictureInPictureController,
                                    restoreUserInterfaceForPictureInPictureStopWithCompletionHandler completionHandler: @escaping (Bool) -> Void) {
        onRestore?()
        completionHandler(true)
    }
}

/// 画中画小窗内容：黑底 + 橙色标题 + 白色“保持中”，没有视频、没有音频采集。
private final class KeepAliveContentViewController: AVPictureInPictureVideoCallViewController {
    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .black
        preferredContentSize = CGSize(width: 320, height: 180)

        let title = UILabel()
        title.text = "CarMode CarLink"
        title.font = .systemFont(ofSize: 20, weight: .semibold)
        title.textColor = UIColor(red: 1.0, green: 0.62, blue: 0.34, alpha: 1.0)
        let subtitle = UILabel()
        subtitle.text = CWL("保持中")
        subtitle.font = .systemFont(ofSize: 13)
        subtitle.textColor = UIColor.white.withAlphaComponent(0.75)

        let stack = UIStackView(arrangedSubviews: [title, subtitle])
        stack.axis = .vertical
        stack.alignment = .center
        stack.spacing = 4
        stack.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            stack.centerYAnchor.constraint(equalTo: view.centerYAnchor)
        ])
    }
}