#if os(iOS) && !targetEnvironment(macCatalyst)
import ActivityKit
#endif
import UIKit
import MediaPlayer
import SwiftUI
import Combine
import AVKit
import Network
import NetworkExtension
import CoreLocation
import PhotosUI
import ImageIO
import UniformTypeIdentifiers
import Security

final class ReceiverViewController: UIViewController, CLLocationManagerDelegate {
    private let receiver = NativeReceiver()
    private let bluetooth = BLEBootstrap()
    private let sameDevice = SameDeviceProbe()
    private let transportProbe = DirectAccessoryTransport()
    private let controlBrowser = CarPlayControlBrowser()
    private let modeControl = UISegmentedControl(items: [CWL("接收其他设备"), CWL("本机 CarPlay"), CWL("投送到 iPad")])
    private let nameField = UITextField()
    private let ipField = UITextField()
    private let ssidField = UITextField()
    private let passwordField = UITextField()
    private var passwordLoadedForSSID: String?
    private let channelField = UITextField()
    private let openNetworkSwitch = UISwitch()
    private enum SoundOutput: Int, CaseIterable {
        // Retain the persisted values so the existing Wi-Fi preference survives this change.
        case xylink = 0, phone = 1, browser = 2

        var title: String { [CWL("在接收设备上播放"), CWL("由 iPhone 输出"), CWL("随画面传输（Wi-Fi）")][rawValue] }

        var explanation: String {
            switch self {
            case .xylink: return CWL("声音由当前接收设备播放，例如 iPad 的扬声器。")
            case .phone: return CWL("用 iPhone 当前的声音输出。想让车机出声，请先配对并选中车机蓝牙。")
            case .browser: return CWL("由接收画面的设备播放。画面自动播放后，若网页提示「开启声音」，点一下即可。")
            }
        }
    }
    private var selectedSoundOutput: SoundOutput = {
        let defaults = UserDefaults.standard
        let receivesOnPad = UIDevice.current.userInterfaceIdiom == .pad
        let legacy: SoundOutput = receivesOnPad && (defaults.object(forKey: "speakerAudio") as? Bool ?? true)
            ? .xylink : .phone
        let saved = (defaults.object(forKey: "soundOutput") as? Int).flatMap(SoundOutput.init(rawValue:)) ?? legacy
        if saved == .xylink && !receivesOnPad {
            defaults.set(SoundOutput.phone.rawValue, forKey: "soundOutput")
            return .phone
        }
        return saved
    }()
private var soundOutput: SoundOutput { .phone }
    private let portStatus = StatusLabel()
    private let pictureInPictureButton = UIButton(type: .system)
    private let driveControl = ChoiceMenu(items: [CWL("左舵"), CWL("右舵")])
    private let networkSummary = UILabel()
    private let locationManager = CLLocationManager()
    private var awaitingNetworkPermission = false
    private var activeWiFiForm: UUID?
    private var fetchingNetwork = false
    private var canDetectWiFiName: Bool { (Bundle.main.object(forInfoDictionaryKey: "TDSWiFiNameDetection") as? String) == "YES" }
    /// The settings sheet while it is shown.
    private weak var settingsNavigation: UINavigationController?
    private let transportProbeButton = UIButton(type: .system)
    private let orientationControl = ChoiceMenu(items: [CWL("横屏"), CWL("竖屏")])
    private let wifiPathMonitor = NWPathMonitor(requiredInterfaceType: .wifi)
    private var networkStartupTask: Task<Void, Never>?
    private var waitingForNetwork = false
    private var networkRestartCount = 0
    private var localStartupID: UUID?
    private let aspectRatioControl = ChoiceMenu(items: [CWL("预设比例")] + ReceiverConfiguration.aspectRatios.map(\.title))
    private let resolutionControl = ChoiceMenu(items: ReceiverConfiguration.resolutions.map { "\($0.label)（\($0.width)×\($0.height)）" })
    private let frameRateControl = ChoiceMenu(items: [CWL("自动"), "30 FPS", "60 FPS"])
    private let codecControl = ChoiceMenu(items: [CWL("自动"), "H.264", "H.265"])
    /// 0 = follow the head unit's screen, 1 = the fixed resolution.
    private let sizeModeControl = ChoiceMenu(items: [CWL("跟随车机"), CWL("固定尺寸")])
    private let iconSizeControl = ChoiceMenu(items: ReceiverConfiguration.iconSizes.map { "\($0.title)（\($0.widthMM) mm）" })
    private let showTouchesSwitch = UISwitch()
    private let carButtonSwitch = UISwitch()
    private static let customVehicleIconKey = "customVehicleButtonPNG"
    private var customVehicleIcon: Data? { UserDefaults.standard.data(forKey: Self.customVehicleIconKey) }
    private var importingVehicleIcon = false
    /// 0 = off, 1 = when leaving the app, 2 = as soon as CarPlay shows.
    private let pictureInPictureTiming = ChoiceMenu(items: [CWL("关闭"), CWL("离开 App 时"), CWL("出画面后立即")])
    private var didRequestImmediatePiP = false
    /// What the running session was started with; compared against what the head unit reports.
    private var liveDisplay: DisplayPlan?
    /// Screen reported by a browser in this run; it wins over the saved default.
    /// Automatic restarts for lighter settings in this connection; at most two.
    private var autoRestarts = 0
    /// 0 = normal, 1 = 30 FPS, 2 = also at most 720p. Raised by CWL("自动重启") when a browser keeps hitching.
    private var lightLevel = 0
    private var restartingAutomatically = false
    private var pendingRestartReason: String?
    private let appearanceControl = ChoiceMenu(items: ReceiverConfiguration.Appearance.allCases.map(\.title))
    /// CarPlay keys under the inline video.
    private let controlBar = UIStackView()
    /// AE4i Pro+ 单独可调：帧率、码率、H.264 档位。
    private let audioRoutePicker: AVRoutePickerView = {
        let picker = AVRoutePickerView()
        picker.prioritizesVideoDevices = false
        picker.widthAnchor.constraint(equalToConstant: 44).isActive = true
        picker.heightAnchor.constraint(equalToConstant: 36).isActive = true
        return picker
    }()
    private var audioRouteDescription: String {
        AVAudioSession.sharedInstance().currentRoute.outputs.map { "\($0.portName)（\($0.portType.rawValue)）" }.joined(separator: "、")
    }


    /// 春风 5 寸 / 6.2 寸共用地址与端口，只有画面规格不同。
    /// EYLink 输出只保留 820R（500RR 改用 ZxMoto 预设）。仪表 OK 实测镜像窗口 800×368；
    /// CarPlay 画布按同比例 2 倍声明 1600×736，再由 EYLink 输出精确缩小 0.5。


    private let carLinkCard = UIStackView()
    private let carLinkCardStatus = UILabel()
    private let carLinkProgress = CarLinkProgressView(frame: .zero)
    private let bluetoothSetupSwitch = UISwitch()
    private var needsNetworkDetails: Bool { modeControl.selectedSegmentIndex != 0 || bluetoothSetupSwitch.isOn }
    private let startButton = UIButton(type: .system)
    private let heading = UILabel()
    private let explanation = UILabel()
    private let statusLabel = UILabel()
    private let startupHint = UILabel()
    private var startupHintTask: DispatchWorkItem?
    private var startupHintGeneration = UUID()
    private let connectionHelp = UILabel()
    private let logView = UITextView()
    private let debugModeSwitch = UISwitch()
    private let videoSurface = H264Surface()
    private let inlineVideoContainer = UIView()
    private var inlineVideoConstraints: [NSLayoutConstraint] = []
    private let pipAnchorView = UIView()
    private lazy var pictureInPicture = CarPlayPictureInPicture(anchorView: pipAnchorView)
    private let keepAlive = BackgroundKeepAlive()
    private let keepAliveSwitch = UISwitch()
private enum HeadUnitOutput: Int {
        case carLinkDirect = 201
        static let menuOrder: [Self] = [.carLinkDirect]
        var menuIndex: Int { 0 }
        var title: String { "CarLink" }
    }
    #if DEBUG
    #endif

private var outputMode: HeadUnitOutput { .carLinkDirect }
    private let carLinkPairingCodeField = UITextField()
    private let carLinkPairingRow = UIStackView()
    private let carLinkPairingCaption = UILabel()
    private let carLinkPairedLabel = UILabel()
    private let carLinkRepairButton = UIButton(type: .system)
    private static let carLinkPairedKey = "carLinkPaired"
    private var carLinkPaired = false
    private var carLinkFailurePending = false
    private var pendingCarLinkPinID: UUID?
    private var carLinkPairingCode: String {
        let digits = (carLinkPairingCodeField.text ?? "").filter { "0123456789".contains($0) }
        return digits.count == 6 ? digits : ""
    }
    private weak var carLinkPairingAlert: UIAlertController?
    /// CarLink-only 不再提供手动车机 IP，全部走 BLE 发现 + 系统自动组网 + 自动网关。
    private var manualCarLinkAddress: String { "" }
    private var carLinkAddress: String { "" }
    private var detectedCarLinkGateway: String {
        let path = wifiPathMonitor.currentPath
        if path.status == .satisfied, path.usesInterfaceType(.wifi) {
            for endpoint in path.gateways {
                if case .hostPort(host: .ipv4(let address), port: _) = endpoint {
                    let candidate = String(describing: address)
                    if ReceiverConfiguration.validCarLinkAddress(candidate) { return candidate }
                }
            }
        }
        if let local = ReceiverConfiguration.wifiIPv4Address(),
           let gateway = NetworkGateway.gateway(for: local),
           ReceiverConfiguration.validCarLinkAddress(gateway),
           gateway != local {
            return gateway
        }
        return ""
    }
    private var carLinkBluetooth: CarLinkBluetooth?
    private weak var carLinkPeerAlert: UIAlertController?
    private var pendingCarLinkHandoff: CarLinkHandoff?
    private let carLinkGuard = CarLinkDisconnectGuard()
    private var carLinkGuardStarted = false
    private var lastCarLinkSSID: String?
    private var carLinkControlSessionAlive = false
    private var carLinkTeardownInProgress = false
    private var carLinkDiscoveryGeneration = UUID()
    private var carLinkDiscoveryInProgress = false
    private var carLinkSelectingPeer = false
    private let carLinkStatus = StatusLabel()
    private func updateCarLinkStatus(_ message: String) {
        carLinkStatus.text = message
        carLinkCardStatus.text = message
        handleCarLinkProgressMessage(message)
    }
    struct DisplayPlan: Equatable {
        var width: Int; var height: Int; var fps: Int; var codec: VideoCodec; var iconWidthMM: Int
    }
    /// Local frames were dropped in the background; the display needs a new keyframe on return.
    private var skippedLocalVideo = false
    /// The session survives backgrounding through PiP or the silent keep-alive audio.
    private var canRunInBackground: Bool { keepAlive.isRunning || pictureInPicture.canKeepSessionInBackground }
    private let fullscreenButton = UIButton(type: .system)
    private let videoActions = UIStackView()
    private let passwordStatus = StatusLabel()
    private var videoHeight: NSLayoutConstraint!
    private var fullscreenContainer: UIView?
    private var fullscreenConstraints: [NSLayoutConstraint] = []
    private var sessionHasVehicleButton = false
    private weak var fullscreenExitButton: UIButton?
    private var fullscreenFadeTimer: Timer?
    override var prefersStatusBarHidden: Bool { fullscreenContainer != nil }
    override var prefersHomeIndicatorAutoHidden: Bool { fullscreenContainer != nil }
    private var displayedVideo = false
    private var identity: AccessoryIdentity?
    private var running = false
    private var lines: [String] = []
    private let logClock: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = .autoupdatingCurrent
        formatter.dateFormat = "HH:mm:ss.SSS"
        return formatter
    }()
    private var launchedTransportTest = false
    enum ProjectionCommand { case start, stop }
    private var pendingProjectionCommand: ProjectionCommand?
    #if os(iOS) && !targetEnvironment(macCatalyst)
    private var projectionActivity: (any Sendable)?
    private var projectionActivityTask: Task<Void, Never>?
    private var projectionLastPhase: String?
    #endif
    private var projectionPhase: String?
    private let projectionActivityEnabledKey = "projectionActivityEnabled"
    private let projectionActivityDefaultEnabled = false


    func handleProjectionURL(_ url: URL) {
        guard url.scheme?.lowercased() == "xylink",
              url.path.isEmpty, url.query == nil, url.fragment == nil,
              url.user == nil, url.password == nil, url.port == nil else { return }
        switch url.host?.lowercased() {
        case "start": handleProjectionCommand(.start)
        case "stop": handleProjectionCommand(.stop)
        default: break
        }
    }

    func handleProjectionCommand(_ command: ProjectionCommand) {
        pendingProjectionCommand = command
        runPendingProjectionCommand()
    }

private func runPendingProjectionCommand() {
        guard isViewLoaded, view.window != nil,
              view.window?.windowScene?.activationState == .foregroundActive,
              let command = pendingProjectionCommand else { return }
        pendingProjectionCommand = nil
        switch command {
        case .start:
            guard !running, !waitingForNetwork else { return }
            if presentedViewController != nil { dismiss(animated: false) }
            modeControl.selectedSegmentIndex = 1
            modeChanged()
            toggleReceiver()
            if !running, !waitingForNetwork { endProjectionActivity() }
        case .stop:
            stop()
        }
    }

    private func updateProjectionActivity(_ phase: String, force: Bool = false) {
        projectionPhase = phase
        refreshProjectionActivity(force: force)
    }

private func refreshProjectionActivity(force: Bool = false) {
        guard UserDefaults.standard.object(forKey: projectionActivityEnabledKey) as? Bool ?? projectionActivityDefaultEnabled else { return }
        #if os(iOS) && !targetEnvironment(macCatalyst)
        guard #available(iOS 16.2, *) else { return }
        guard let phase = projectionPhase, let newPhase = ProjectionActivity.Phase(rawValue: phase) else {
            if projectionLastPhase != nil { endProjectionActivity(clearPhase: false) }
            return
        }
        if !force, projectionLastPhase == phase { return }
        let state = ProjectionActivity.ContentState(phase: newPhase, battery: [], showsBattery: false)
        let content = ActivityContent(state: state, staleDate: nil)
        if let activity = projectionActivity as? Activity<ProjectionActivity> {
            projectionLastPhase = phase
            projectionActivityTask?.cancel()
            projectionActivityTask = Task {
                guard !Task.isCancelled else { return }
                await activity.update(content)
            }
        } else if UIApplication.shared.applicationState == .active, ActivityAuthorizationInfo().areActivitiesEnabled {
            let attributes = ProjectionActivity(output: "CarLink", startedAt: .now)
            do {
                projectionActivity = try Activity.request(attributes: attributes, content: content)
                projectionLastPhase = phase
            } catch {
                log("CarLink Live Activity: " + error.localizedDescription)
                projectionLastPhase = phase
            }
        }
        #endif
    }

private func endProjectionActivity(clearPhase: Bool = true) {
        if clearPhase { projectionPhase = nil }
        #if os(iOS) && !targetEnvironment(macCatalyst)
        projectionLastPhase = nil
        projectionActivityTask?.cancel()
        projectionActivityTask = nil
        if #available(iOS 16.2, *), let activity = projectionActivity as? Activity<ProjectionActivity> {
            projectionActivity = nil
            Task { await activity.end(nil, dismissalPolicy: .immediate) }
        }
        #endif
    }

override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        if !running { modeChanged() }
        runPendingProjectionCommand()
        #if DEBUG
        if !launchedTransportTest, ProcessInfo.processInfo.arguments.contains("--test-same-device-transport") {
            launchedTransportTest = true
            revealSettings()
            testSameDeviceTransport()
        } else if !launchedTransportTest, ProcessInfo.processInfo.arguments.contains("--test-local-transport") {
            launchedTransportTest = true
            modeControl.selectedSegmentIndex = 1; modeChanged(); toggleReceiver()
        }
        #endif
    }

override func viewDidLoad() {
        super.viewDidLoad()
        title = "星愿Link"
        navigationItem.largeTitleDisplayMode = .never
        view.backgroundColor = .systemGroupedBackground
        navigationItem.rightBarButtonItem = UIBarButtonItem(image: UIImage(systemName: "gearshape.fill"), style: .plain, target: self, action: #selector(toggleSettings))
        navigationItem.rightBarButtonItem?.accessibilityLabel = CWL("设置")
        locationManager.delegate = self
        heading.font = .systemFont(ofSize: 32, weight: .bold)
        heading.numberOfLines = 0

        explanation.font = .preferredFont(forTextStyle: .body); explanation.textColor = .secondaryLabel; explanation.numberOfLines = 0
        [heading, explanation, statusLabel, connectionHelp, networkSummary].forEach { $0.adjustsFontForContentSizeCategory = true; $0.lineBreakMode = .byWordWrapping }
        statusLabel.font = .preferredFont(forTextStyle: .headline); statusLabel.numberOfLines = 0
        statusLabel.textColor = .systemBlue
        let savedName = UserDefaults.standard.string(forKey: "receiverName")
        // Earlier default names follow the rename; a name the user typed is kept.
        let legacyDefaults: Set<String> = ["TDS Car Kit", "CarPlays", "CarWithin", "CarMode"]
        nameField.text = savedName.map { legacyDefaults.contains($0) ? "吉利星愿" : $0 } ?? "吉利星愿"
        ipField.text = ReceiverConfiguration.localIPv4Addresses().first
        let selectedPreset = WiFiPresetStore.selected()
        ssidField.text = selectedPreset?.ssid ?? UserDefaults.standard.string(forKey: "wifiSSID")
        ssidField.addTarget(self, action: #selector(networkNameChanged), for: .editingChanged)
        ssidField.addTarget(self, action: #selector(loadWiFiPassword), for: .editingDidEnd)
        UserDefaults.standard.removeObject(forKey: "hotspotModeEnabled")
        channelField.text = String(Int(selectedPreset?.channel ?? UInt8(UserDefaults.standard.object(forKey: "wifiChannel") as? Int ?? 36)))
        openNetworkSwitch.isOn = selectedPreset?.isOpen ?? false
        channelField.keyboardType = .numberPad
        channelField.placeholder = CWL("默认 36，一般无需修改")
        bluetoothSetupSwitch.addTarget(self, action: #selector(modeChanged), for: .valueChanged)
        modeControl.selectedSegmentIndex = UIDevice.current.userInterfaceIdiom == .phone ? 1 : 0
        modeControl.isHidden = UIDevice.current.userInterfaceIdiom == .phone
        modeControl.setEnabled(UIDevice.current.userInterfaceIdiom == .phone, forSegmentAt: 1)
        modeControl.setEnabled(UIDevice.current.userInterfaceIdiom == .phone, forSegmentAt: 2)
        modeControl.addTarget(self, action: #selector(modeChanged), for: .valueChanged)
        connectionHelp.font = .preferredFont(forTextStyle: .body)
        connectionHelp.textColor = .secondaryLabel; connectionHelp.numberOfLines = 0
        let heroIcon = UIImageView(image: UIImage(named: "HomeBrandIcon") ?? UIImage(systemName: "car.side.fill"))
        heroIcon.tintColor = nil
        heroIcon.contentMode = .scaleAspectFill
        heroIcon.layer.cornerRadius = 10
        heroIcon.layer.cornerCurve = .continuous
        heroIcon.clipsToBounds = true
        heroIcon.backgroundColor = .secondarySystemBackground
        heroIcon.widthAnchor.constraint(equalToConstant: 48).isActive = true
        heroIcon.heightAnchor.constraint(equalToConstant: 48).isActive = true
        let titleStack = UIStackView(arrangedSubviews: [heroIcon, heading])
        titleStack.axis = .horizontal; titleStack.alignment = .center; titleStack.spacing = 14
        let statusIcon = UIImageView(image: UIImage(systemName: "circle.fill"))
        statusIcon.tintColor = .systemBlue
        statusIcon.contentMode = .scaleAspectFit
        statusIcon.widthAnchor.constraint(equalToConstant: 9).isActive = true
        statusIcon.heightAnchor.constraint(equalToConstant: 9).isActive = true
        let statusRow = UIStackView(arrangedSubviews: [statusIcon, statusLabel])
        statusRow.axis = .horizontal; statusRow.alignment = .center; statusRow.spacing = 8
        statusRow.isLayoutMarginsRelativeArrangement = true
        statusRow.directionalLayoutMargins = NSDirectionalEdgeInsets(top: 10, leading: 12, bottom: 10, trailing: 12)
        statusRow.backgroundColor = UIColor.systemBlue.withAlphaComponent(0.1)
        statusRow.layer.cornerRadius = 12; statusRow.layer.cornerCurve = .continuous
        startupHint.font = .preferredFont(forTextStyle: .footnote)
        startupHint.textColor = .secondaryLabel
        startupHint.numberOfLines = 0
        startupHint.adjustsFontForContentSizeCategory = true
        startupHint.isHidden = true
        let heroStack = UIStackView(arrangedSubviews: [titleStack, explanation, statusRow, startupHint, connectionHelp, networkSummary])
        heroStack.axis = .vertical; heroStack.spacing = 14
        heroStack.isLayoutMarginsRelativeArrangement = true
        heroStack.directionalLayoutMargins = NSDirectionalEdgeInsets(top: 22, leading: 20, bottom: 22, trailing: 20)
        heroStack.backgroundColor = .secondarySystemGroupedBackground
        heroStack.layer.cornerRadius = 24; heroStack.layer.cornerCurve = .continuous
        let stack = UIStackView(arrangedSubviews: [heroStack])
        configureSettingsControls()
        configureCarLinkPairingRow()
        if #available(iOS 17.0, *) {
            registerForTraitChanges([UITraitUserInterfaceStyle.self]) { (controller: Self, _: UITraitCollection) in controller.applyAppearance() }
        }
        applyAppearance()
        refreshVideoOutputSummary()

        startButton.configuration = .filled(); startButton.setTitle(CWL("启动本机 CarPlay"), for: .normal)
        startButton.addTarget(self, action: #selector(toggleReceiver), for: .touchUpInside)
        startButton.configuration?.cornerStyle = .large
        startButton.configuration?.image = UIImage(systemName: "play.fill")
        startButton.configuration?.imagePadding = 8
        startButton.configuration?.contentInsets = NSDirectionalEdgeInsets(top: 18, leading: 24, bottom: 18, trailing: 24)
        heroStack.addArrangedSubview(carLinkPairingRow)
        heroStack.addArrangedSubview(startButton)

        configureCarLinkCard()
        stack.addArrangedSubview(carLinkCard)

        inlineVideoContainer.isHidden = true
        inlineVideoContainer.clipsToBounds = true
        inlineVideoContainer.layer.cornerRadius = 20
        inlineVideoContainer.layer.cornerCurve = .continuous
        videoSurface.translatesAutoresizingMaskIntoConstraints = false
        restoreInlineVideoSurface()
        videoHeight = inlineVideoContainer.heightAnchor.constraint(equalTo: inlineVideoContainer.widthAnchor,
                                                                    multiplier: displayAspectHeight)
        videoHeight.priority = .defaultLow
        videoHeight.isActive = true
        stack.addArrangedSubview(inlineVideoContainer)
        videoActions.addArrangedSubview(fullscreenButton)
        videoActions.addArrangedSubview(pictureInPictureButton)
        videoActions.axis = .horizontal; videoActions.distribution = .fillEqually; videoActions.spacing = 10
        fullscreenButton.configuration = .borderedProminent()
        fullscreenButton.setTitle(CWL("全屏显示"), for: .normal)
        fullscreenButton.setImage(UIImage(systemName: "arrow.up.left.and.arrow.down.right"), for: .normal)
        fullscreenButton.addTarget(self, action: #selector(showFullscreen), for: .touchUpInside)
        pictureInPictureButton.configuration = .bordered()
        pictureInPictureButton.setTitle(CWL("画中画"), for: .normal)
        pictureInPictureButton.setImage(UIImage(systemName: "pip.enter"), for: .normal)
        pictureInPictureButton.addTarget(self, action: #selector(startPictureInPicture), for: .touchUpInside)
        videoActions.isHidden = true
        fullscreenButton.isHidden = false; pictureInPictureButton.isHidden = false
        videoActions.tag = 8801
        stack.addArrangedSubview(videoActions)
        Self.barControls.forEach { controlBar.addArrangedSubview(makeControlButton($0)) }
        controlBar.axis = .horizontal; controlBar.distribution = .fillEqually; controlBar.spacing = 8
        controlBar.isHidden = true
        stack.addArrangedSubview(controlBar)
        logView.isEditable = false; logView.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
        logView.backgroundColor = .secondarySystemBackground; logView.layer.cornerRadius = 12
        logView.heightAnchor.constraint(equalToConstant: 220).isActive = true
        transportProbeButton.addTarget(self, action: #selector(testSameDeviceTransport), for: .touchUpInside)
        stack.axis = .vertical; stack.spacing = 16; stack.translatesAutoresizingMaskIntoConstraints = false
        let scroll = UIScrollView(); scroll.translatesAutoresizingMaskIntoConstraints = false
        scroll.keyboardDismissMode = .interactive
        scroll.panGestureRecognizer.require(toFail: videoSurface.touchOwnershipGestureRecognizer)
        pipAnchorView.backgroundColor = .clear
        pipAnchorView.alpha = 0.01
        pipAnchorView.isUserInteractionEnabled = false
        pipAnchorView.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(scroll); scroll.addSubview(stack)
        view.insertSubview(pipAnchorView, belowSubview: scroll)
        let preferredWidth = stack.widthAnchor.constraint(equalTo: scroll.frameLayoutGuide.widthAnchor, constant: -48)
        preferredWidth.priority = UILayoutPriority(999)
        NSLayoutConstraint.activate([
            scroll.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor), scroll.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            scroll.leadingAnchor.constraint(equalTo: view.leadingAnchor), scroll.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            pipAnchorView.topAnchor.constraint(equalTo: view.topAnchor), pipAnchorView.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            pipAnchorView.leadingAnchor.constraint(equalTo: view.leadingAnchor), pipAnchorView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            stack.topAnchor.constraint(equalTo: scroll.contentLayoutGuide.topAnchor, constant: 24),
            stack.bottomAnchor.constraint(equalTo: scroll.contentLayoutGuide.bottomAnchor, constant: -24),
            stack.centerXAnchor.constraint(equalTo: scroll.frameLayoutGuide.centerXAnchor),
            preferredWidth, stack.widthAnchor.constraint(lessThanOrEqualTo: scroll.frameLayoutGuide.widthAnchor, constant: -48),
            stack.widthAnchor.constraint(lessThanOrEqualToConstant: 720)
        ])
        receiver.setLocalVideoEnabled(false)
        receiver.onLog = { [weak self] in self?.log($0) }
        bluetooth.onLog = { [weak self] in self?.log($0) }
        receiver.onControlConnected = { [weak self] in
            self?.sameDevice.didConnectControl()
            self?.handleCarLinkControlConnected()
        }
        receiver.onMediaControlActive = { [weak self] active in
            guard let self else { return }
            self.carLinkControlSessionAlive = active
            self.carLinkGuard.setControlConnected(active)
        }
        receiver.onControlVerified = { [weak self] in
            self?.sameDevice.didVerifyControl()
            self?.markCarLinkStep(.deviceSession, .active)
        }
        videoSurface.onLog = { [weak self] in self?.log($0) }
        receiver.onCarLinkState = { [weak self] message in
            guard let self, self.running else { return }
            self.updateCarLinkStatus(message)
            self.carLinkGuard.notifyCarLinkState(message)
            if message.contains("车机已就绪") || message.contains("自动重连成功") {
                self.startCarLinkGuardIfNeeded()
            }
        }
        receiver.onCarLinkPlaying = { [weak self] in self?.handleCarLinkPlaying() }
        receiver.onCarLinkPairing = { [weak self] request, id in self?.presentCarLinkPairing(request, id: id) }
        receiver.onCarLinkPairingEnded = { [weak self] in
            self?.pendingCarLinkPinID = nil
            self?.carLinkPairingAlert?.dismiss(animated: true)
        }
        receiver.onCarLinkPairingInvalid = { [weak self] in self?.handleCarLinkPairingInvalid() }
        receiver.onCarUIRequested = { [weak self] in
            guard let self else { return }
            self.log(CWL("在 CarPlay 中点按了车辆按钮"))
            self.hideFullscreen(); self.revealSettings()
        }
        pictureInPicture.onLog = { [weak self] in self?.log($0) }
        pictureInPicture.onFailure = { [weak self] in
            guard let self, self.running else { return }
            if UIApplication.shared.applicationState == .background {
                if !self.keepAlive.isRunning { self.stop() }
            } else {
                self.statusLabel.text = CWL("画中画未开启，可点「画中画」重试")
            }
        }
        pictureInPicture.onStopped = { [weak self] in
            guard let self, self.running else { return }
            if UIApplication.shared.applicationState == .background {
                if !self.keepAlive.isRunning { self.stop() }
            } else {
                self.resumeLocalVideo()
            }
        }
        keepAlive.onLog = { [weak self] in self?.log($0) }
        pictureInPicture.onRestore = { [weak self] in
            self?.hideFullscreen()
        }
        receiver.onFailure = { [weak self] in
            guard let self else { return }
            if self.running, self.outputMode == .carLinkDirect {
                self.teardownCarLinkAfterDisconnect(reason: CWL("CarPlay 会话异常结束，CarLink 已断开"))
            } else {
                self.stop()
            }
        }
        controlBrowser.onLog = { [weak self] in self?.log($0) }
        sameDevice.onStage = { [weak self] message in
            guard let self, self.running, !self.displayedVideo else { return }
            self.statusLabel.text = CWL("正在连接 CarPlay…")
            self.scheduleStartupHint()
        }
        sameDevice.onLog = { [weak self] message in
            self?.log(message)
            self?.handleCarLinkProgressMessage(message)
        }
        sameDevice.onFinished = { [weak self] message in
            guard let self else { return }
            if !self.running {
                self.log("本机配件预会话结束：" + message)
                if self.carLinkDiscoveryInProgress {
                    self.finishCarLinkSetupWithError(CWL("iOS 无线 CarPlay 组网会话已结束，请在车机上重新打开配对页面。"))
                }
                return
            }
            self.teardownCarLinkAfterDisconnect(reason: message)
        }
        carLinkGuard.onLog = { [weak self] message in self?.log(message) }
        carLinkGuard.onDisconnect = { [weak self] reason in self?.teardownCarLinkAfterDisconnect(reason: reason) }
        wifiPathMonitor.pathUpdateHandler = { [weak self] _ in
            DispatchQueue.main.async { self?.refreshNetworkAddresses() }
        }
        wifiPathMonitor.start(queue: DispatchQueue(label: "xylink.appWifiPath"))
        loadIdentity()
        loadWiFiPassword()
        modeChanged()
        #if targetEnvironment(macCatalyst)
        log(CWL("正在 Mac Catalyst 上运行原生 UIKit 接收端"))
        #elseif targetEnvironment(simulator)
        log(CWL("模拟器无法验证蓝牙和 CoreAccessories 真机能力"))
        #else
        log(CWL("正在 iPhone/iPad 真机上运行"))
        #endif
        NotificationCenter.default.addObserver(self, selector: #selector(willResignActive), name: UIApplication.willResignActiveNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(becameActive), name: UIApplication.didBecomeActiveNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(foregrounded), name: UIApplication.willEnterForegroundNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(backgrounded), name: UIApplication.didEnterBackgroundNotification, object: nil)
    }
deinit {
        wifiPathMonitor.cancel()
        networkStartupTask?.cancel()
    }

    /// Presets are listed on their own settings page; refresh it if it is open.
    private func refreshWiFiPresetMenu() { reloadVisibleSettings() }
    private func applyWiFiPreset(_ preset: WiFiPreset) {
        WiFiPresetStore.select(preset.ssid)
        ssidField.text = preset.ssid
        channelField.text = String(preset.channel)
        openNetworkSwitch.isOn = preset.isOpen
        passwordField.text = ""
        passwordLoadedForSSID = nil
        loadWiFiPassword()
        refreshWiFiPresetMenu(); refreshNetworkSummary()
    }
    private func saveCurrentWiFiPreset() -> Bool {
        let ssid = ssidField.text ?? ""
        let channelText = channelField.text ?? ""
        let channel = channelText.isEmpty ? UInt8(36) : UInt8(channelText)
        guard !ssid.isEmpty, ssid.utf8.count <= 32, let channel, (1...196).contains(channel) else {
            passwordStatus.text = CWL("请输入有效的 Wi-Fi 名称和 1–196 的兼容信道。"); return false
        }
        let password = openNetworkSwitch.isOn ? "" : (passwordField.text ?? "")
        guard openNetworkSwitch.isOn || (8...63).contains(password.utf8.count) else {
            passwordStatus.text = CWL("Wi-Fi 密码需要 8–63 字节。"); return false
        }
        do {
            try WiFiCredentials.save(password, for: ssid)
            WiFiPresetStore.upsert(ssid: ssid, channel: channel, isOpen: openNetworkSwitch.isOn)
            passwordStatus.text = WiFiCredentials.isTemporary(for: ssid)
                ? WiFiCredentials.temporaryNotice : CWL("已保存 Wi-Fi 预设“{1}”", [String(describing: ssid)])
            refreshWiFiPresetMenu()
            return true
        } catch { passwordStatus.text = CWL("保存 Wi-Fi 预设失败：{1}", [String(describing: error.localizedDescription)]); return false }
    }
    @objc private func displaySettingChanged() {
        guard !running else { return }
        saveDisplaySettings()
        updateVideoAspect()
        reloadVisibleSettings()
    }
private func saveDisplaySettings() {
        let defaults = UserDefaults.standard
        defaults.set(resolutionControl.selectedSegmentIndex, forKey: "displayResolutionIndex")
        defaults.set(aspectRatioControl.selectedTitle, forKey: "displayAspectRatio")
        defaults.set([0, 30, 60][max(0, frameRateControl.selectedSegmentIndex)], forKey: "displayMaxFPS")
        defaults.set(["auto", "h264", "h265"][max(0, codecControl.selectedSegmentIndex)], forKey: "videoCodec")
        defaults.set(sizeModeControl.selectedSegmentIndex, forKey: "displaySizeMode")
        defaults.set(ReceiverConfiguration.iconSizes[max(0, iconSizeControl.selectedSegmentIndex)].widthMM, forKey: "widthPhysicalMM")
        defaults.set(showTouchesSwitch.isOn, forKey: "showTouches")
        defaults.set(carButtonSwitch.isOn, forKey: "carButton")
    }
    private var followsCarScreen: Bool { sizeModeControl.selectedSegmentIndex == 0 }
    /// The screen CWL("跟随车机") sizes for: reported in this run, else the ticked or latest saved one.

    /// Size, frame rate and codec for the next session from the settings, the known head-unit
    /// screen and any lighter level chosen by CWL("自动重启").

private func planDisplay() -> DisplayPlan {
        let cap = selectedResolution()
        let portrait = UIDevice.current.userInterfaceIdiom == .pad && orientationControl.selectedSegmentIndex == 1
        var width = portrait ? cap.height : cap.width, height = portrait ? cap.width : cap.height
        var capArea = cap.width * cap.height
        if lightLevel >= 2 { capArea = min(capArea, 1280 * 720) }
        capArea = min(capArea, 1920 * 1080)
        var scale = min(1, (Double(capArea) / Double(width * height)).squareRoot(), 3840 / Double(max(width, height)))
        scale = min(scale, 1920 / Double(width), 1080 / Double(height))
        width = max(320, Int(Double(width) * scale) / 2 * 2); height = max(320, Int(Double(height) * scale) / 2 * 2)
        if !followsCarScreen, let ratio = selectedAspectRatio {
            (width, height) = ReceiverConfiguration.fixedDisplaySize(area: capArea, ratio: ratio, maxWidth: 1920, maxHeight: 1080)
        }
        var fps: Int
        switch frameRateControl.selectedSegmentIndex {
        case 1: fps = 30
        case 2: fps = 60
        default: fps = 60
        }
        if lightLevel >= 1 { fps = min(fps, 30) }
        fps = min(fps, 30)
        let codec: VideoCodec = .h264
        let iconWidth = ReceiverConfiguration.iconSizes[max(0, iconSizeControl.selectedSegmentIndex)].widthMM
        return DisplayPlan(width: width, height: height, fps: fps, codec: codec, iconWidthMM: iconWidth)
    }
    private var selectedAspectRatio: ReceiverConfiguration.AspectRatio? {
        ReceiverConfiguration.aspectRatios.first { $0.title == aspectRatioControl.selectedTitle }
    }
    private func selectedResolution() -> (width: Int, height: Int) {
        let options = ReceiverConfiguration.resolutions
        let index = resolutionControl.selectedSegmentIndex
        let option = options.indices.contains(index) ? options[index] : options[ReceiverConfiguration.defaultResolutionIndex]
        return (option.width, option.height)
    }
    private func reloadVisibleSettings() {
        (settingsNavigation?.topViewController as? SettingsPageController)?.reload()
    }
private func updateVideoAspect() {
        guard videoHeight != nil else { return }
        let plan = running ? (liveDisplay ?? planDisplay()) : planDisplay()
        let width = plan.width, height = plan.height
        videoHeight.isActive = false
        videoHeight = inlineVideoContainer.heightAnchor.constraint(equalTo: inlineVideoContainer.widthAnchor,
                                                           multiplier: CGFloat(height) / CGFloat(width))
        videoHeight.priority = .defaultLow
        videoHeight.isActive = true
    }
    @objc private func keepAliveChanged() {
        UserDefaults.standard.set(keepAliveSwitch.isOn, forKey: "backgroundKeepAlive")
        if !keepAliveSwitch.isOn { keepAlive.stop() }
        else if running, UIApplication.shared.applicationState == .active { keepAlive.start() }
    }
    @objc private func appearanceChanged() {
        UserDefaults.standard.set(appearanceControl.selectedSegmentIndex, forKey: "carPlayAppearance")
        applyAppearance()
    }
    override func traitCollectionDidChange(_ previousTraitCollection: UITraitCollection?) {
        super.traitCollectionDidChange(previousTraitCollection)
        if #unavailable(iOS 17.0) { applyAppearance() }
    }
    /// Sends the wanted day/night state; the receiver keeps it for the next session too.
    private func applyAppearance() {
        // iOS flips light/dark while taking the app-switcher snapshot; ignore changes off screen.
        guard UIApplication.shared.applicationState != .background else { return }
        let choice = ReceiverConfiguration.Appearance(rawValue: appearanceControl.selectedSegmentIndex) ?? .system
        let night: Bool
        switch choice {
        case .system: night = traitCollection.userInterfaceStyle == .dark
        case .light: night = false
        case .dark: night = true
        }
        receiver.setNightMode(night)
    }
    private func makeControlButton(_ control: CarPlayControl) -> UIButton {
        var configuration = UIButton.Configuration.tinted()
        configuration.image = UIImage(systemName: control.symbol)
        configuration.cornerStyle = .capsule
        configuration.preferredSymbolConfigurationForImage = UIImage.SymbolConfiguration(textStyle: .body)
        let button = UIButton(configuration: configuration, primaryAction: UIAction { [weak self] _ in
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
            self?.receiver.press(control)
        })
        button.accessibilityLabel = control.title
        button.showsLargeContentViewer = true; button.largeContentTitle = control.title
        return button
    }
    /// The keys worth a button on a touch screen; knob up/down/select stay on keyboards.
    private static let barControls: [CarPlayControl] = [.home, .back, .siri, .previous, .playPause, .next, .hookSwitch]
    private var browserAddress: String? {
        return ReceiverConfiguration.wifiIPv4Address()
            ?? (UIDevice.current.userInterfaceIdiom == .phone ? nil : ReceiverConfiguration.localIPv4Addresses().first)
    }
    private func configureOutputCard(_ card: UIStackView) {
        card.axis = .vertical
        card.spacing = 10
        card.isLayoutMarginsRelativeArrangement = true
        card.directionalLayoutMargins = NSDirectionalEdgeInsets(top: 16, leading: 18, bottom: 16, trailing: 18)
        card.backgroundColor = .secondarySystemGroupedBackground
        card.layer.cornerRadius = 20
        card.layer.cornerCurve = .continuous
    }

    @discardableResult
    private func configureConnectionCard(_ card: UIStackView, title: String, symbol: String, color: UIColor,
                                         instructions: String, status: UILabel, cardTitle: UILabel? = nil) -> UILabel {
        configureOutputCard(card)
        let icon = UIImageView(image: UIImage(systemName: symbol))
        icon.tintColor = color
        icon.contentMode = .scaleAspectFit
        icon.widthAnchor.constraint(equalToConstant: 22).isActive = true
        let titleLabel = cardTitle ?? UILabel()
        titleLabel.text = title
        titleLabel.font = .preferredFont(forTextStyle: .headline)
        titleLabel.adjustsFontForContentSizeCategory = true
        let header = UIStackView(arrangedSubviews: [icon, titleLabel])
        header.spacing = 8; header.alignment = .center
        let help = UILabel()
        help.text = instructions
        help.font = .preferredFont(forTextStyle: .subheadline)
        status.font = .preferredFont(forTextStyle: .footnote)
        status.textColor = .secondaryLabel
        for label in [help, status] {
            label.numberOfLines = 0
            label.adjustsFontForContentSizeCategory = true
        }
        card.addArrangedSubview(header)
        card.addArrangedSubview(help)
        card.addArrangedSubview(status)
        return help
    }


private func refreshVideoOutputSummary() {
        carLinkCard.isHidden = false
    }
    private func copy(_ url: String?, button: UIButton) {
        guard let url else { return }
        UIPasteboard.general.string = url
        button.setTitle(CWL("已复制"), for: .normal)
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { button.setTitle(CWL("复制"), for: .normal) }
    }
    @objc private func startPictureInPicture() {
        if !pictureInPicture.start() { statusLabel.text = CWL("暂时无法开启画中画") }
    }
private var displayAspectHeight: CGFloat {
        let plan = planDisplay()
        return CGFloat(plan.height) / CGFloat(plan.width)
    }
private func configureDisplay(_ config: inout ReceiverConfiguration) {
        let plan = planDisplay()
        config.rightHandDrive = driveControl.selectedSegmentIndex == 1
        config.width = plan.width; config.height = plan.height
        config.maxFPS = plan.fps; config.videoCodec = plan.codec
        config.widthPhysicalMM = plan.iconWidthMM
        config.viewArea = DisplayViewArea.load(output: outputMode.rawValue)
        config.showTouches = showTouchesSwitch.isOn
        if carButtonSwitch.isOn {
            config.oemIconPNG = customVehicleIcon ?? Self.carButtonIcon
            let label = String((nameField.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines).prefix(12))
            config.oemIconLabel = label.isEmpty ? "吉利星愿" : label
        }
        log(CWL("画面计划：{1}×{2} @ {3} FPS {4}（固定尺寸）", [String(describing: plan.width), String(describing: plan.height), String(describing: plan.fps), String(describing: plan.codec.displayName)]))
        config.carLinkHeadUnitAddress = nil
        config.carLinkPairingCode = carLinkPairingCode
        config.carLinkHandoff = pendingCarLinkHandoff
        if let handoff = config.carLinkHandoff {
            config.ssid = handoff.ssid
            config.password = handoff.psk
            if let channel = handoff.channel, (1...196).contains(channel) {
                config.wifiChannel = UInt8(channel)
            }
            config.name = "xylink"
        }
    }
    @objc private func toggleSettings() { revealSettings() }
    @objc private func driveChanged() {
        UserDefaults.standard.set(driveControl.selectedSegmentIndex == 1, forKey: "rightHandDrive")
    }
    @objc private func orientationChanged() {
        guard !running else { return }
        UserDefaults.standard.set(orientationControl.selectedSegmentIndex == 1, forKey: "portraitDisplay")
        updateVideoAspect()
        reloadVisibleSettings()
    }
    override var supportedInterfaceOrientations: UIInterfaceOrientationMask {
        guard fullscreenContainer != nil, UIDevice.current.userInterfaceIdiom == .pad else { return .all }
        return orientationControl.selectedSegmentIndex == 1 ? .portrait : .landscape
    }
    @objc private func showFullscreen() {
        guard displayedVideo, outputMode != .carLinkDirect, fullscreenContainer == nil else { return }
        view.endEditing(true)
        NSLayoutConstraint.deactivate(inlineVideoConstraints)
        videoSurface.removeFromSuperview()
        let container = UIView(); container.backgroundColor = .black; container.translatesAutoresizingMaskIntoConstraints = false
        fullscreenContainer = container; view.addSubview(container); container.addSubview(videoSurface)
        videoSurface.translatesAutoresizingMaskIntoConstraints = false
        fullscreenConstraints = [container.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            container.trailingAnchor.constraint(equalTo: view.trailingAnchor), container.topAnchor.constraint(equalTo: view.topAnchor),
            container.bottomAnchor.constraint(equalTo: view.bottomAnchor), videoSurface.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            videoSurface.trailingAnchor.constraint(equalTo: container.trailingAnchor), videoSurface.topAnchor.constraint(equalTo: container.topAnchor),
            videoSurface.bottomAnchor.constraint(equalTo: container.bottomAnchor)]
        NSLayoutConstraint.activate(fullscreenConstraints)
        if !sessionHasVehicleButton { addFullscreenExitButton(to: container) }
        navigationController?.setNavigationBarHidden(true, animated: false)
        setNeedsStatusBarAppearanceUpdate(); setNeedsUpdateOfHomeIndicatorAutoHidden()
        if UIDevice.current.userInterfaceIdiom == .pad {
            setNeedsUpdateOfSupportedInterfaceOrientations()
            view.window?.windowScene?.requestGeometryUpdate(.iOS(interfaceOrientations: supportedInterfaceOrientations)) { [weak self] _ in
                self?.log(CWL("请把 iPad 旋转到所选方向以获得全屏画面"))
            }
        }
    }

    private func addFullscreenExitButton(to container: UIView) {
        let exit = UIButton(type: .system)
        let icon = UIImage(systemName: "arrow.down.right.and.arrow.up.left", withConfiguration: UIImage.SymbolConfiguration(pointSize: 16, weight: .medium))
        exit.setImage(icon, for: .normal)
        exit.tintColor = .white
        exit.backgroundColor = .clear
        exit.layer.cornerRadius = 22
        exit.layer.borderWidth = 1
        exit.layer.borderColor = UIColor.white.withAlphaComponent(0.35).cgColor
        exit.layer.shadowColor = UIColor.black.cgColor
        exit.layer.shadowOpacity = 0.8
        exit.layer.shadowRadius = 2
        exit.layer.shadowOffset = .zero
        exit.accessibilityLabel = CWL("退出全屏")
        exit.addTarget(self, action: #selector(hideFullscreen), for: .touchUpInside)
        exit.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(exit)
        fullscreenExitButton = exit

        let constraints = [
            exit.widthAnchor.constraint(equalToConstant: 44), exit.heightAnchor.constraint(equalToConstant: 44),
            exit.topAnchor.constraint(equalTo: container.safeAreaLayoutGuide.topAnchor, constant: 8),
            exit.leadingAnchor.constraint(equalTo: container.safeAreaLayoutGuide.leadingAnchor, constant: 8)]
        NSLayoutConstraint.activate(constraints)
        fullscreenConstraints += constraints
        refreshFullscreenExitButton()
    }
    private func refreshFullscreenExitButton() {
        guard let exit = fullscreenExitButton else { return }
        if exit.alpha < 1 {
            UIView.animate(withDuration: 0.18, delay: 0, options: [.beginFromCurrentState, .allowUserInteraction]) {
                exit.alpha = 1
            }
        }
        if let fullscreenFadeTimer {
            fullscreenFadeTimer.fireDate = Date(timeIntervalSinceNow: 5)
            return
        }
        let timer = Timer(timeInterval: 5, repeats: false) { [weak self, weak exit] _ in
            self?.fullscreenFadeTimer = nil
            UIView.animate(withDuration: 0.3, delay: 0, options: [.beginFromCurrentState, .allowUserInteraction]) {
                exit?.alpha = 0.3
            }
        }
        fullscreenFadeTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    @objc private func hideFullscreen() {
        guard let container = fullscreenContainer else { return }
        fullscreenFadeTimer?.invalidate()
        fullscreenFadeTimer = nil
        fullscreenExitButton = nil
        UIView.performWithoutAnimation {
            NSLayoutConstraint.deactivate(fullscreenConstraints)
            fullscreenConstraints = []
            videoSurface.removeFromSuperview()
            container.removeFromSuperview()
            fullscreenContainer = nil
            restoreInlineVideoSurface()
            navigationController?.setNavigationBarHidden(false, animated: false)
            setNeedsUpdateOfSupportedInterfaceOrientations()
            setNeedsStatusBarAppearanceUpdate()
            setNeedsUpdateOfHomeIndicatorAutoHidden()
            view.layoutIfNeeded()
        }
        pictureInPicture.sourceMayBeReady()
    }

    private func restoreInlineVideoSurface() {
        inlineVideoContainer.addSubview(videoSurface)
        inlineVideoConstraints = [
            videoSurface.leadingAnchor.constraint(equalTo: inlineVideoContainer.leadingAnchor),
            videoSurface.trailingAnchor.constraint(equalTo: inlineVideoContainer.trailingAnchor),
            videoSurface.topAnchor.constraint(equalTo: inlineVideoContainer.topAnchor),
            videoSurface.bottomAnchor.constraint(equalTo: inlineVideoContainer.bottomAnchor)
        ]
        NSLayoutConstraint.activate(inlineVideoConstraints)
    }

    @objc private func networkNameChanged() {
        passwordLoadedForSSID = nil
        passwordField.text = ""; openNetworkSwitch.isOn = false; passwordStatus.text = ""
        // No table rebuild while the user is typing an SSID or composing Chinese text.
        refreshNetworkSummary()
    }
    @objc private func loadWiFiPassword() {
        let ssid = ssidField.text ?? ""
        // Merely revisiting the name field must not overwrite an edited password with Keychain.
        guard passwordLoadedForSSID != ssid else { return }
        passwordLoadedForSSID = ssid
        do {
            if let saved = try WiFiCredentials.password(for: ssid) {
                passwordField.text = saved; openNetworkSwitch.isOn = saved.isEmpty
                passwordStatus.text = WiFiCredentials.isTemporary(for: ssid)
                    ? WiFiCredentials.temporaryNotice : CWL("已读取保存的 Wi-Fi 配置")
            }
        } catch {
            if (error as NSError).domain == NSOSStatusErrorDomain,
               (error as NSError).code == Int(errSecMissingEntitlement) {
                passwordStatus.text = CWL("当前签名无法读取钥匙串（-34018）。请手动输入 Wi-Fi 密码，密码仅在本次 App 运行期间保留。")
            } else { passwordStatus.text = CWL("无法读取已保存的密码，请重新输入。") }
        }
    }
    private func refreshNetworkSummary() {
        let name = ssidField.text ?? ""
        connectionHelp.isHidden = false
        if needsNetworkDetails, !name.isEmpty {
            networkSummary.text = CWL("CarPlay Wi-Fi 预设：{1}", [String(describing: name)])
        } else if needsNetworkDetails {
            networkSummary.text = CWL("请在设置中添加或选择 Wi-Fi 预设。")
        } else {
            networkSummary.text = CWL("让两台设备连接同一个 Wi-Fi。")
        }
    }
    @objc private func detectNetwork() { refreshCurrentNetwork(requestPermission: true) }
    func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        guard awaitingNetworkPermission, manager.authorizationStatus != .notDetermined else { return }
        awaitingNetworkPermission = false
        guard activeWiFiForm != nil else { return }
        refreshCurrentNetwork(requestPermission: true)
    }
    private func refreshCurrentNetwork(requestPermission: Bool) {
        guard canDetectWiFiName, !running, !waitingForNetwork, !fetchingNetwork, needsNetworkDetails,
              requestPermission || (activeWiFiForm == nil && (ssidField.text ?? "").isEmpty) else { return }
        let authorization = locationManager.authorizationStatus
        if authorization == .notDetermined, requestPermission {
            awaitingNetworkPermission = true; locationManager.requestWhenInUseAuthorization(); return
        }
        guard authorization == .authorizedWhenInUse || authorization == .authorizedAlways else {
            if requestPermission {
                passwordStatus.text = CWL("可以手动填写 Wi-Fi 名称，也可允许定位后自动读取。")
                reloadVisibleSettings()
            }
            return
        }
        fetchingNetwork = true
        let previousSSID = ssidField.text
        let form = activeWiFiForm
        NEHotspotNetwork.fetchCurrent { [weak self] network in
            DispatchQueue.main.async {
                guard let self else { return }; self.fetchingNetwork = false
                guard !self.running, !self.ssidField.isFirstResponder, !self.passwordField.isFirstResponder,
                      self.ssidField.text == previousSSID, self.activeWiFiForm == form, !self.waitingForNetwork else { return }
                guard let network else {
                    if requestPermission {
                        self.passwordStatus.text = CWL("无法读取 Wi-Fi 名称，请手动填写。")
                        self.reloadVisibleSettings()
                    }
                    return
                }
                if self.ssidField.text != network.ssid {
                    self.ssidField.text = network.ssid; self.networkNameChanged(); self.loadWiFiPassword()
                }
                self.refreshNetworkSummary()
                if requestPermission { self.reloadVisibleSettings() }
            }
        }
    }
    @objc private func forgetWiFiPassword() {
        let ssid = ssidField.text ?? ""
        guard !ssid.isEmpty else { return }
        do {
            try WiFiCredentials.forget(ssid)
            WiFiPresetStore.remove(ssid)
            if let next = WiFiPresetStore.selected() { applyWiFiPreset(next) }
            else {
                ssidField.text = ""; passwordField.text = ""; channelField.text = "36"; openNetworkSwitch.isOn = false
                passwordLoadedForSSID = nil
                refreshWiFiPresetMenu(); refreshNetworkSummary()
            }
            passwordStatus.text = CWL("已删除 Wi-Fi 预设“{1}”", [String(describing: ssid)])
        } catch { passwordStatus.text = CWL("无法删除 Wi-Fi 预设：{1}", [String(describing: error.localizedDescription)]) }
    }
private func saveSettings(_ config: ReceiverConfiguration) -> Bool {
        let saveWiFi = needsNetworkDetails && config.carLinkHandoff == nil
        do { if saveWiFi { try WiFiCredentials.save(config.password, for: config.ssid) } }
        catch { statusLabel.text = CWL("无法安全保存 Wi-Fi 密码，请重试。"); return false }
        if saveWiFi {
            passwordStatus.text = WiFiCredentials.savedMessage(for: config.ssid)
            UserDefaults.standard.set(config.ssid, forKey: "wifiSSID")
            UserDefaults.standard.set(Int(config.wifiChannel), forKey: "wifiChannel")
            WiFiPresetStore.upsert(ssid: config.ssid, channel: config.wifiChannel, isOpen: openNetworkSwitch.isOn)
            refreshWiFiPresetMenu()
        }
        audioSettingChanged()
        UserDefaults.standard.set(resolutionControl.selectedSegmentIndex, forKey: "displayResolutionIndex")
        saveDisplaySettings()
        UserDefaults.standard.set(pictureInPictureTiming.selectedSegmentIndex != 0, forKey: "pictureInPictureEnabled")
        UserDefaults.standard.set(pictureInPictureTiming.selectedSegmentIndex, forKey: "pictureInPictureTiming")
        saveHeadUnitOutput()
        UserDefaults.standard.set(config.name, forKey: "receiverName")
        return true
    }
    @objc private func testSameDeviceTransport() {
        guard !running else {
            statusLabel.text = CWL("请先停止 CarPlay，再测试本机传输。")
            saveTransportProbeResult(CWL("blocked: CarPlay 正在运行"))
            return
        }
        transportProbeButton.isEnabled = false
        transportProbe.stop()
        do {
            let identifier = "xylink-Transport-Probe-\(UUID().uuidString)"
            try transportProbe.start(withIdentifier: identifier, transportType: 2)
            statusLabel.text = CWL("本机传输能力可用")
            log(CWL("CoreAccessories 已创建并发布 protocol-4 iAP2 endpoint"))
            saveTransportProbeResult(CWL("success: CoreAccessories 已发布 protocol-4 iAP2 endpoint"))
        } catch {
            statusLabel.text = CWL("本机传输能力不可用")
            log(CWL("CoreAccessories 传输测试失败：{1}", [String(describing: error.localizedDescription)]))
            saveTransportProbeResult("failure: \(error.localizedDescription)")
        }
        transportProbe.stop()
        transportProbeButton.isEnabled = true
    }
    private func saveTransportProbeResult(_ result: String) {
        guard let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first else { return }
        let value = "\(ISO8601DateFormatter().string(from: Date()))\n\(result)\n"
        do {
            try value.write(to: documents.appendingPathComponent("transport-probe.txt"), atomically: true, encoding: .utf8)
        } catch {
            log(CWL("无法保存传输测试结果：{1}", [String(describing: error.localizedDescription)]))
        }
    }
    private func loadIdentity() {
        let importing = ProcessInfo.processInfo.arguments.contains("--import-mfi-identity")
        do {
            if importing {
                identity = try AccessoryIdentityStore.importFromDocuments()
                log(CWL("MFi 身份验证通过并已保存到本机 Keychain"))
                saveIdentityImportResult(CWL("success: MFi 身份已验证并保存到 Keychain"))
            } else if let keychainIdentity = try? AccessoryIdentityStore.load() {
                identity = keychainIdentity
                log(CWL("已从 Keychain 载入 MFi 身份，ECDSA 自检通过"))
            } else {
                identity = try AccessoryIdentityStore.loadFromBundle()
                log(CWL("已从内置资源载入 MFi 身份，ECDSA 自检通过"))
            }
            startButton.isEnabled = true
            statusLabel.text = CWL("可以开始连接")
        } catch {
            identity = nil
            statusLabel.text = CWL("尚未导入有效的 MFi 身份"); startButton.isEnabled = false
            log(CWL("请通过 Documents/IdentityImport 导入 certificate.p7b、leaf.cer 和 private.x963。错误：{1}", [String(describing: error.localizedDescription)]))
            if importing { saveIdentityImportResult("failure: \(error.localizedDescription)") }
        }
    }
    private func saveIdentityImportResult(_ result: String) {
        guard let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first else { return }
        let value = "\(ISO8601DateFormatter().string(from: Date()))\n\(result)\n"
        do {
            try value.write(to: documents.appendingPathComponent("identity-import-result.txt"), atomically: true, encoding: .utf8)
        } catch {
            log(CWL("无法保存身份导入结果：{1}", [String(describing: error.localizedDescription)]))
        }
    }


@objc private func toggleReceiver() {
        if carLinkDiscoveryInProgress { cancelCarLinkSetup(); return }
        if running || waitingForNetwork { stop(); return }
        let startupAt = ProcessInfo.processInfo.systemUptime
        if modeControl.selectedSegmentIndex == 1 {
            log("本机 CarPlay 启动计时：开始")
        }
        clearStartupHint()
        view.endEditing(true)
        refreshNetworkAddresses()
        if pendingCarLinkHandoff == nil {
            if !carLinkPaired && carLinkPairingCode.count != 6 {
                let message = CWL("请输入车机屏幕显示的 6 位配对码。")
                statusLabel.text = message
                updateCarLinkStatus(message)
                carLinkPairingCodeField.becomeFirstResponder()
                return
            }
            beginCarLinkBluetoothSetup()
            return
        }
        let message: String?
        if !CarLinkOutput.isAvailable {
            message = CWL("当前构建未包含 CarLink 直连组件。")
        } else if identity == nil {
            message = CWL("需要导入 MFi 身份")
        } else if ReceiverConfiguration.wifiIPv4Address() == nil {
            message = CWL("请先加入 CarLink 车机可访问的 Wi-Fi。")
        } else if detectedCarLinkGateway.isEmpty {
            message = CWL("未找到当前 Wi-Fi 的 IPv4 网关，请重新连接 CarLink。")
        } else {
            message = nil
        }
        if let message {
            statusLabel.text = message
            updateCarLinkStatus(message)
            return
        }
        let channel = UInt8(channelField.text ?? "") ?? 36
        guard (1...196).contains(channel) else {
            revealSettings(); statusLabel.text = CWL("兼容信道请输入 1–196，或留空使用默认值 36。"); return
        }
        let carLinkHandoff = pendingCarLinkHandoff
        let password = carLinkHandoff.map(\.psk) ?? ""
        guard let identity else { return }
        guard let address = localCarPlayAddress else {
            waitForLocalNetwork(waitingForVehicle: false)
            return
        }
        var config = ReceiverConfiguration(name: nameField.text ?? "吉利星愿", address: address,
            ssid: ssidField.text ?? "", password: password, wifiChannel: channel, audioEnabled: true,
            deviceID: ReceiverConfiguration.persistentDeviceID())
        configureDisplay(&config)
        do { try config.validate(requiresWiFiCredentials: false) } catch {
            log(CWL("无法启动本机 CarPlay：{1}", [String(describing: error.localizedDescription)]))
            revealSettings(); statusLabel.text = error.localizedDescription; return
        }
        liveDisplay = DisplayPlan(width: config.width, height: config.height, fps: config.maxFPS,
                                  codec: config.videoCodec, iconWidthMM: config.widthPhysicalMM)
        updateVideoAspect()
        guard saveSettings(config) else { return }
        sessionHasVehicleButton = CarPlayInfo.vehicleButtonSize(in: config) != nil
        if keepAliveSwitch.isOn { keepAlive.start() }
        view.endEditing(true)
        running = true; modeControl.isEnabled = false; setEditing(false)
        startButton.setTitle(CWL("停止 CarLink 连接"), for: .normal)
        startButton.configuration?.image = UIImage(systemName: "stop.fill")
        statusLabel.text = CWL("正在连接 CarLink 车机…")
        updateProjectionActivity(restartingAutomatically ? "reconnecting" : "connecting")
        UIApplication.shared.isIdleTimerDisabled = true
        let startupID = UUID()
        localStartupID = startupID
        receiver.onProjectionVideoReady = { [weak self] in
            guard let self, self.running, self.localStartupID == startupID else { return }
            let elapsed = Int((ProcessInfo.processInfo.systemUptime - startupAt) * 1000)
            self.log("本机 CarPlay 启动计时：收到首个视频关键帧，累计 \(elapsed) ms")
            self.sameDevice.didReceiveVideo()
            self.updateProjectionActivity("video")
        }
        receiver.onListening = { [weak self] port, publicKey in
            guard let self, self.running, self.localStartupID == startupID else { return }
            self.markCarLinkStep(.controlChannel, .active)
            let elapsed = Int((ProcessInfo.processInfo.systemUptime - startupAt) * 1000)
            self.log("本机 CarPlay 启动计时：控制监听就绪，累计 \(elapsed) ms；无线公钥\(publicKey == nil ? "缺失" : "已就绪")")
            var live = config; live.port = port
            self.controlBrowser.start()
            if let wifi = try? AccessoryMessages.WiFi(ssid: live.ssid, password: live.password, channel: live.wifiChannel) {
                self.log("本机回环端点模式：原版无线（name=\(live.name)，提前 iAP2 + startWirelessSession）")
                if !self.sameDevice.waitingForWirelessSession {
                    self.sameDevice.startWireless(name: live.name, deviceID: live.deviceID, wifi: wifi,
                                                  identity: identity, expectsLocalControl: true,
                                                  retryStalledControl: true)
                }
                self.sameDevice.startWirelessSession(configuration: live, publicKey: publicKey)
            } else {
                self.log("本机回环端点模式：本地（group0，无 Wi-Fi 重配）")
                self.sameDevice.start(configuration: live, identity: identity,
                                      wirelessPublicKey: nil, retryStalledControl: true)
            }
        }
        receiver.setLocalVideoEnabled(false)
        receiver.start(configuration: config, identity: identity)
        watchStartupAddress(address)
    }


private var localCarPlayAddress: String? { browserAddress }

private func refreshNetworkAddresses() {
        refreshNetworkSummary()
    }

    private func waitForLocalNetwork(waitingForVehicle: Bool) {
        updateProjectionActivity("connecting")
        waitingForNetwork = true
        modeControl.isEnabled = false
        setEditing(false)
        startButton.setTitle(CWL("取消连接"), for: .normal)
        statusLabel.text = waitingForVehicle
            ? CWL("正在连接车辆。请在系统设置加入仪表 Wi-Fi。")
            : CWL("正在等待 Wi-Fi 分配 IP 地址…")
        networkStartupTask?.cancel()
        networkStartupTask = Task { [weak self] in
            var candidate: String?
            for _ in 0..<(waitingForVehicle ? 120 : 20) {
                try? await Task.sleep(nanoseconds: 500_000_000)
                guard !Task.isCancelled, let self else { return }
                let address = self.localCarPlayAddress
                if let address, address == candidate, UIApplication.shared.applicationState == .active {
                    self.waitingForNetwork = false
                    self.modeControl.isEnabled = true
                    self.setEditing(true)
                    self.restartingAutomatically = self.networkRestartCount > 0
                    self.toggleReceiver()
                    self.restartingAutomatically = false
                    if !self.running, !self.waitingForNetwork { self.endProjectionActivity() }
                    return
                }
                candidate = address
            }
            guard let self else { return }
            self.stop()
            self.statusLabel.text = CWL("未获得 Wi-Fi 地址。请连接正确的 Wi-Fi 后重试。")
        }
    }

    private func watchStartupAddress(_ initialAddress: String) {
        networkStartupTask?.cancel()
        networkStartupTask = Task { [weak self] in
            var candidate: String?
            var stableSamples = 0
            var lostAddress = false
            for _ in 0..<90 {
                try? await Task.sleep(nanoseconds: 500_000_000)
                guard !Task.isCancelled, let self, self.running, !self.displayedVideo else { return }
                let address = self.localCarPlayAddress
                self.refreshNetworkAddresses()
                if address == nil { lostAddress = true }
                if address != candidate { candidate = address; stableSamples = 0 }
                stableSamples += 1
                guard let address, address != initialAddress || lostAddress, stableSamples >= 3,
                      self.networkRestartCount < 2, UIApplication.shared.applicationState == .active else { continue }
                self.networkRestartCount += 1
                self.log(CWL("启动期间 Wi-Fi 已切换或恢复，使用当前地址重新连接 CarPlay"))
                self.stop(keepVehicleNavigation: true)
                self.restartingAutomatically = true
                self.toggleReceiver()
                self.restartingAutomatically = false
                return
            }
        }
    }

private func stop(keepVehicleNavigation: Bool = false, preservingBackgroundAudio: Bool = false,
                      preservingProjectionActivity: Bool = false) {
        if !preservingProjectionActivity { endProjectionActivity() }
        localStartupID = nil
        stopCarLinkGuard()
        CarLinkWiFi.cancel()
        carLinkBluetooth?.stop()
        carLinkBluetooth = nil
        carLinkPeerAlert?.dismiss(animated: false)
        carLinkDiscoveryInProgress = false
        carLinkSelectingPeer = false
        carLinkDiscoveryGeneration = UUID()
        pendingCarLinkHandoff = nil
        receiver.onProjectionVideoReady = nil
        networkStartupTask?.cancel()
        networkStartupTask = nil
        waitingForNetwork = false
        clearStartupHint()
        updateCarLinkStatus(CWL("等待启动 CarPlay。"))
        if !carLinkFailurePending { resetCarLinkProgress() }
        carLinkPairingAlert?.dismiss(animated: true)
        running = false
        sessionHasVehicleButton = false
        if !preservingBackgroundAudio { keepAlive.stop() }
        pictureInPicture.stop { [weak self] in
            guard let self, !self.running else { return }
            if !preservingBackgroundAudio { self.keepAlive.stop() }
            self.hideFullscreen()
            self.videoSurface.reset()
            self.inlineVideoContainer.isHidden = true
        }
        skippedLocalVideo = false
        videoActions.isHidden = true; controlBar.isHidden = true
        displayedVideo = false; didRequestImmediatePiP = false
        receiver.onListening = nil; bluetooth.stop(); sameDevice.stop(); controlBrowser.stop(); receiver.stop()
        modeControl.isEnabled = true
        UIApplication.shared.isIdleTimerDisabled = false; setEditing(true)
        modeChanged()
        statusLabel.text = identity == nil ? CWL("需要导入 MFi 身份") : CWL("已停止")
        log(CWL("CarLink 连接已停止"))
    }

    private func clearStartupHint() {
        startupHintTask?.cancel()
        startupHintTask = nil
        startupHintGeneration = UUID()
        startupHint.text = nil
        startupHint.isHidden = true
    }

    private func scheduleStartupHint() {
        guard modeControl.selectedSegmentIndex == 1, startupHintTask == nil else { return }
        let generation = startupHintGeneration
        let task = DispatchWorkItem { [weak self] in
            guard let self, self.startupHintGeneration == generation, self.running,
                  !self.displayedVideo, self.modeControl.selectedSegmentIndex == 1 else { return }
            self.startupHint.text = CWL("连接较久时，可尝试在系统设置中关闭再打开 Wi-Fi。当前仍在继续连接。")
            self.startupHint.isHidden = false
        }
        startupHintTask = task
        DispatchQueue.main.asyncAfter(deadline: .now() + 5, execute: task)
    }
@objc private func modeChanged() {
        if UIDevice.current.userInterfaceIdiom == .phone { modeControl.selectedSegmentIndex = 1 }
        UserDefaults.standard.set(modeControl.selectedSegmentIndex, forKey: "connectionMode")
        heading.text = CWL("星愿Link")
        explanation.text = CWL("通过Carlink把Carplay投屏到吉利星愿")
        connectionHelp.text = CWL("点击启动后自动搜索车机蓝牙并加入车机网络；首次连接请在启动按钮上方输入车机屏幕上的 6 位配对码，配对成功后自动记住车机。")
        refreshNetworkSummary()
        refreshVideoOutputSummary()
        startButton.isEnabled = identity != nil
        startButton.configuration?.image = UIImage(systemName: "play.fill")
        startButton.setTitle(CWL("启动 CarLink 连接"), for: .normal)
        statusLabel.text = identity == nil ? CWL("需要导入 MFi 身份") : CWL("准备就绪")
        updateCarLinkPairingUI()
        refreshCurrentNetwork(requestPermission: false)
    }
private func setEditing(_ value: Bool) {
        [nameField, ipField, ssidField, passwordField, channelField].forEach { $0.isEnabled = value }
        openNetworkSwitch.isEnabled = value
        orientationControl.isEnabled = value
        resolutionControl.isEnabled = value
        aspectRatioControl.isEnabled = value
        frameRateControl.isEnabled = value
        codecControl.isEnabled = value
        [sizeModeControl, iconSizeControl].forEach { $0.isEnabled = value }
        [showTouchesSwitch, carButtonSwitch].forEach { $0.isEnabled = value }
        driveControl.isEnabled = value
        bluetoothSetupSwitch.isEnabled = value
        transportProbeButton.isEnabled = value
        carLinkPairingCodeField.isEnabled = value
    }
@objc private func willResignActive() {
        guard running else { return }
        if keepAliveSwitch.isOn { keepAlive.start() }
        pictureInPicture.awaitAutomaticStart()
    }
@objc private func becameActive() {
        refreshNetworkAddresses()
        refreshProjectionActivity()
        runPendingProjectionCommand()
        pictureInPicture.returnedToForeground()
        receiver.setLocalVideoEnabled(false)
        if running { UIApplication.shared.isIdleTimerDisabled = true }
        pictureInPicture.contentDidChange()
        pictureInPicture.sourceMayBeReady()
        if running, keepAliveSwitch.isOn { keepAlive.start() }
    }
    @objc private func pictureInPictureTimingChanged() {
        UserDefaults.standard.set(pictureInPictureTiming.selectedSegmentIndex, forKey: "pictureInPictureTiming")
        UserDefaults.standard.set(pictureInPictureTiming.selectedSegmentIndex != 0, forKey: "pictureInPictureEnabled")
        didRequestImmediatePiP = false
        pictureInPicture.cancelPendingStart()
        updatePictureInPicturePolicy()
    }

private func updatePictureInPicturePolicy() {
        let timing = pictureInPictureTiming.selectedSegmentIndex
        pictureInPicture.setAutomatic(running && displayedVideo && timing != 0)
        guard running, displayedVideo, timing == 2, !didRequestImmediatePiP,
              presentedViewController == nil else { return }
        didRequestImmediatePiP = true
        _ = pictureInPicture.start()
    }

    // MARK: Follow the head unit


    /// CarPlay 车辆按钮图标：吉利车标（192×192 标准 PNG）。
    private static let carButtonIcon: Data? = {
        let base64 = """
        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
        tlQoLqYAAAAASUVORK5CYII=
        """.replacingOccurrences(of: "\n", with: "")
        return Data(base64Encoded: base64)
    }()
    private func resumeLocalVideo() {
        guard running, outputMode != .carLinkDirect else { return }
        videoSurface.resumeAfterBackground(skippedFrames: skippedLocalVideo)
        skippedLocalVideo = false
    }
@objc private func foregrounded() {
        refreshNetworkAddresses()
        guard running else {
            if !waitingForNetwork { modeChanged() }
            return
        }
        DispatchQueue.main.async { [weak self] in self?.applyAppearance() }
    }
@objc private func backgrounded() {
        guard running else { return }
        if keepAliveSwitch.isOn, !keepAlive.isRunning, keepAlive.start() { log(CWL("后台保持在进入后台时重试成功")) }
        if canRunInBackground {
            log(keepAlive.isRunning ? CWL("App 已进入后台，CarPlay 继续运行") : CWL("App 已进入后台，由画中画保持运行"))
        } else {
            log(CWL("App 已进入后台且没有画中画或后台保持，iOS 会挂起 App，已停止 CarLink"))
            stop()
        }
    }
    @objc private func copyLog() { UIPasteboard.general.string = lines.joined(separator: "\n") }
    private func log(_ message: String) {
        log(message, completion: nil)
    }
    private func log(_ message: String, completion: (() -> Void)?) {
        let timestamp = logClock.string(from: Date())
        lines.append("\(timestamp)  \(message)"); if lines.count > 200 { lines.removeFirst(lines.count - 200) }
        if logView.window != nil {
            logView.text = lines.joined(separator: "\n")
            if !logView.text.isEmpty { logView.scrollRangeToVisible(NSRange(location: logView.text.utf16.count - 1, length: 1)) }
        }
        LocalDiagnosticLog.append("\(timestamp)  \(message)", completion: completion)
        NSLog("[xylink] %@", message)
    }
}

// MARK: - Settings pages

extension ReceiverViewController {
    /// Initial values and change handlers for every setting control. The controls live on the
    /// settings pages; the rest of this controller reads them directly.
fileprivate func configureSettingsControls() {
        let defaults = UserDefaults.standard
        debugModeSwitch.isOn = LocalDiagnosticLog.isDebugModeEnabled
        debugModeSwitch.addTarget(self, action: #selector(debugModeChanged), for: .valueChanged)
        if !defaults.bool(forKey: "didApplyLeftHandDefaultV2") {
            defaults.set(false, forKey: "rightHandDrive"); defaults.set(true, forKey: "didApplyLeftHandDefaultV2")
        }
        driveControl.selectedSegmentIndex = defaults.bool(forKey: "rightHandDrive") ? 1 : 0
        driveControl.addTarget(self, action: #selector(driveChanged), for: .valueChanged)
        orientationControl.selectedSegmentIndex = defaults.bool(forKey: "portraitDisplay") ? 1 : 0
        orientationControl.addTarget(self, action: #selector(orientationChanged), for: .valueChanged)
        resolutionControl.selectedSegmentIndex = min(ReceiverConfiguration.resolutions.count - 1, max(0,
            defaults.object(forKey: "displayResolutionIndex") as? Int ?? ReceiverConfiguration.defaultResolutionIndex))
        aspectRatioControl.selectedSegmentIndex = ReceiverConfiguration.aspectRatios.firstIndex {
            $0.title == defaults.string(forKey: "displayAspectRatio")
        }.map { $0 + 1 } ?? 0
        sizeModeControl.selectedSegmentIndex = defaults.object(forKey: "displaySizeMode") as? Int ?? 0
        frameRateControl.selectedSegmentIndex = [0: 0, 30: 1, 60: 2][defaults.object(forKey: "displayMaxFPS") as? Int ?? 60] ?? 2
        codecControl.selectedSegmentIndex = ["auto": 0, "h264": 1, "h265": 2][defaults.string(forKey: "videoCodec") ?? "h264"] ?? 1
        let savedWidth = defaults.object(forKey: "widthPhysicalMM") as? Int ?? CarPlayInfo.defaultWidthPhysicalMM
        iconSizeControl.selectedSegmentIndex = ReceiverConfiguration.iconSizes.firstIndex { $0.widthMM == savedWidth } ?? 1
        showTouchesSwitch.isOn = defaults.bool(forKey: "showTouches")
        carButtonSwitch.isOn = defaults.object(forKey: "carButton") as? Bool ?? true
        let displayControls: [UIControl] = [resolutionControl, aspectRatioControl, sizeModeControl, frameRateControl, codecControl, iconSizeControl, showTouchesSwitch, carButtonSwitch]
        displayControls.forEach { $0.addTarget(self, action: #selector(displaySettingChanged), for: .valueChanged) }
        appearanceControl.selectedSegmentIndex = defaults.integer(forKey: "carPlayAppearance")
        appearanceControl.addTarget(self, action: #selector(appearanceChanged), for: .valueChanged)
        passwordField.isSecureTextEntry = true
        passwordField.textContentType = .password
        ipField.keyboardType = .decimalPad
        let legacyPiPEnabled = defaults.object(forKey: "pictureInPictureEnabled") as? Bool ?? true
        pictureInPictureTiming.selectedSegmentIndex = defaults.object(forKey: "pictureInPictureTiming") as? Int ?? (legacyPiPEnabled ? 1 : 0)
        pictureInPictureTiming.addTarget(self, action: #selector(pictureInPictureTimingChanged), for: .valueChanged)
        keepAliveSwitch.isOn = defaults.object(forKey: "backgroundKeepAlive") as? Bool ?? true
        keepAliveSwitch.addTarget(self, action: #selector(keepAliveChanged), for: .valueChanged)
    }

    // MARK: CarLink 首页配对与连接节点

    private var carLinkPairingDirectory: URL? {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?
            .appendingPathComponent("CarLinkPairing", isDirectory: true)
    }

    private func hasStoredCarLinkPeer() -> Bool {
        guard let dir = carLinkPairingDirectory,
              let files = try? FileManager.default.contentsOfDirectory(atPath: dir.path) else { return false }
        return files.contains { $0.hasPrefix("peer-") && $0.hasSuffix(".bin") }
    }

    private func clearStoredCarLinkPeers() {
        guard let dir = carLinkPairingDirectory,
              let files = try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) else { return }
        for file in files where file.lastPathComponent.hasPrefix("peer-") && file.pathExtension == "bin" {
            try? FileManager.default.removeItem(at: file)
        }
    }

    private func configureCarLinkPairingRow() {
        carLinkPairingRow.axis = .horizontal
        carLinkPairingRow.spacing = 8
        carLinkPairingRow.alignment = .center
        carLinkPairingCaption.text = CWL("车机配对码")
        carLinkPairingCaption.font = .preferredFont(forTextStyle: .subheadline)
        carLinkPairingCaption.textColor = .secondaryLabel
        carLinkPairingCaption.adjustsFontForContentSizeCategory = true
        carLinkPairingCodeField.font = .monospacedDigitSystemFont(ofSize: 18, weight: .semibold)
        carLinkPairingCodeField.textAlignment = .center
        carLinkPairingCodeField.borderStyle = .roundedRect
        carLinkPairingCodeField.keyboardType = .numberPad
        carLinkPairingCodeField.textContentType = .oneTimeCode
        carLinkPairingCodeField.placeholder = CWL("输入 6 位配对码")
        carLinkPairingCodeField.setContentHuggingPriority(.defaultLow, for: .horizontal)
        carLinkPairingCodeField.widthAnchor.constraint(greaterThanOrEqualToConstant: 130).isActive = true
        carLinkPairedLabel.text = CWL("✓ 已配对")
        carLinkPairedLabel.font = .preferredFont(forTextStyle: .subheadline)
        carLinkPairedLabel.textColor = .systemGreen
        carLinkPairedLabel.adjustsFontForContentSizeCategory = true
        carLinkRepairButton.configuration = .plain()
        carLinkRepairButton.configuration?.title = CWL("重新配对")
        carLinkRepairButton.configuration?.contentInsets = .zero
        carLinkRepairButton.addTarget(self, action: #selector(rePairCarLink), for: .touchUpInside)
        [carLinkPairingCaption, carLinkPairingCodeField, carLinkPairedLabel, carLinkRepairButton].forEach {
            carLinkPairingRow.addArrangedSubview($0)
        }
        carLinkPaired = UserDefaults.standard.bool(forKey: Self.carLinkPairedKey) || hasStoredCarLinkPeer()
        updateCarLinkPairingUI()
    }

    private func updateCarLinkPairingUI() {
        guard outputMode == .carLinkDirect else { carLinkPairingRow.isHidden = true; return }
        carLinkPairingRow.isHidden = false
        let unpaired = !carLinkPaired
        carLinkPairingCaption.isHidden = !unpaired
        carLinkPairingCodeField.isHidden = !unpaired
        carLinkPairedLabel.isHidden = unpaired
        carLinkRepairButton.isHidden = unpaired
    }

    private func markCarLinkPaired() {
        carLinkPaired = true
        carLinkFailurePending = false
        UserDefaults.standard.set(true, forKey: Self.carLinkPairedKey)
        carLinkPairingCodeField.resignFirstResponder()
        carLinkPairingCodeField.text = ""
        UserDefaults.standard.removeObject(forKey: "carLinkPairingCode")
        updateCarLinkPairingUI()
    }

    @objc private func rePairCarLink() {
        guard !running, !waitingForNetwork, !carLinkDiscoveryInProgress else {
            alert(CWL("请先停止连接"), CWL("停止当前 CarLink 连接后再重新配对。"))
            return
        }
        clearStoredCarLinkPeers()
        carLinkPaired = false
        UserDefaults.standard.set(false, forKey: Self.carLinkPairedKey)
        carLinkPairingCodeField.text = ""
        UserDefaults.standard.removeObject(forKey: "carLinkPairingCode")
        updateCarLinkPairingUI()
        resetCarLinkProgress()
        updateCarLinkStatus(CWL("请输入车机屏幕上的 6 位配对码重新配对。"))
        carLinkPairingCodeField.becomeFirstResponder()
    }

    private func configureCarLinkCard() {
        configureOutputCard(carLinkCard)
        let icon = UIImageView(image: UIImage(systemName: "car.rear.fill"))
        icon.tintColor = .systemIndigo
        icon.contentMode = .scaleAspectFit
        icon.widthAnchor.constraint(equalToConstant: 22).isActive = true
        let titleLabel = UILabel()
        titleLabel.text = "CarLink"
        titleLabel.font = .preferredFont(forTextStyle: .headline)
        titleLabel.adjustsFontForContentSizeCategory = true
        let header = UIStackView(arrangedSubviews: [icon, titleLabel])
        header.spacing = 8
        header.alignment = .center
        carLinkCard.addArrangedSubview(header)
        carLinkCard.addArrangedSubview(carLinkProgress)
        carLinkCardStatus.font = .preferredFont(forTextStyle: .footnote)
        carLinkCardStatus.textColor = .secondaryLabel
        carLinkCardStatus.numberOfLines = 0
        carLinkCardStatus.adjustsFontForContentSizeCategory = true
        carLinkCard.addArrangedSubview(carLinkCardStatus)
    }

    private func resetCarLinkProgress() {
        carLinkFailurePending = false
        carLinkProgress.reset()
    }

    private func markCarLinkStep(_ step: CarLinkStep, _ state: CarLinkStepState) {
        guard outputMode == .carLinkDirect else { return }
        carLinkProgress.mark(step, state)
    }

    private func markCarLinkFailure(_ message: String? = nil) {
        guard outputMode == .carLinkDirect else { return }
        carLinkFailurePending = true
        carLinkProgress.failCurrent()
        if let message { carLinkCardStatus.text = message }
    }

    private func handleCarLinkProgressMessage(_ message: String) {
        guard outputMode == .carLinkDirect, carLinkDiscoveryInProgress || running else { return }
        if message.contains("开始搜索蓝牙接收端") {
            markCarLinkStep(.prepare, .success)
            markCarLinkStep(.bluetooth, .active)
        }
        if message.contains("正在连接车机蓝牙") { markCarLinkStep(.bluetooth, .active) }
        if message.contains("已连接车机蓝牙") || message.contains("已收到网络参数") {
            markCarLinkStep(.bluetooth, .success)
        }
        if message.contains("正在建立 iAP2") || message.contains("本机 iAP2 链路已连接") {
            markCarLinkStep(.auth, .active)
        }
        if message.contains("iOS 已接受配件认证") { markCarLinkStep(.auth, .success) }
        if message.contains("iOS 已接受配件识别") {
            markCarLinkStep(.auth, .success)
            markCarLinkStep(.hotspotInfo, .active)
        }
        if message.contains("Wi-Fi 配置（0x5703）") || message.contains("Wi-Fi 配置通道") {
            markCarLinkStep(.hotspotInfo, .success)
            markCarLinkStep(.joinHotspot, .active)
        }
        if message.contains("正在等待 iOS 自动连接车机网络") {
            markCarLinkStep(.joinHotspot, .active)
        }
        if message.contains("系统组网路由已就绪") {
            markCarLinkStep(.joinHotspot, .success)
            markCarLinkStep(.controlChannel, .active)
        }
        if message.contains("正在连接 CarLink 车机") || message.contains("正在验证 CarLink 配对") ||
            message.contains("正在协商车机画面") || message.contains("配对验证通过") {
            markCarLinkStep(.deviceSession, .active)
        }
        if message.contains("车机已就绪") || message.contains("自动重连成功") {
            markCarLinkStep(.deviceSession, .success)
            markCarLinkStep(.ready, .success)
        }
        let failures = ["失败", "超时", "未通过", "无效", "被拒绝", "连接中断", "未找到", "无法"]
        if failures.contains(where: { message.contains($0) }) {
            markCarLinkFailure(message)
        }
    }

    private func handleCarLinkControlConnected() {
        carLinkControlSessionAlive = true
        guard outputMode == .carLinkDirect else { return }
        markCarLinkStep(.controlChannel, .success)
        markCarLinkStep(.deviceSession, .active)
    }

    private func handleCarLinkPlaying() {
        guard running, outputMode == .carLinkDirect else { return }
        markCarLinkPaired()
        markCarLinkStep(.deviceSession, .success)
        markCarLinkStep(.ready, .success)
        carLinkFailurePending = false
        if !displayedVideo {
            displayedVideo = true
            inlineVideoContainer.isHidden = true
            videoActions.isHidden = true
            controlBar.isHidden = false
            clearStartupHint()
            networkStartupTask?.cancel()
            networkStartupTask = nil
            statusLabel.text = CWL("CarLink 已就绪")
            log(CWL("CarLink 已就绪（本机不显示预览）"))
            updatePictureInPicturePolicy()
        }
        startCarLinkGuardIfNeeded()
    }

    private func startCarLinkGuardIfNeeded() {
        guard running, outputMode == .carLinkDirect, !carLinkGuardStarted else { return }
        carLinkGuardStarted = true
        carLinkGuard.start(targetSSID: lastCarLinkSSID, controlConnected: carLinkControlSessionAlive)
        log("车机断连守护已挂载（目标热点 SSID：\(lastCarLinkSSID ?? "未指定")）")
    }

    private func stopCarLinkGuard() {
        carLinkGuard.stop()
        carLinkGuardStarted = false
    }

    private func teardownCarLinkAfterDisconnect(reason: String) {
        if !Thread.isMainThread {
            DispatchQueue.main.async { [weak self] in self?.teardownCarLinkAfterDisconnect(reason: reason) }
            return
        }
        guard !carLinkTeardownInProgress, running || carLinkDiscoveryInProgress else { return }
        carLinkTeardownInProgress = true
        defer { carLinkTeardownInProgress = false }
        log("触发断连清理：\(reason)")
        stop()
        carLinkFailurePending = true
        carLinkProgress.mark(.ready, .failure)
        carLinkCardStatus.text = reason
        statusLabel.text = reason
        log("CarLink 已彻底停止，后台保活与画中画已关闭（保留已配对状态，不自动重连）")
    }

    private func handleCarLinkPairingInvalid() {
        guard outputMode == .carLinkDirect else { return }
        carLinkPaired = false
        UserDefaults.standard.set(false, forKey: Self.carLinkPairedKey)
        carLinkPairingCodeField.text = ""
        UserDefaults.standard.removeObject(forKey: "carLinkPairingCode")
        updateCarLinkPairingUI()
        carLinkPairingCodeField.becomeFirstResponder()
        markCarLinkFailure(CWL("请重新输入车机屏幕上的 6 位配对码。"))
        statusLabel.text = CWL("车机需要重新配对，请输入 6 位配对码。")
    }

    @objc private func carLinkPairingCodeChanged() {
        let digits = String((carLinkPairingCodeField.text ?? "").filter { "0123456789".contains($0) }.prefix(6))
        if carLinkPairingCodeField.text != digits { carLinkPairingCodeField.text = digits }
        UserDefaults.standard.set(digits, forKey: "carLinkPairingCode")
        if digits.count == 6, let id = pendingCarLinkPinID {
            pendingCarLinkPinID = nil
            log(CWL("使用首页配对码回复 CarLink 配对"))
            receiver.replyToCarLinkPairing(digits, request: id)
        }
    }
@objc private func saveHeadUnitOutput() {
        UserDefaults.standard.set(HeadUnitOutput.carLinkDirect.rawValue, forKey: "headUnitOutputV2")
        UserDefaults.standard.set((carLinkPairingCodeField.text ?? "").filter { "0123456789".contains($0) }, forKey: "carLinkPairingCode")
    }


    #if !targetEnvironment(macCatalyst)
    #endif


    @objc private func audioSettingChanged() {
        UserDefaults.standard.set(selectedSoundOutput.rawValue, forKey: "soundOutput")
    }
    @objc private func receiverNameChanged() {
        guard !running else { return }
        UserDefaults.standard.set(nameField.text ?? "xylink", forKey: "receiverName")
    }

    /// Shows settings and, when needed, takes the user to the relevant connection settings.
func revealSettings(wifi: Bool = false, output: Bool = false) {
        view.endEditing(true)
        if let navigation = settingsNavigation {
            if wifi, activeWiFiForm == nil {
                navigation.popToRootViewController(animated: false)
                navigation.pushViewController(wifiPage(), animated: true)
            }
            return
        }
        let root = rootSettingsPage()
        let navigation = UINavigationController(rootViewController: root)
        navigation.navigationBar.prefersLargeTitles = false
        root.navigationItem.rightBarButtonItem = UIBarButtonItem(systemItem: .done, primaryAction: UIAction { [weak self] _ in
            self?.settingsNavigation?.view.endEditing(true)
            self?.settingsNavigation?.dismiss(animated: true) { self?.settingsDismissed() }
        })
        navigation.presentationController?.delegate = self
        if wifi { navigation.pushViewController(wifiPage(), animated: false) }
        settingsNavigation = navigation
        present(navigation, animated: true)
    }

    fileprivate func settingsDismissed() {
        view.endEditing(true)
        UserDefaults.standard.set(nameField.text ?? "xylink", forKey: "receiverName")
        saveHeadUnitOutput()
        refreshNetworkSummary(); refreshVideoOutputSummary(); updateVideoAspect()
        updatePictureInPicturePolicy()
    }

    private var editingLockedFooter: String? { running ? CWL("CarPlay 运行中，停止后才能修改这些设置。") : nil }
    private func onOff(_ toggle: UISwitch) -> () -> String? { { toggle.isOn ? CWL("开") : CWL("关") } }
    private func page(_ title: String, _ build: @escaping () -> [SettingsSection]) -> SettingsPageController {
        SettingsPageController(title: title, build: build)
    }

    private func alert(_ title: String, _ message: String) {
        let alert = UIAlertController(title: title, message: message, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: CWL("好"), style: .default))
        (settingsNavigation ?? self).present(alert, animated: true)
    }

private func aboutLinks() -> [SettingsRow] {
        [
            .page(CWL("开源项目致谢"), icon: ("shippingbox.fill", .systemOrange)) { OpenSourceCreditsViewController() }
        ]
    }

    private func usagePage() -> SettingsPageController {
        page(CWL("使用说明")) {
            [
                SettingsSection(CWL("1. 准备车机和 iPhone"), [
                    .guide(CWL("车机打开 CarLink"), icon: ("car.fill", .systemIndigo),
                           CWL("在吉利星愿车机上打开 CarLink / 手机互联页面，等待车机准备就绪；首次配对时车机屏幕会显示 6 位配对码。")),
                    .guide(CWL("自动组网"), icon: ("wifi", .systemBlue),
                           CWL("点击启动后会自动通过蓝牙发现车机并向 iOS 请求加入车机热点，无需手动填写 IP 或网关；等待系统完成自动组网。"))
                ]),
                SettingsSection(CWL("2. 连接 CarLink"), [
                    .guide(CWL("启动接收端"), icon: ("play.circle.fill", .systemGreen),
                           CWL("首次配对在首页「启动 CarLink 连接」上方输入车机屏幕显示的 6 位配对码，再点击启动；配对成功后自动记住车机并显示「已配对」，之后直接启动即可。")),
                    .guide(CWL("等待车机就绪"), icon: ("display", .systemTeal),
                           CWL("配对验证通过后会自动协商画面、音乐和语音通道；看到「CarLink 已协商车机画面，车机已就绪」后即可在车机上查看和操控。"))
                ]),
                SettingsSection(CWL("3. 常见问题"), [
                    .guide(CWL("配对端口被拒绝或连接超时"), icon: ("arrow.clockwise", .systemOrange),
                           CWL("确认车机已打开 CarLink 热点后重试；若车机忘记了手机，请在首页「重新配对」输入车机屏幕显示的 6 位配对码。")),
                    .guide(CWL("行车中偶发断联"), icon: ("exclamationmark.circle", .systemOrange),
                           CWL("车机 Wi-Fi 或蓝牙断开时会自动停止 CarLink 并关闭后台保活，不做后台自动重连；再次使用时回到车机 CarLink 页面，点击首页启动即可。"))
                ])
            ]
        }
    }





    // MARK: Root

fileprivate func rootSettingsPage() -> SettingsPageController {
        page(CWL("设置")) { [unowned self] in
            var connection: [SettingsRow] = [
                .page(CWL("使用说明"), icon: ("book.fill", .systemOrange)) { [unowned self] in self.usagePage() }
            ]
            if needsNetworkDetails {
                connection.append(.page(CWL("Wi-Fi 与网络"), icon: ("wifi", .systemBlue), detail: { [unowned self] in
                    self.running || self.waitingForNetwork ? nil : CWL("添加")
                }) { [unowned self] in self.wifiForm(adding: true) })
            }
            connection.append(.page(CWL("Wi-Fi 预设"), icon: ("list.bullet", .systemBlue), detail: { WiFiPresetStore.selected()?.ssid ?? CWL("未选择") }) { [unowned self] in self.presetsPage() })
            return [
                SettingsSection(CWL("连接"), connection),
                SettingsSection("CarPlay", [
                    .page(CWL("车辆名称与按钮"), icon: ("car.fill", .systemBlue)) { [unowned self] in self.vehiclePage() },
                    .page(CWL("画面"), icon: ("rectangle.on.rectangle", .systemGreen), detail: { [unowned self] in
                        self.resolutionControl.selectedTitle.components(separatedBy: "（").first
                    }) { [unowned self] in self.displayPage() },
                    .control(CWL("CarPlay 外观"), icon: ("circle.lefthalf.filled", .systemBlue), appearanceControl),
                    .page(CWL("声音"), icon: ("speaker.wave.2.fill", .systemOrange), detail: { CWL("iPhone 输出") }) { [unowned self] in self.soundPage() },
                    .control(CWL("驾驶位"), icon: ("steeringwheel", .systemTeal), driveControl)
                ]),
                SettingsSection(CWL("后台与画中画"), footer: CWL("锁屏前，请在 iPhone「设置 › 通用 › CarPlay › 星愿Link」中打开「锁定时允许 CarPlay」。画中画仅显示保活卡片，车机画面不受影响。"), [
                    .control(CWL("锁屏与后台继续运行"), icon: ("lock.fill", .systemPurple), keepAliveSwitch),
                    .control(CWL("画中画开启时机"), icon: ("pip.fill", .systemIndigo), pictureInPictureTiming)
                ]),
                SettingsSection(CWL("支持"), [
                    .page(CWL("诊断与实验"), icon: ("stethoscope", .systemTeal), detail: {
                        LocalDiagnosticLog.isDebugModeEnabled ? CWL("调试模式已开启") : nil
                    }) { [unowned self] in self.diagnosticsPage() },
                    .page(CWL("关于"), icon: ("info.circle.fill", .systemGray)) { [unowned self] in self.aboutPage() }
                ])
            ]
        }
    }

    // MARK: CarPlay 画面

fileprivate func displayPage() -> SettingsPageController {
        page(CWL("画面")) { [unowned self] in
            var size: [SettingsRow] = [
                .control(CWL("画面比例"), icon: ("aspectratio", .systemGreen), aspectRatioControl),
                .control(CWL("分辨率"), icon: ("arrow.up.left.and.arrow.down.right", .systemGreen), resolutionControl)
            ]
            let plan = self.planDisplay()
            return [
                SettingsSection(footer: CWL("按分辨率档位与比例计算尺寸，短边至少 320 像素；车机画面上限 1920×1080 @ 30 FPS。")
                    + CWL("\n下次启动：{1}×{2} · {3} FPS · {4}", [String(describing: plan.width), String(describing: plan.height), String(describing: plan.fps), String(describing: plan.codec.displayName)]), size),
                SettingsSection(footer: CWL("车机互联固定使用 H.264 编码。"), [
                    .control(CWL("视频编码"), icon: ("film.fill", .systemGreen), codecControl),
                    .control(CWL("帧率"), icon: ("gauge.with.dots.needle.67percent", .systemGreen), frameRateControl)
                ]),
                self.viewAreaSection(),
                SettingsSection(footer: CWL("图标越小，一页放下的越多。默认车标可在「车辆名称与按钮」中更换。"), [
                    .control(CWL("CarPlay 图标大小"), icon: ("square.grid.2x2.fill", .systemPurple), iconSizeControl)
                ])
            ].filter { !$0.rows.isEmpty || $0.footer != nil }
        }
    }

    /// Row on the display page that opens the CarPlay area editor for the current output.
    private func viewAreaSection() -> SettingsSection {
        SettingsSection(footer: CWL("只让 CarPlay 画在输出画面的一部分，其余留黑。用于只显示画面一部分的仪表或自定义仪表布局。"), [
            .page(CWL("CarPlay 显示区域"), icon: ("rectangle.inset.filled", .systemGreen), detail: { [unowned self] in
                let plan = self.planDisplay()
                let area = DisplayViewArea.load(output: self.outputMode.rawValue)
                guard !area.isFull else { return CWL("全屏") }
                let rect = area.rect(width: plan.width, height: plan.height)
                return "\(rect.width)×\(rect.height)"
            }) { [unowned self] in self.viewAreaPage() }
        ])
    }

    /// Margins of the CarPlay area inside the output frame, saved per output.
    fileprivate func viewAreaPage() -> SettingsPageController {
        let output = outputMode.rawValue
        let preview = ViewAreaPreview()
        let summary = StatusLabel()
        summary.numberOfLines = 0
        summary.font = .preferredFont(forTextStyle: .footnote)
        summary.textColor = .secondaryLabel
        return page(CWL("CarPlay 显示区域")) { [unowned self] in
            let plan = self.planDisplay()
            func refresh() {
                let rect = DisplayViewArea.load(output: output).rect(width: plan.width, height: plan.height)
                preview.update(width: plan.width, height: plan.height, area: rect)
                summary.text = CWL("输出画面 {1}×{2}；CarPlay 区域 {3}×{4}，起点 ({5}, {6})。", [
                    String(plan.width), String(plan.height), String(rect.width), String(rect.height),
                    String(rect.x), String(rect.y)])
            }
            refresh()
            let current = DisplayViewArea.load(output: output)
            func margin(_ title: String, _ side: WritableKeyPath<DisplayViewArea, Int>, limit: Int) -> SettingsRow {
                let stepper = MarginStepper(maximum: limit)
                stepper.value = current[keyPath: side]
                stepper.isEnabled = !self.running
                stepper.addAction(UIAction { _ in
                    var area = DisplayViewArea.load(output: output)
                    area[keyPath: side] = stepper.value
                    area.save(output: output)
                    refresh()
                }, for: .valueChanged)
                return .control(title, stepper)
            }
            return [
                SettingsSection("CarLink", [.view(preview), .view(summary)]),
                SettingsSection(CWL("边距"), footer: (self.editingLockedFooter.map { $0 + "\n" } ?? "")
                    + CWL("按输出画面的像素计算，每种输出分别保存，下次启动 CarPlay 时生效。区域每边至少保留 320 像素。"), [
                    margin(CWL("左"), \.left, limit: plan.width),
                    margin(CWL("右"), \.right, limit: plan.width),
                    margin(CWL("上"), \.top, limit: plan.height),
                    margin(CWL("下"), \.bottom, limit: plan.height)
                ]),
                SettingsSection([.action(CWL("恢复全屏"), icon: ("arrow.up.left.and.arrow.down.right", .systemGray)) { [unowned self] in
                    guard !self.running else { return }
                    DisplayViewArea.full.save(output: output)
                    (self.settingsNavigation?.topViewController as? SettingsPageController)?.reload()
                }])
            ]
        }
    }

    /// Third level: screens CWL("跟随车机") has recorded. Tap to tick, swipe to delete.


    // MARK: 声音 / 车辆

fileprivate func soundPage() -> SettingsPageController {
        page(CWL("声音")) { [unowned self] in
            [SettingsSection(footer: CWL("想让车机出声，请先将 iPhone 与车机蓝牙配对并选中车机蓝牙音频。停止 CarLink 后普通音乐仍无声时，可在这里或控制中心重新选择蓝牙/扬声器，并检查媒体音量。"), [
                .info(CWL("声音输出"), CWL("由 iPhone 输出")),
                .info("当前声音路由", audioRouteDescription),
                .control("选择耳机或扬声器", icon: ("headphones", .systemOrange), audioRoutePicker)
            ])]
        }
    }

    private func savedSwitch(_ key: String, defaultValue: Bool = false, changed: @escaping (Bool) -> Void) -> UISwitch {
        let control = UISwitch()
        control.isOn = UserDefaults.standard.object(forKey: key) as? Bool ?? defaultValue
        control.addAction(UIAction { [weak control] _ in
            guard let control else { return }
            UserDefaults.standard.set(control.isOn, forKey: key)
            changed(control.isOn)
        }, for: .valueChanged)
        return control
    }







fileprivate func vehiclePage() -> SettingsPageController {
        page(CWL("车辆名称与按钮")) { [unowned self] in
            var sections: [SettingsSection] = [SettingsSection(footer: CWL("车辆名称显示在 CarPlay 车辆列表中。"), [
                .field(CWL("车辆名称"), nameField, placeholder: "吉利星愿")
            ])]
            var button: [SettingsRow] = [.control(CWL("显示车辆按钮"), icon: ("car.side.fill", .systemTeal), carButtonSwitch)]
            if let data = customVehicleIcon ?? Self.carButtonIcon, let image = UIImage(data: data) {
                let thumbnail = UIImageView(image: image)
                thumbnail.layer.cornerRadius = 8
                thumbnail.clipsToBounds = true
                thumbnail.widthAnchor.constraint(equalToConstant: 36).isActive = true
                thumbnail.heightAnchor.constraint(equalToConstant: 36).isActive = true
                let preview = UILabel()
                preview.text = customVehicleIcon == nil ? CWL("当前图标 · 默认吉利车标") : CWL("当前图标 · 自选图片")
                preview.font = .preferredFont(forTextStyle: .body)
                let row = UIStackView(arrangedSubviews: [thumbnail, preview])
                row.spacing = 12; row.alignment = .center
                button.append(.view(row))
            }
            if importingVehicleIcon {
                button.append(.info(CWL("正在读取照片…"), ""))
            } else if !running {
                button.append(.action(CWL("从照片选择图标"), icon: ("photo", .systemBlue)) { [unowned self] in
                    self.pickVehicleIcon()
                })
                if customVehicleIcon != nil {
                    button.append(.action(CWL("恢复默认图标")) { [unowned self] in
                        UserDefaults.standard.removeObject(forKey: Self.customVehicleIconKey)
                        self.reloadVisibleSettings()
                    })
                }
            }
            let footer = running ? CWL("停止连接后可更换图标。") : CWL("图片会居中裁成正方形，下次启动连接时生效。")
            sections.append(SettingsSection(CWL("CarPlay 车辆按钮"), footer: footer, button))
            return sections
        }
    }

    private func pickVehicleIcon() {
        guard !running, !importingVehicleIcon else { return }
        var configuration = PHPickerConfiguration()
        configuration.filter = .images
        configuration.selectionLimit = 1
        let picker = PHPickerViewController(configuration: configuration)
        picker.delegate = self
        (settingsNavigation ?? self).present(picker, animated: true)
    }

    private static func vehicleIconPNG(at url: URL) -> Data? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let thumbnail = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: 512,
                kCGImageSourceShouldCacheImmediately: true
              ] as CFDictionary) else { return nil }
        let size = CGSize(width: 120, height: 120)
        let image = UIImage(cgImage: thumbnail)
        let scale = max(size.width / image.size.width, size.height / image.size.height)
        let width = image.size.width * scale
        let height = image.size.height * scale
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        return UIGraphicsImageRenderer(size: size, format: format).pngData { _ in
            image.draw(in: CGRect(x: (size.width - width) / 2, y: (size.height - height) / 2, width: width, height: height))
        }
    }

    // MARK: Wi-Fi

    fileprivate func wifiPage() -> SettingsPageController { wifiForm(adding: false) }

    private func wifiForm(adding: Bool) -> SettingsPageController {
        let editable = !running && !waitingForNetwork
        let form = UUID()
        let previous = (ssidField.text, passwordField.text, channelField.text,
                        openNetworkSwitch.isOn, passwordLoadedForSSID, passwordStatus.text)
        let isAdding = adding && editable
        if isAdding {
            ssidField.text = ""; passwordField.text = ""; channelField.text = "36"
            openNetworkSwitch.isOn = false; passwordLoadedForSSID = nil; passwordStatus.text = nil
        }
        activeWiFiForm = form
        let title = isAdding ? CWL("添加 Wi-Fi") : editable ? CWL("编辑 Wi-Fi") : CWL("Wi-Fi 与网络")
        let controller = page(title) { [unowned self] in
            var current: [SettingsRow] = []
            if canDetectWiFiName && editable {
                current.append(.action(CWL("读取当前 Wi-Fi"), icon: ("antenna.radiowaves.left.and.right", .systemBlue)) { [unowned self] in
                    guard !self.running else { return }
                    self.detectNetwork()
                })
            }
            var fields: [SettingsRow] = []
            if modeControl.selectedSegmentIndex == 0 {
                fields.append(.field(CWL("本机 IP 地址"), ipField))
            }
            fields += [
                .field(CWL("Wi-Fi 名称"), ssidField),
                .field(CWL("密码"), passwordField, placeholder: CWL("开放网络留空")),
                .control(CWL("开放网络（无密码）"), openNetworkSwitch),
                .field(CWL("兼容信道"), channelField, placeholder: "36")
            ]
            var sections: [SettingsSection] = []
            if !current.isEmpty { sections.append(SettingsSection(current)) }
            sections.append(SettingsSection(footer: editingLockedFooter ?? CWL("返回自动保存。同名网络会更新原预设，兼容信道通常保持 36。"), fields))
            if editable, passwordStatus.text?.isEmpty == false { sections.append(SettingsSection([.note(passwordStatus)])) }
            return sections
        }
        controller.onLeave = { [weak self] in
            guard let self, self.activeWiFiForm == form else { return }
            self.activeWiFiForm = nil
            self.awaitingNetworkPermission = false
            guard editable, !self.running, !self.waitingForNetwork else { return }
            let hasName = !(self.ssidField.text ?? "").isEmpty
            if hasName, self.saveCurrentWiFiPreset() {
                self.refreshNetworkSummary()
                if WiFiCredentials.isTemporary(for: self.ssidField.text ?? "") {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in
                        self?.alert(CWL("Wi-Fi 密码仅本次使用"), WiFiCredentials.temporaryNotice)
                    }
                }
                return
            }
            let reason = hasName ? self.passwordStatus.text : nil
            (self.ssidField.text, self.passwordField.text, self.channelField.text,
             self.openNetworkSwitch.isOn, self.passwordLoadedForSSID, self.passwordStatus.text) = previous
            self.refreshNetworkSummary()
            if let reason {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in
                    self?.alert(CWL("Wi-Fi 未保存"), reason)
                }
            }
        }
        return controller
    }

    /// Select, edit or remove a saved Wi-Fi preset.
    fileprivate func presetsPage() -> SettingsPageController {
        page(CWL("Wi-Fi 预设")) { [unowned self] in
            let presets = WiFiPresetStore.presets()
            let editable = !running && !waitingForNetwork
            guard !presets.isEmpty else {
                return [SettingsSection(footer: editable ? CWL("添加预设后，切换网络时可直接选用。") : editingLockedFooter, editable ? [
                    .page(CWL("添加 Wi-Fi"), icon: ("plus", .systemBlue)) { [unowned self] in self.wifiForm(adding: true) }
                ] : [])]
            }
            let rows = presets.map { preset in
                var row = SettingsRow.action(preset.ssid) { [unowned self] in if editable { self.applyWiFiPreset(preset) } }
                if preset.isOpen { row.subtitle = { CWL("开放网络") } }
                row.checked = { WiFiPresetStore.selected()?.ssid == preset.ssid }
                row.onDelete = { [unowned self] in
                    guard !self.running else { return }
                    do { try WiFiCredentials.forget(preset.ssid) }
                    catch { self.alert(CWL("删除失败"), CWL("无法删除保存的密码，请重试。")); return }
                    WiFiPresetStore.remove(preset.ssid)
                    if self.ssidField.text == preset.ssid {
                        if let next = WiFiPresetStore.selected() { self.applyWiFiPreset(next) }
                        else {
                            self.ssidField.text = ""; self.passwordField.text = ""
                            self.passwordLoadedForSSID = nil; self.openNetworkSwitch.isOn = false
                            self.refreshNetworkSummary()
                        }
                    }
                }
                if !editable { row.onDelete = nil }
                return row
            }
            var sections = [SettingsSection(footer: editable ? CWL("轻点选用，左滑后确认删除。") : editingLockedFooter, rows)]
            if editable {
                sections.append(SettingsSection([.page(CWL("编辑当前预设"), icon: ("pencil", .systemBlue)) { [unowned self] in self.wifiPage() }]))
            }
            return sections
        }
    }

    // MARK: 输出方式

    private func presentCarLinkPeerPicker(_ peers: [CarLinkBluetooth.Peer]) {
        guard carLinkDiscoveryInProgress, peers.count > 1 else { return }
        if let existing = carLinkPeerAlert, existing.presentingViewController != nil {
            existing.dismiss(animated: false)
        }
        let alert = UIAlertController(title: CWL("选择 CarLink 接收端"),
                                      message: CWL("发现多个 CarLink 接收端，请点选设备名"),
                                      preferredStyle: .actionSheet)
        for peer in peers {
            alert.addAction(UIAlertAction(title: peer.name, style: .default) { [weak self] _ in
                guard let self, self.carLinkDiscoveryInProgress, let bluetooth = self.carLinkBluetooth else { return }
                self.carLinkSelectingPeer = true
                let message = CWL("正在连接车机蓝牙：{1}", [peer.name])
                self.statusLabel.text = message
                self.updateCarLinkStatus(message)
                self.log(message)
                bluetooth.select(peer.id)
            })
        }
        alert.addAction(UIAlertAction(title: CWL("取消"), style: .cancel) { [weak self] _ in
            self?.cancelCarLinkSetup()
        })
        if let popover = alert.popoverPresentationController {
            popover.sourceView = startButton
            popover.sourceRect = startButton.bounds
        }
        carLinkPeerAlert = alert
        present(alert, animated: true)
    }

    private func beginCarLinkBluetoothSetup() {
        guard identity != nil else {
            statusLabel.text = CWL("需要导入 MFi 身份")
            return
        }
        guard CarLinkOutput.isAvailable else {
            let message = CWL("当前构建未包含 CarLink 直连组件。")
            statusLabel.text = message
            updateCarLinkStatus(message)
            return
        }
        resetCarLinkProgress()
        let generation = UUID()
        carLinkDiscoveryGeneration = generation
        carLinkDiscoveryInProgress = true
        carLinkSelectingPeer = false
        waitingForNetwork = true
        modeControl.isEnabled = false
        setEditing(false)
        startButton.setTitle(CWL("取消连接"), for: .normal)
        startButton.configuration?.image = UIImage(systemName: "xmark")
        let initial = CWL("CarLink 开始搜索蓝牙接收端")
        statusLabel.text = initial
        updateCarLinkStatus(initial)
        log(initial)

        let bluetooth = CarLinkBluetooth(identity: ReceiverConfiguration.persistentDeviceID())
        carLinkBluetooth = bluetooth
        bluetooth.onStatus = { [weak self] text in
            DispatchQueue.main.async {
                guard let self, self.carLinkDiscoveryGeneration == generation, self.carLinkDiscoveryInProgress else { return }
                self.statusLabel.text = text
                self.updateCarLinkStatus(text)
                self.log(text)
            }
        }
        bluetooth.onLog = { [weak self] text in
            DispatchQueue.main.async {
                guard let self, self.carLinkDiscoveryGeneration == generation else { return }
                self.log(text)
            }
        }
        bluetooth.onSinglePeer = { [weak self] peer in
            DispatchQueue.main.async {
                guard let self, self.carLinkDiscoveryGeneration == generation, self.carLinkDiscoveryInProgress else { return }
                self.carLinkSelectingPeer = true
                let message = CWL("正在连接车机蓝牙：{1}", [peer.name])
                self.statusLabel.text = message
                self.updateCarLinkStatus(message)
                self.log(message)
                bluetooth.select(peer.id)
            }
        }
        bluetooth.onPeers = { [weak self] peers in
            DispatchQueue.main.async {
                guard let self, self.carLinkDiscoveryGeneration == generation, self.carLinkDiscoveryInProgress else { return }
                self.presentCarLinkPeerPicker(peers)
            }
        }
        bluetooth.onNetwork = { [weak self] peer, handoff in
            DispatchQueue.main.async {
                guard let self, self.carLinkDiscoveryGeneration == generation, self.carLinkDiscoveryInProgress else { return }
                self.handleCarLinkNetwork(peer: peer, handoff: handoff, generation: generation)
            }
        }
        bluetooth.onError = { [weak self] message in
            DispatchQueue.main.async {
                guard let self, self.carLinkDiscoveryGeneration == generation else { return }
                self.finishCarLinkSetupWithError(message)
            }
        }
        bluetooth.scan()
    }

    private func handleCarLinkNetwork(peer: CarLinkBluetooth.Peer, handoff: CarLinkHandoff, generation: UUID) {
        carLinkBluetooth?.stop()
        carLinkBluetooth = nil
        carLinkSelectingPeer = false
        markCarLinkStep(.bluetooth, .success)
        markCarLinkStep(.auth, .active)
        markCarLinkStep(.hotspotInfo, .active)
        let message = CWL("CarLink 已收到网络参数，类型 {1}", [String(describing: handoff.type)])
        statusLabel.text = message
        updateCarLinkStatus(message)
        log(message + " · 车机=\(peer.name)")
        // Original CarMode starts the CarPlay accessory probe as soon as the Bluetooth
        // handoff delivers the car Wi-Fi credentials, before joining the car network.
        // iOS then completes iAP2 auth/identification and reports 0x4300; 0x4301 is sent
        // only after NativeReceiver is listening and binds the session below.
        let earlyChannel = handoff.channel.flatMap { (1...196).contains($0) ? UInt8($0) : nil } ?? 36
        if let identity, let wifi = try? AccessoryMessages.WiFi(ssid: handoff.ssid, password: handoff.psk, channel: earlyChannel) {
            log("CarLink 提前建立本机配件会话（xylink，Wi-Fi 回环）")
            sameDevice.startWireless(name: "xylink", deviceID: ReceiverConfiguration.persistentDeviceID(),
                                     wifi: wifi, identity: identity, expectsLocalControl: true,
                                     retryStalledControl: true, deferStartupTimeouts: true)
        }
        CarLinkWiFi.join(handoff: handoff, configurationSentCount: { [weak self] in
            self?.sameDevice.wifiConfigurationsSentCount ?? 0
        }, onStatus: { [weak self] text in
            DispatchQueue.main.async {
                guard let self, self.carLinkDiscoveryGeneration == generation, self.carLinkDiscoveryInProgress else { return }
                self.statusLabel.text = text
                self.updateCarLinkStatus(text)
                self.log(text)
            }
        }, onLog: { [weak self] text in
            DispatchQueue.main.async {
                guard let self, self.carLinkDiscoveryGeneration == generation, self.carLinkDiscoveryInProgress else { return }
                self.log(text)
            }
        }, completion: { [weak self] result in
            DispatchQueue.main.async {
                guard let self, self.carLinkDiscoveryGeneration == generation, self.carLinkDiscoveryInProgress else { return }
                switch result {
                case .success:
                    self.markCarLinkStep(.joinHotspot, .success)
                    let ready = CWL("CarLink 系统组网路由已就绪，开始车机认证")
                    self.log(ready)
                    self.pendingCarLinkHandoff = handoff
                    if !handoff.ssid.isEmpty { self.lastCarLinkSSID = handoff.ssid }
                    self.carLinkDiscoveryInProgress = false
                    self.waitingForNetwork = false
                    self.carLinkBluetooth = nil
                    self.statusLabel.text = ready
                    self.updateCarLinkStatus(ready)
                    self.modeControl.isEnabled = true
                    self.setEditing(true)
                    self.startButton.configuration?.image = UIImage(systemName: "play.fill")
                    self.startButton.setTitle(CWL("启动 CarLink 连接"), for: .normal)
                    self.toggleReceiver()
                case .failure(let error):
                    // 原版超时/失败不自动重搜蓝牙，干净停止并提示在车机上重开配对页面。
                    self.finishCarLinkSetupWithError(error.localizedDescription)
                }
            }
        })
    }

    private func finishCarLinkSetupWithError(_ message: String) {
        CarLinkWiFi.cancel()
        markCarLinkFailure(message)
        carLinkBluetooth?.stop()
        sameDevice.stop()
        carLinkBluetooth = nil
        carLinkPeerAlert?.dismiss(animated: false)
        carLinkDiscoveryInProgress = false
        carLinkSelectingPeer = false
        carLinkDiscoveryGeneration = UUID()
        waitingForNetwork = false
        pendingCarLinkHandoff = nil
        modeControl.isEnabled = true
        setEditing(true)
        startButton.configuration?.image = UIImage(systemName: "play.fill")
        startButton.setTitle(CWL("启动 CarLink 连接"), for: .normal)
        statusLabel.text = message
        updateCarLinkStatus(message)
        log(message)
    }

    private func cancelCarLinkSetup() {
        log(CWL("已取消 CarLink 蓝牙连接"))
        CarLinkWiFi.cancel()
        resetCarLinkProgress()
        carLinkBluetooth?.stop()
        carLinkBluetooth = nil
        carLinkPeerAlert?.dismiss(animated: false)
        carLinkDiscoveryGeneration = UUID()
        carLinkDiscoveryInProgress = false
        carLinkSelectingPeer = false
        waitingForNetwork = false
        pendingCarLinkHandoff = nil
        stop()
    }

    private func presentCarLinkPairing(_ request: CarLinkOutput.PairingRequest, id: UUID) {
        guard running, outputMode == .carLinkDirect else { return }
        if request == .pin {
            let code = carLinkPairingCode
            if code.count == 6 {
                log(CWL("使用首页配对码自动回复 CarLink 配对"))
                receiver.replyToCarLinkPairing(code, request: id)
                return
            }
            // 车机忘记手机导致重新要求配对码：不弹窗，直接在首页亮出输入框，
            // 输入满 6 位后由 carLinkPairingCodeChanged() 自动回复。
            carLinkPaired = false
            UserDefaults.standard.set(false, forKey: Self.carLinkPairedKey)
            updateCarLinkPairingUI()
            pendingCarLinkPinID = id
            markCarLinkStep(.deviceSession, .active)
            let message = CWL("车机需要重新配对：请在首页输入 6 位配对码。")
            statusLabel.text = message
            updateCarLinkStatus(message)
            carLinkPairingCodeField.becomeFirstResponder()
            return
        }
        let alert = UIAlertController(title: CWL("确认 CarLink 配对"),
                                      message: CWL("请在首页确认 CarLink 配对，允许后将信任本次配对。"),
                                      preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: CWL("允许"), style: .default) { [weak self] _ in
            self?.receiver.replyToCarLinkPairing("approve", request: id)
        })
        alert.addAction(UIAlertAction(title: CWL("取消"), style: .cancel) { [weak self] _ in
            self?.receiver.replyToCarLinkPairing("", request: id)
        })
        var presenter: UIViewController = settingsNavigation ?? self
        while let presented = presenter.presentedViewController { presenter = presented }
        carLinkPairingAlert = alert
        presenter.present(alert, animated: true)
    }


    // MARK: 日志 / 实验 / 关于

    fileprivate func logPage() -> SettingsPageController {
        let controller = page(CWL("日志")) { [unowned self] in
            let debugEnabled = LocalDiagnosticLog.isDebugModeEnabled
            let footer = debugEnabled
                ? CWL("最近 200 条。调试模式已开启，可以查看和分享已存储的日志。")
                : CWL("最近 200 条。调试模式已关闭，诊断日志仍可导出。")
            return [
                SettingsSection(footer: footer, [.view(logView)]),
                SettingsSection([
                    .action(CWL("复制日志"), icon: ("doc.on.doc.fill", .systemBlue)) { [unowned self] in
                        self.copyLog(); self.alert(CWL("已复制"), CWL("日志已复制到剪贴板。"))
                    },
                    .action(CWL("导出诊断日志"), icon: ("square.and.arrow.up", .systemBlue)) { [unowned self] in
                        self.exportOrShareSessionLogs()
                    },
                    .page(CWL("调试模式"), icon: ("ant.fill", .systemOrange), detail: {
                        LocalDiagnosticLog.isDebugModeEnabled ? CWL("已开启") : CWL("已关闭")
                    }) { [unowned self] in
                        self.debugModePage()
                    }
                ])
            ]
        }
        logView.constraints.filter { $0.firstAttribute == .height }.forEach { $0.constant = 380 }
        controller.onAppear = { [unowned self] in
            self.logView.text = self.lines.joined(separator: "\n")
            if !self.logView.text.isEmpty { self.logView.scrollRangeToVisible(NSRange(location: self.logView.text.utf16.count - 1, length: 1)) }
        }
        return controller
    }

    fileprivate func debugModePage() -> SettingsPageController {
        page(CWL("调试模式")) { [unowned self] in
            let sizeDetail: () -> String? = {
                DiagnosticLogStore.formatByteCount(LocalDiagnosticLog.storageSummary().totalBytes)
            }
            let fileDetail: () -> String? = {
                let count = LocalDiagnosticLog.storageSummary().fileCount
                return count > 0 ? CWL("{1} 个文件", [String(count)]) : CWL("暂无文件")
            }
            return [
                SettingsSection(
                    footer: CWL("开启后最多保留 4 天的日志，每天最多 4 MB，达到上限时保留较新的记录。关闭后继续保留简短的诊断日志。"),
                    [
                        .control(CWL("调试模式"), icon: ("ant.fill", .systemOrange), self.debugModeSwitch)
                    ]
                ),
                SettingsSection(
                    CWL("日志存储"),
                    footer: CWL("清理将删除已保留在存储中的全部日志文件。"),
                    [
                        SettingsRow(title: CWL("日志存储占用"), detail: sizeDetail, kind: .info),
                        .page(CWL("查看日志"), icon: ("doc.text.magnifyingglass", .systemBlue), detail: fileDetail) {
                            DebugLogViewerController()
                        },
                        .action(CWL("分享日志"), icon: ("square.and.arrow.up", .systemBlue)) { [unowned self] in
                            self.shareStoredLogs()
                        },
                        .action(CWL("一键清理日志"), icon: ("trash.fill", .systemRed), destructive: true) { [unowned self] in
                            self.clearStoredLogs()
                        }
                    ]
                )
            ]
        }
    }

    @objc private func debugModeChanged() {
        let enabled = debugModeSwitch.isOn
        LocalDiagnosticLog.isDebugModeEnabled = enabled
        if enabled {
            log(CWL("调试模式已开启，正在保留更多诊断日志")) { [weak self] in
                (self?.settingsNavigation?.topViewController as? SettingsPageController)?.refreshDetails()
            }
        } else {
            log(CWL("调试模式已关闭，继续保留简短的诊断日志"))
            (settingsNavigation?.topViewController as? SettingsPageController)?.refreshDetails()
        }
    }

    private func shareStoredLogs() {
        LocalDiagnosticLog.export { [weak self] url in
            guard let self else { return }
            guard let url else {
                self.alert(CWL("暂无已存储的日志"), CWL("请先开启「调试模式」并运行后再分享，或在「日志」页面复制当前会话日志。"))
                return
            }
            self.presentShareSheet(for: url)
        }
    }

    private func exportOrShareSessionLogs() {
        LocalDiagnosticLog.export { [weak self] url in
            guard let self else { return }
            if let url {
                self.presentShareSheet(for: url)
                return
            }
            LocalDiagnosticLog.exportTransientLines(self.lines) { [weak self] transientURL in
                guard let self else { return }
                guard let transientURL else {
                    self.alert(CWL("暂无日志"), CWL("当前没有可导出的日志。"))
                    return
                }
                self.presentShareSheet(for: transientURL)
            }
        }
    }

    private func presentShareSheet(for url: URL) {
        let sheet = UIActivityViewController(activityItems: [url], applicationActivities: nil)
        var presenter: UIViewController = self
        while let next = presenter.presentedViewController { presenter = next }
        sheet.popoverPresentationController?.sourceView = presenter.view
        sheet.popoverPresentationController?.sourceRect = CGRect(
            x: presenter.view.bounds.midX, y: presenter.view.bounds.midY, width: 1, height: 1
        )
        presenter.present(sheet, animated: true)
    }

    private func clearStoredLogs() {
        LocalDiagnosticLog.clear { [weak self] in
            guard let self else { return }
            self.reloadVisibleSettings()
            self.alert(CWL("已清理"), CWL("已清空全部存储日志。"))
        }
    }


private func experimentSections() -> [SettingsSection] {
        [SettingsSection(CWL("实验性功能"), footer: CWL("检查这台 iPhone 是否允许 App 发布本机 iAP2 配件端点（本机 CarPlay 的前提）。CarPlay 运行中不能测试。"), [
            .action(CWL("测试本机传输能力"), icon: ("checkmark.shield.fill", .systemPink), detail: { [unowned self] in self.statusLabel.text }) { [unowned self] in
                self.testSameDeviceTransport()
            }
        ])]
    }

private func diagnosticsSection() -> SettingsSection {
        var system = utsname(); uname(&system)
        let model = withUnsafeBytes(of: &system.machine) {
            String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self)
        }
        let rows: [SettingsRow] = [
            .page(CWL("调试模式"), icon: ("ant.fill", .systemOrange), detail: {
                let summary = LocalDiagnosticLog.storageSummary()
                let state = LocalDiagnosticLog.isDebugModeEnabled ? CWL("已开启") : CWL("已关闭")
                if summary.totalBytes > 0 {
                    return "\(state) · \(DiagnosticLogStore.formatByteCount(summary.totalBytes))"
                }
                return state
            }) { [unowned self] in self.debugModePage() },
            .page(CWL("日志"), icon: ("doc.text.fill", .systemGray)) { [unowned self] in self.logPage() },
            .info(CWL("设备"), "\(model) · iOS \(UIDevice.current.systemVersion)")
        ]
        return SettingsSection(CWL("诊断信息"), rows)
    }

    private func diagnosticsPage() -> SettingsPageController {
        page(CWL("诊断与实验")) { [unowned self] in
            experimentSections() + [diagnosticsSection()]
        }
    }

    fileprivate func aboutPage() -> SettingsPageController {
        page(CWL("关于")) { [unowned self] in
            [
                SettingsSection([.view(self.aboutIdentityCard())]),
                SettingsSection(footer: "Copyright © 2026 xmz28", self.aboutLinks())
            ]
        }
    }

    private func aboutIdentityCard() -> UIView {
        let info = Bundle.main.infoDictionary ?? [:]
        let primaryIcon = (info["CFBundleIcons"] as? [String: Any])?["CFBundlePrimaryIcon"] as? [String: Any]
        let iconName = (primaryIcon?["CFBundleIconFiles"] as? [String])?.first
        let image = iconName.flatMap { UIImage(named: $0) } ?? Self.carButtonIcon.flatMap { UIImage(data: $0) }
        let icon = UIImageView(image: image)
        icon.contentMode = .scaleAspectFit
        icon.layer.cornerRadius = 17
        icon.layer.cornerCurve = .continuous
        icon.clipsToBounds = true
        icon.isAccessibilityElement = false
        NSLayoutConstraint.activate([
            icon.widthAnchor.constraint(equalToConstant: 76),
            icon.heightAnchor.constraint(equalTo: icon.widthAnchor)
        ])
        let name = UILabel()
        name.text = "星愿Link"
        name.font = .preferredFont(forTextStyle: .title2)
        name.adjustsFontForContentSizeCategory = true
        name.accessibilityTraits.insert(.header)
        let version = UILabel()
        version.text = CWL("版本 {1}（{2}）", [String(describing: info["CFBundleShortVersionString"] as? String ?? "-"), String(describing: info["CFBundleVersion"] as? String ?? "-")])
        version.font = .preferredFont(forTextStyle: .subheadline)
        version.textColor = .secondaryLabel
        version.adjustsFontForContentSizeCategory = true
        let introduction = UILabel()
        introduction.text = CWL("通过Carlink把Carplay投屏到吉利星愿")
        introduction.font = .preferredFont(forTextStyle: .subheadline)
        introduction.textColor = .secondaryLabel
        introduction.adjustsFontForContentSizeCategory = true
        introduction.textAlignment = .center
        introduction.numberOfLines = 0

        let card = UIStackView(arrangedSubviews: [icon, name, version, introduction])
        card.axis = .vertical
        card.alignment = .center
        card.spacing = 4
        card.setCustomSpacing(12, after: icon)
        card.setCustomSpacing(12, after: version)
        card.isLayoutMarginsRelativeArrangement = true
        card.directionalLayoutMargins = NSDirectionalEdgeInsets(top: 16, leading: 8, bottom: 16, trailing: 8)
        return card
    }

}


extension ReceiverViewController: UIAdaptivePresentationControllerDelegate {
func presentationControllerDidDismiss(_ presentationController: UIPresentationController) {
        settingsDismissed()
    }
}

extension ReceiverViewController: PHPickerViewControllerDelegate {
    func picker(_ picker: PHPickerViewController, didFinishPicking results: [PHPickerResult]) {
        guard let provider = results.first?.itemProvider else {
            picker.dismiss(animated: true)
            return
        }
        let identifier = provider.registeredTypeIdentifiers.first { UTType($0)?.conforms(to: .image) == true }
            ?? UTType.image.identifier
        picker.dismiss(animated: true) { [weak self] in
            self?.importVehicleIcon(from: provider, typeIdentifier: identifier)
        }
    }

    private func importVehicleIcon(from provider: NSItemProvider, typeIdentifier: String) {
        importingVehicleIcon = true
        reloadVisibleSettings()
        provider.loadFileRepresentation(forTypeIdentifier: typeIdentifier) { [weak self] url, _ in
            let png = url.flatMap(Self.vehicleIconPNG(at:))
            DispatchQueue.main.async {
                guard let self else { return }
                self.importingVehicleIcon = false
                defer { self.reloadVisibleSettings() }
                guard let png else {
                    self.alert(CWL("无法读取图片"), CWL("请选择另一张照片再试。"))
                    return
                }
                UserDefaults.standard.set(png, forKey: Self.customVehicleIconKey)
            }
        }
    }
}

#if !targetEnvironment(macCatalyst)
#endif
