import AppKit
import CoreVideo
import NyaMacCore

struct RemoteDisplayItem {
    let id: UInt32
    let name: String
    let width: Int
    let height: Int
    let refreshHz: Int
    let primary: Bool
    let hdr: Bool
    let isVirtual: Bool
    let virtualIndex: UInt32
}

struct RemoteStreamStats {
    var fps: Int = 0
    var bitrateKbps: Int = 0
    var targetKbps: Int = 0
    var encodeMsP50: Double = 0
    var encodeMsP99: Double = 0
    var captureMsP50: Double = 0
    var rttMs: Double = 0
    var lossPct: Double = 0
    var fecPercent: Int = 0
    var bitrateNote: String = ""
    var captureNote: String = ""
    var width: Int = 0
    var height: Int = 0
    var encoderName: String = ""
    var codecName: String = ""
    var hdr: Bool = false
    var transport: String = "udp"
}

/// One remote display window (one per active display `slot`), hosting:
/// - `MetalVideoView` for zero-copy aspect-ratio-preserving HDR/SDR rendering
/// - Auto-hide / pinnable top pill & dark HUD toolbar with full Windows-parity menus:
///   Display / Virtual Screen / Privacy Screen, Mode / Bitrate Policy / Transport,
///   Sound Mute, Mic, Keyboard Grab, Mouse Lock, File Send, Ctrl+Alt+Del, Fullscreen, Disconnect
/// - Remote cursor shape rendering (`NSCursor`)
/// - `Ctrl+Option+Shift+...` session hotkeys & drag-and-drop file upload
final class RemoteDisplayWindowController: NSWindowController, NSWindowDelegate, NSMenuDelegate {
    static let sessionTabbingIdentifier = "com.nyaremote.session"
    let slot: UInt32
    let videoView: MetalVideoView
    private let session: NyaSessionClient
    private let hostTitle: String
    private let rootView: RemoteInputContainerView
    private let keyboardGrabber = KeyboardGrabber()

    // Collapsed top handle (fullscreen auto-hide mode; draggable horizontally)
    private let pillView: DraggableTopHandleView

    // Expanded HUD toolbar (fullscreen) & Titlebar accessory (windowed mode)
    private let toolbarView: NSVisualEffectView
    private let toolbarStack: NSStackView
    private let hostBadgeDivider: NSView
    private let titlebarAccessory: NSTitlebarAccessoryViewController
    private let titlebarContainer: NSView
    private let hostBadgeLabel: NSTextField
    private let displayMenuBtn: NSButton
    private let pictureMenuBtn: NSButton
    private let soundBtn: NSButton
    private let micBtn: NSButton
    private let inputMenuBtn: NSButton
    private let moreMenuBtn: NSButton
    private let launcherBtn: NSButton
    private let disconnectBtn: NSButton
    private var pillCenterXConstraint: NSLayoutConstraint?
    private var toolbarCenterXConstraint: NSLayoutConstraint?
    private var toolbarStackConstraints: [NSLayoutConstraint] = []

    // Floating Stats HUD (top-left, toggled via Ctrl+Option+Shift+S)
    private let statsHudView: NSVisualEffectView
    private let statsHudLabel: NSTextField

    // Multi-client viewer takeover banner (top-center below toolbar)
    private let viewerBannerView: NSVisualEffectView
    private let viewerBannerLabel: NSTextField
    private let takeControlBtn: NSButton
    private let kickControlBtn: NSButton

    // Reconnecting status pill
    private let reconnectBannerView: NSVisualEffectView
    private let reconnectLabel: NSTextField

    // Bottom-right File Transfer Progress HUD
    private let transferHudView: NSVisualEffectView
    private let transferTitleLabel: NSTextField
    private let transferDetailLabel: NSTextField
    private let transferProgressBar: NSProgressIndicator
    private let transferCancelBtn: NSButton
    private var activeTransferId: UInt64 = 0
    private var transferHideTimer: Timer?

    private struct RawCursorShape {
        let width: Int
        let height: Int
        let hotX: Int
        let hotY: Int
        let premulRgba: Data
    }

    private var toolbarPinned: Bool = false
    private var toolbarHidden: Bool = false
    private var toolbarOffsetX: CGFloat = 0
    private var isInFullscreen: Bool = false
    private var isMenuOpen: Bool = false
    private var collapseTimer: Timer?
    private var rawCursorShapes: [UInt32: RawCursorShape] = [:]
    private var cursorCache: [UInt32: NSCursor] = [:]
    private var currentCursorShapeId: UInt32 = 0
    private var currentCursorVisible: Bool = true
    private var lastCursorScaleKey: Int = 0
    /// Strictly balanced 0/1 flag tracking whether *this* window controller currently holds
    /// an active `NSCursor.hide()` token, preventing process-wide reference-count leaks.
    private var localCursorHidden: Bool = false
    private var appDidResignActiveObserver: NSObjectProtocol?
    private var appDidBecomeActiveObserver: NSObjectProtocol?

    // Session & display state
    var displays: [RemoteDisplayItem] = []
    var activeDisplayId: UInt32 = 0
    var virtualDisplayAvailable: Bool = false
    var micDevice: String = ""
    var vdCount: UInt32 = 0
    var physicalOff: Bool = false
    var blockInput: Bool = false
    var isGameMode: Bool = false
    var bitratePolicy: String = "auto"
    var transportPref: String = "auto"
    var activeTransport: String = "udp"
    var routeModePref: String = "auto"
    var preferredRelay: String = ""
    var activePathLabel: String = "UDP 直连"
    var activePathShort: String = "UDP 直连"
    var activeRelayServer: String = ""
    var availableRelays: [String] = []
    private var noticeHideTimer: Timer?
    var swapCmdCtrl: Bool = false
    var invertScroll: Bool = false
    var localImeEnabled: Bool = false
    var relativeMouse: Bool = false
    var keyboardGrabbed: Bool = false
    var soundMuted: Bool = false
    var micEnabled: Bool = false
    var statsVisible: Bool = false
    var controlling: Bool = true
    var sharedFolders: [[String: Any]] = []
    var folderMountNote: String = ""
    var stats = RemoteStreamStats()

    // Callbacks wired by AppDelegate
    var onSoundMuteToggle: ((Bool) -> Void)?
    var onMicToggle: ((Bool) -> Void)?
    var onDisplaySetupChanged: ((UInt32, Bool, Bool, UInt32, UInt32) -> Void)?
    var onPrimaryDisplaySwitched: ((UInt32) -> Void)?
    var onModeChanged: ((String) -> Void)?
    var onBitratePolicyChanged: ((String) -> Void)?
    var onSwapCmdCtrlChanged: ((Bool) -> Void)?
    var onKeyboardGrabChanged: ((Bool) -> Void)?
    var onLocalImeChanged: ((Bool) -> Void)?
    var onToolbarHiddenChanged: ((Bool) -> Void)?
    var onInvertScrollChanged: ((Bool) -> Void)?
    var onOpenNewWindow: ((UInt32) -> Void)?
    var onCreateVirtualAndOpenWindow: (() -> Void)?
    var onTransportChanged: ((String) -> Void)?
    var onRouteChanged: ((String, String) -> Void)?
    var onStatsVisibilityChanged: ((Bool) -> Void)?
    var onWindowBackingSizeChanged: ((UInt32, UInt32) -> Void)?
    var onTakeControl: ((Bool) -> Void)?
    var onUpdateSharedFolders: (([[String: Any]]) -> Void)?
    var onShowLauncher: (() -> Void)?
    var onBecameKey: (() -> Void)?
    var onSecondaryWindowClosed: ((UInt32) -> Void)?
    var peerSessionsProvider: (() -> [(id: UUID, title: String, isCurrent: Bool)])?
    var onFocusPeerSession: ((UUID) -> Void)?
    var onMergeAllTabs: (() -> Void)?
    var onDisconnect: (() -> Void)?

    init(
        slot: UInt32,
        hostTitle: String,
        session: NyaSessionClient,
        swapCmdCtrl: Bool,
        preferTabbing: Bool = false,
        useFrameAutosave: Bool = true,
        initialMode: String = "office",
        initialBitratePolicy: String = "auto",
        initialTransport: String = "auto",
        initialRouteMode: String = "auto",
        initialPreferredRelay: String = "",
        availableRelays: [String] = [],
        initialSoundMuted: Bool = false,
        initialVdCount: UInt32 = 0,
        initialPhysicalOff: Bool = false,
        initialBlockInput: Bool = false,
        initialGrabKeyboard: Bool = false,
        initialLocalIme: Bool = false,
        initialToolbarHidden: Bool = false,
        initialInvertScroll: Bool = false
    ) {
        self.slot = slot
        self.hostTitle = hostTitle
        self.session = session
        self.swapCmdCtrl = swapCmdCtrl
        self.isGameMode = (initialMode == "game")
        self.bitratePolicy = initialBitratePolicy
        self.transportPref = initialTransport
        self.routeModePref = initialRouteMode
        self.preferredRelay = initialPreferredRelay
        self.availableRelays = availableRelays
        self.soundMuted = initialSoundMuted
        self.vdCount = initialVdCount
        self.physicalOff = initialPhysicalOff
        self.blockInput = initialBlockInput

        let win = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1280, height: 760),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        win.title = slot == 0 ? hostTitle : "\(hostTitle) — 显示器 \(slot + 1)"
        win.tabbingIdentifier = Self.sessionTabbingIdentifier
        win.tabbingMode = preferTabbing ? .preferred : .automatic
        win.center()
        if slot == 0 && useFrameAutosave {
            win.setFrameAutosaveName("NyaRemoteDisplaySlot0")
        }
        win.acceptsMouseMovedEvents = true
        win.collectionBehavior = [.fullScreenPrimary]
        win.backgroundColor = .black

        let root = RemoteInputContainerView(frame: win.contentView!.bounds)
        root.autoresizingMask = [.width, .height]
        win.contentView = root
        self.rootView = root

        self.videoView = MetalVideoView(frame: root.bounds)
        self.videoView.autoresizingMask = [.width, .height]
        root.addSubview(self.videoView)

        let darkAppearance = NSAppearance(named: .darkAqua)

        // Collapsed top-edge draggable handle (fullscreen only)
        self.pillView = DraggableTopHandleView(title: "▾ \(hostTitle)")
        self.pillView.translatesAutoresizingMaskIntoConstraints = false

        // Expanded dark HUD toolbar (fullscreen) & titlebar accessory (windowed)
        self.toolbarView = NSVisualEffectView()
        self.toolbarView.translatesAutoresizingMaskIntoConstraints = false
        self.toolbarView.material = .hudWindow
        self.toolbarView.blendingMode = .withinWindow
        self.toolbarView.state = .active
        self.toolbarView.appearance = darkAppearance
        self.toolbarView.wantsLayer = true
        self.toolbarView.layer?.cornerRadius = 11
        self.toolbarView.layer?.borderWidth = 0.5
        self.toolbarView.layer?.borderColor = NSColor(white: 1.0, alpha: 0.18).cgColor

        self.hostBadgeLabel = NSTextField(labelWithString: hostTitle)
        self.hostBadgeLabel.font = .monospacedDigitSystemFont(ofSize: 11.5, weight: .semibold)
        self.hostBadgeLabel.textColor = .white
        self.hostBadgeDivider = Self.makeDivider()

        self.displayMenuBtn = Self.makeHudButton("显示器 ▾")
        self.pictureMenuBtn = Self.makeHudButton("画面 ▾")
        self.soundBtn = Self.makeHudButton(initialSoundMuted ? "静音" : "声音")
        self.micBtn = Self.makeHudButton("麦克风")
        self.inputMenuBtn = Self.makeHudButton("键鼠 ▾")
        self.moreMenuBtn = Self.makeHudButton("⋯")
        self.launcherBtn = Self.makeHudButton("主界面")
        self.launcherBtn.toolTip = "打开 NyaRemoteControl 主界面 (⌃⌥⇧H)"
        self.disconnectBtn = Self.makeHudButton("断开")
        self.disconnectBtn.contentTintColor = NSColor(calibratedRed: 1.0, green: 0.42, blue: 0.42, alpha: 1.0)

        let stack = NSStackView(views: [
            self.hostBadgeLabel,
            self.hostBadgeDivider,
            self.displayMenuBtn,
            self.pictureMenuBtn,
            self.soundBtn,
            self.micBtn,
            self.inputMenuBtn,
            self.moreMenuBtn,
            Self.makeDivider(),
            self.launcherBtn,
            self.disconnectBtn,
        ])
        stack.translatesAutoresizingMaskIntoConstraints = false
        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = 6
        stack.edgeInsets = NSEdgeInsets(top: 5, left: 10, bottom: 5, right: 10)
        self.toolbarStack = stack

        self.titlebarContainer = NSView(frame: NSRect(x: 0, y: 0, width: 420, height: 28))
        self.titlebarAccessory = NSTitlebarAccessoryViewController()
        self.titlebarAccessory.view = self.titlebarContainer
        self.titlebarAccessory.layoutAttribute = .right

        // Floating Stats HUD (top-left)
        self.statsHudView = NSVisualEffectView()
        self.statsHudView.translatesAutoresizingMaskIntoConstraints = false
        self.statsHudView.material = .hudWindow
        self.statsHudView.blendingMode = .withinWindow
        self.statsHudView.state = .active
        self.statsHudView.appearance = darkAppearance
        self.statsHudView.wantsLayer = true
        self.statsHudView.layer?.cornerRadius = 10
        self.statsHudView.layer?.borderWidth = 0.5
        self.statsHudView.layer?.borderColor = NSColor(white: 1.0, alpha: 0.16).cgColor
        self.statsHudView.isHidden = true

        self.statsHudLabel = NSTextField(wrappingLabelWithString: "")
        self.statsHudLabel.translatesAutoresizingMaskIntoConstraints = false
        self.statsHudLabel.font = .monospacedSystemFont(ofSize: 11, weight: .regular)
        self.statsHudLabel.textColor = NSColor(white: 0.94, alpha: 1.0)
        self.statsHudLabel.isSelectable = false

        // Multi-client viewer takeover banner
        self.viewerBannerView = NSVisualEffectView()
        self.viewerBannerView.translatesAutoresizingMaskIntoConstraints = false
        self.viewerBannerView.material = .hudWindow
        self.viewerBannerView.blendingMode = .withinWindow
        self.viewerBannerView.state = .active
        self.viewerBannerView.appearance = darkAppearance
        self.viewerBannerView.wantsLayer = true
        self.viewerBannerView.layer?.cornerRadius = 10
        self.viewerBannerView.layer?.borderWidth = 0.75
        self.viewerBannerView.layer?.borderColor = NSColor(calibratedRed: 1.0, green: 0.72, blue: 0.25, alpha: 0.55).cgColor
        self.viewerBannerView.isHidden = true

        self.viewerBannerLabel = NSTextField(labelWithString: "正在观看")
        self.viewerBannerLabel.font = .systemFont(ofSize: 12, weight: .medium)
        self.viewerBannerLabel.textColor = NSColor(calibratedRed: 1.0, green: 0.84, blue: 0.45, alpha: 1.0)

        self.takeControlBtn = Self.makeHudButton("接管操作")
        self.kickControlBtn = Self.makeHudButton("顶掉对方")
        self.kickControlBtn.contentTintColor = NSColor(calibratedRed: 1.0, green: 0.45, blue: 0.45, alpha: 1.0)

        // Reconnecting banner
        self.reconnectBannerView = NSVisualEffectView()
        self.reconnectBannerView.translatesAutoresizingMaskIntoConstraints = false
        self.reconnectBannerView.material = .hudWindow
        self.reconnectBannerView.blendingMode = .withinWindow
        self.reconnectBannerView.state = .active
        self.reconnectBannerView.appearance = darkAppearance
        self.reconnectBannerView.wantsLayer = true
        self.reconnectBannerView.layer?.cornerRadius = 10
        self.reconnectBannerView.layer?.borderWidth = 0.75
        self.reconnectBannerView.layer?.borderColor = NSColor(calibratedRed: 0.45, green: 0.75, blue: 1.0, alpha: 0.5).cgColor
        self.reconnectBannerView.isHidden = true

        self.reconnectLabel = NSTextField(labelWithString: "")
        self.reconnectLabel.translatesAutoresizingMaskIntoConstraints = false
        self.reconnectLabel.font = .systemFont(ofSize: 12, weight: .medium)
        self.reconnectLabel.textColor = .white

        // File Transfer Progress HUD (bottom-right)
        self.transferHudView = NSVisualEffectView()
        self.transferHudView.translatesAutoresizingMaskIntoConstraints = false
        self.transferHudView.material = .hudWindow
        self.transferHudView.blendingMode = .withinWindow
        self.transferHudView.state = .active
        self.transferHudView.appearance = darkAppearance
        self.transferHudView.wantsLayer = true
        self.transferHudView.layer?.cornerRadius = 10
        self.transferHudView.layer?.borderWidth = 0.5
        self.transferHudView.layer?.borderColor = NSColor(white: 1.0, alpha: 0.18).cgColor
        self.transferHudView.isHidden = true

        self.transferTitleLabel = NSTextField(labelWithString: "")
        self.transferTitleLabel.font = .systemFont(ofSize: 12, weight: .medium)
        self.transferTitleLabel.textColor = .white
        self.transferTitleLabel.lineBreakMode = .byTruncatingMiddle

        self.transferDetailLabel = NSTextField(labelWithString: "")
        self.transferDetailLabel.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)
        self.transferDetailLabel.textColor = NSColor(white: 0.78, alpha: 1.0)

        self.transferProgressBar = NSProgressIndicator()
        self.transferProgressBar.translatesAutoresizingMaskIntoConstraints = false
        self.transferProgressBar.style = .bar
        self.transferProgressBar.isIndeterminate = false
        self.transferProgressBar.minValue = 0
        self.transferProgressBar.maxValue = 100
        self.transferProgressBar.doubleValue = 0

        self.transferCancelBtn = Self.makeHudButton("取消")
        self.transferCancelBtn.contentTintColor = NSColor(calibratedRed: 1.0, green: 0.45, blue: 0.45, alpha: 1.0)

        super.init(window: win)
        win.delegate = self

        // Wire button targets/actions
        self.displayMenuBtn.target = self
        self.displayMenuBtn.action = #selector(showDisplayMenu)
        self.pictureMenuBtn.target = self
        self.pictureMenuBtn.action = #selector(showPictureMenu)
        self.soundBtn.target = self
        self.soundBtn.action = #selector(toggleSoundMute)
        self.micBtn.target = self
        self.micBtn.action = #selector(toggleMic)
        self.inputMenuBtn.target = self
        self.inputMenuBtn.action = #selector(showInputMenu)
        self.moreMenuBtn.target = self
        self.moreMenuBtn.action = #selector(showMoreMenu)
        self.launcherBtn.target = self
        self.launcherBtn.action = #selector(showLauncherClicked)
        self.disconnectBtn.target = self
        self.disconnectBtn.action = #selector(disconnectClicked)
        self.takeControlBtn.target = self
        self.takeControlBtn.action = #selector(takeControlClicked)
        self.kickControlBtn.target = self
        self.kickControlBtn.action = #selector(kickControlClicked)
        self.transferCancelBtn.target = self
        self.transferCancelBtn.action = #selector(cancelActiveTransfer)

        // Assemble collapsed top-edge handle (fullscreen only)
        root.addSubview(pillView)
        let pillCX = pillView.centerXAnchor.constraint(equalTo: root.centerXAnchor, constant: 0)
        self.pillCenterXConstraint = pillCX
        NSLayoutConstraint.activate([
            pillCX,
            pillView.topAnchor.constraint(equalTo: root.topAnchor),
            pillView.heightAnchor.constraint(equalToConstant: 18),
        ])
        pillView.onClick = { [weak self] in
            self?.pillClicked()
        }
        pillView.onHoverExpand = { [weak self] in
            guard let self, self.isInFullscreen, !self.toolbarPinned, !self.relativeMouse, !self.toolbarHidden else { return }
            self.collapseTimer?.invalidate()
            self.setToolbarExpanded(true, animated: true)
        }
        pillView.onDragOffsetDelta = { [weak self] dx in
            guard let self else { return }
            self.toolbarOffsetX += dx
            self.clampToolbarOffset()
        }
        pillView.onDragEnded = { [weak self] in
            guard let self else { return }
            UserDefaults.standard.set(Double(self.toolbarOffsetX), forKey: "nya.toolbarOffsetX")
        }

        // Assemble expanded HUD toolbar (fullscreen only)
        root.addSubview(toolbarView)
        let barCX = toolbarView.centerXAnchor.constraint(equalTo: root.centerXAnchor, constant: 0)
        self.toolbarCenterXConstraint = barCX
        NSLayoutConstraint.activate([
            barCX,
            toolbarView.topAnchor.constraint(equalTo: root.topAnchor, constant: 6),
            toolbarView.heightAnchor.constraint(equalToConstant: 36),
        ])

        // Assemble Stats HUD
        statsHudView.addSubview(statsHudLabel)
        NSLayoutConstraint.activate([
            statsHudLabel.leadingAnchor.constraint(equalTo: statsHudView.leadingAnchor, constant: 10),
            statsHudLabel.trailingAnchor.constraint(equalTo: statsHudView.trailingAnchor, constant: -10),
            statsHudLabel.topAnchor.constraint(equalTo: statsHudView.topAnchor, constant: 8),
            statsHudLabel.bottomAnchor.constraint(equalTo: statsHudView.bottomAnchor, constant: -8),
        ])
        root.addSubview(statsHudView)
        NSLayoutConstraint.activate([
            statsHudView.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 12),
            statsHudView.topAnchor.constraint(equalTo: root.topAnchor, constant: 52),
            statsHudView.widthAnchor.constraint(lessThanOrEqualToConstant: 360),
        ])

        // Assemble Viewer Takeover Banner
        let viewerStack = NSStackView(views: [viewerBannerLabel, takeControlBtn, kickControlBtn])
        viewerStack.translatesAutoresizingMaskIntoConstraints = false
        viewerStack.orientation = .horizontal
        viewerStack.alignment = .centerY
        viewerStack.spacing = 8
        viewerStack.edgeInsets = NSEdgeInsets(top: 6, left: 12, bottom: 6, right: 10)
        viewerBannerView.addSubview(viewerStack)
        NSLayoutConstraint.activate([
            viewerStack.leadingAnchor.constraint(equalTo: viewerBannerView.leadingAnchor),
            viewerStack.trailingAnchor.constraint(equalTo: viewerBannerView.trailingAnchor),
            viewerStack.topAnchor.constraint(equalTo: viewerBannerView.topAnchor),
            viewerStack.bottomAnchor.constraint(equalTo: viewerBannerView.bottomAnchor),
        ])
        root.addSubview(viewerBannerView)
        NSLayoutConstraint.activate([
            viewerBannerView.centerXAnchor.constraint(equalTo: root.centerXAnchor),
            viewerBannerView.topAnchor.constraint(equalTo: root.topAnchor, constant: 52),
        ])

        // Assemble Reconnect Banner
        reconnectBannerView.addSubview(reconnectLabel)
        NSLayoutConstraint.activate([
            reconnectLabel.leadingAnchor.constraint(equalTo: reconnectBannerView.leadingAnchor, constant: 14),
            reconnectLabel.trailingAnchor.constraint(equalTo: reconnectBannerView.trailingAnchor, constant: -14),
            reconnectLabel.topAnchor.constraint(equalTo: reconnectBannerView.topAnchor, constant: 7),
            reconnectLabel.bottomAnchor.constraint(equalTo: reconnectBannerView.bottomAnchor, constant: -7),
        ])
        root.addSubview(reconnectBannerView)
        NSLayoutConstraint.activate([
            reconnectBannerView.centerXAnchor.constraint(equalTo: root.centerXAnchor),
            reconnectBannerView.topAnchor.constraint(equalTo: root.topAnchor, constant: 96),
        ])

        // Assemble Transfer Progress HUD
        let transferTopRow = NSStackView(views: [transferTitleLabel, transferCancelBtn])
        transferTopRow.orientation = .horizontal
        transferTopRow.alignment = .centerY
        transferTopRow.spacing = 8

        let transferStack = NSStackView(views: [transferTopRow, transferProgressBar, transferDetailLabel])
        transferStack.translatesAutoresizingMaskIntoConstraints = false
        transferStack.orientation = .vertical
        transferStack.alignment = .leading
        transferStack.spacing = 6
        transferStack.edgeInsets = NSEdgeInsets(top: 10, left: 12, bottom: 10, right: 12)
        transferHudView.addSubview(transferStack)
        NSLayoutConstraint.activate([
            transferStack.leadingAnchor.constraint(equalTo: transferHudView.leadingAnchor),
            transferStack.trailingAnchor.constraint(equalTo: transferHudView.trailingAnchor),
            transferStack.topAnchor.constraint(equalTo: transferHudView.topAnchor),
            transferStack.bottomAnchor.constraint(equalTo: transferHudView.bottomAnchor),
            transferTopRow.widthAnchor.constraint(equalToConstant: 266),
            transferProgressBar.widthAnchor.constraint(equalToConstant: 266),
        ])
        root.addSubview(transferHudView)
        NSLayoutConstraint.activate([
            transferHudView.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -14),
            transferHudView.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -14),
            transferHudView.widthAnchor.constraint(equalToConstant: 290),
        ])

        // Restore persisted local UI layout & per-host input/toolbar preferences
        let defaults = UserDefaults.standard
        self.toolbarPinned = defaults.bool(forKey: "nya.toolbarPinned")
        self.toolbarHidden = initialToolbarHidden
        if self.toolbarHidden {
            self.toolbarPinned = false
        }
        self.toolbarOffsetX = CGFloat(defaults.double(forKey: "nya.toolbarOffsetX"))
        self.invertScroll = initialInvertScroll
        self.localImeEnabled = initialLocalIme
        self.rootView.localImeEnabled = self.localImeEnabled

        // In windowed mode, host toolbar controls in the native window titlebar (zero video overlap).
        // Fullscreen mode switches automatically to the top-edge draggable HUD handle + toolbar.
        attachToolbarStack(toTitlebar: true)
        refreshButtonStates()

        // Wire input handlers
        root.onHotkey = { [weak self] keyCode in
            self?.handleSessionHotkey(keyCode) ?? false
        }
        root.onKeyEvent = { [weak self] keyCode, down in
            guard let self, self.controlling else { return }
            if let sc = KeyMap.macToScancode(keyCode, swapCmdCtrl: self.swapCmdCtrl) {
                self.session.sendKey(scancode: sc.code, extended: sc.extended, down: down)
            }
        }
        root.onTextInput = { [weak self] text in
            guard let self, self.controlling, !text.isEmpty else { return }
            self.session.sendText(text)
        }
        root.videoRectProvider = { [weak self] in
            guard let self else { return .zero }
            return self.videoView.convert(self.videoView.videoRectInBounds(), to: self.rootView)
        }
        root.onPointerPresenceChanged = { [weak self] in
            self?.syncLocalCursor()
        }
        root.onMouseMove = { [weak self] pt, dx, dy in
            guard let self else { return }
            self.handleTopEdgeHover(pointInRoot: pt)
            self.syncLocalCursor()
            guard self.controlling else { return }
            if self.relativeMouse {
                self.session.sendMouseRel(dx: Int32(dx), dy: Int32(dy))
            } else {
                let rect = self.videoView.videoRectInBounds()
                guard rect.width > 0 && rect.height > 0 else { return }
                let nx = max(0, min(1, (pt.x - rect.origin.x) / rect.width))
                let ny = max(0, min(1, 1.0 - (pt.y - rect.origin.y) / rect.height))
                self.session.sendMouseAbs(
                    x: UInt32(nx * 65535.0),
                    y: UInt32(ny * 65535.0),
                    slot: self.slot
                )
            }
        }
        root.onMouseButton = { [weak self] btn, down in
            guard let self, self.controlling else { return }
            self.session.sendMouseButton(btn, down: down)
        }
        root.onWheel = { [weak self] dx, dy in
            guard let self, self.controlling else { return }
            let sign: Int32 = self.invertScroll ? -1 : 1
            self.session.sendWheel(dx: dx * sign, dy: dy * sign)
        }
        root.onFilesDropped = { [weak self] paths in
            self?.sendFilePaths(paths)
        }

        self.appDidResignActiveObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didResignActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.releaseCursorAndMouseCapture()
        }
        self.appDidBecomeActiveObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.syncLocalCursor()
        }

        if initialGrabKeyboard {
            applyKeyboardGrab(true, promptIfDenied: false)
        }
    }

    deinit {
        if let obs = appDidResignActiveObserver {
            NotificationCenter.default.removeObserver(obs)
        }
        if let obs = appDidBecomeActiveObserver {
            NotificationCenter.default.removeObserver(obs)
        }
        let wasHidden = localCursorHidden
        let wasRel = relativeMouse
        if wasHidden || wasRel {
            if Thread.isMainThread {
                if wasRel { CGAssociateMouseAndMouseCursorPosition(1) }
                if wasHidden { NSCursor.unhide() }
            } else {
                DispatchQueue.main.async {
                    if wasRel { CGAssociateMouseAndMouseCursorPosition(1) }
                    if wasHidden { NSCursor.unhide() }
                }
            }
        }
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) not supported") }

    private static func makeHudButton(_ title: String) -> NSButton {
        let btn = NSButton(title: title, target: nil, action: nil)
        btn.bezelStyle = .rounded
        btn.controlSize = .small
        btn.font = .systemFont(ofSize: 11.5, weight: .medium)
        return btn
    }

    private static func makeDivider() -> NSView {
        let v = NSView()
        v.translatesAutoresizingMaskIntoConstraints = false
        v.wantsLayer = true
        v.layer?.backgroundColor = NSColor(white: 1.0, alpha: 0.2).cgColor
        NSLayoutConstraint.activate([
            v.widthAnchor.constraint(equalToConstant: 1),
            v.heightAnchor.constraint(equalToConstant: 16),
        ])
        return v
    }

    // MARK: - Titlebar (Windowed) & Auto-Hide Top Handle (Fullscreen)

    private func attachToolbarStack(toTitlebar: Bool) {
        NSLayoutConstraint.deactivate(toolbarStackConstraints)
        toolbarStackConstraints.removeAll()
        toolbarStack.removeFromSuperview()
        collapseTimer?.invalidate()
        pillView.cancelHover()

        if toTitlebar {
            hostBadgeLabel.isHidden = true
            hostBadgeDivider.isHidden = true
            toolbarStack.spacing = 4
            toolbarStack.edgeInsets = NSEdgeInsets(top: 2, left: 4, bottom: 2, right: 8)
            titlebarContainer.addSubview(toolbarStack)
            toolbarStackConstraints = [
                toolbarStack.leadingAnchor.constraint(equalTo: titlebarContainer.leadingAnchor),
                toolbarStack.trailingAnchor.constraint(equalTo: titlebarContainer.trailingAnchor),
                toolbarStack.centerYAnchor.constraint(equalTo: titlebarContainer.centerYAnchor),
            ]
            NSLayoutConstraint.activate(toolbarStackConstraints)
            updateTitlebarAccessorySize()
            if let win = window, !win.titlebarAccessoryViewControllers.contains(titlebarAccessory) {
                win.addTitlebarAccessoryViewController(titlebarAccessory)
            }
            pillView.isHidden = true
            toolbarView.isHidden = true
        } else {
            if let win = window, let idx = win.titlebarAccessoryViewControllers.firstIndex(of: titlebarAccessory) {
                win.removeTitlebarAccessoryViewController(at: idx)
            }
            hostBadgeLabel.isHidden = false
            hostBadgeDivider.isHidden = false
            toolbarStack.spacing = 6
            toolbarStack.edgeInsets = NSEdgeInsets(top: 5, left: 10, bottom: 5, right: 10)
            toolbarView.addSubview(toolbarStack)
            toolbarStackConstraints = [
                toolbarStack.leadingAnchor.constraint(equalTo: toolbarView.leadingAnchor),
                toolbarStack.trailingAnchor.constraint(equalTo: toolbarView.trailingAnchor),
                toolbarStack.topAnchor.constraint(equalTo: toolbarView.topAnchor),
                toolbarStack.bottomAnchor.constraint(equalTo: toolbarView.bottomAnchor),
            ]
            NSLayoutConstraint.activate(toolbarStackConstraints)
            clampToolbarOffset()
            if toolbarPinned {
                setToolbarExpanded(true, animated: false)
            } else if toolbarHidden {
                setToolbarExpanded(false, animated: false)
            } else {
                setToolbarExpanded(false, animated: false)
            }
        }
    }

    private func updateTitlebarAccessorySize() {
        guard !isInFullscreen else { return }
        toolbarStack.layoutSubtreeIfNeeded()
        let fit = toolbarStack.fittingSize
        let w = max(280, ceil(fit.width))
        if abs(titlebarContainer.frame.width - w) > 0.5 {
            titlebarContainer.frame.size = NSSize(width: w, height: 28)
        }
    }

    private func clampToolbarOffset() {
        let w = rootView.bounds.width
        guard w > 0 else { return }
        let pillHalf = max(pillView.fittingSize.width, 60) / 2.0
        let maxPill = max(0, w / 2.0 - pillHalf - 8)
        toolbarOffsetX = min(max(toolbarOffsetX, -maxPill), maxPill)
        pillCenterXConstraint?.constant = toolbarOffsetX

        let barHalf = max(toolbarView.fittingSize.width, 200) / 2.0
        let maxBar = max(0, w / 2.0 - barHalf - 8)
        toolbarCenterXConstraint?.constant = min(max(toolbarOffsetX, -maxBar), maxBar)
    }

    private func handleTopEdgeHover(pointInRoot pt: NSPoint) {
        // Only manage collapse of an already-expanded fullscreen HUD toolbar.
        // Expansion from the collapsed handle is strictly driven by clicking or
        // dwelling (0.25s) directly on `pillView` with no mouse button held.
        guard isInFullscreen, !toolbarPinned, !relativeMouse else { return }
        guard !toolbarView.isHidden else { return }
        let overToolbar = toolbarView.frame.insetBy(dx: -10, dy: -10).contains(pt)
        if overToolbar || isMenuOpen {
            collapseTimer?.invalidate()
        } else {
            scheduleAutoCollapse(delay: 0.45)
        }
    }

    private func scheduleAutoCollapse(delay: TimeInterval) {
        collapseTimer?.invalidate()
        guard isInFullscreen, !toolbarPinned, !isMenuOpen else { return }
        collapseTimer = Timer.scheduledTimer(withTimeInterval: delay, repeats: false) { [weak self] _ in
            guard let self, self.isInFullscreen, !self.toolbarPinned, !self.isMenuOpen else { return }
            self.setToolbarExpanded(false, animated: true)
        }
    }

    private func setToolbarExpanded(_ expanded: Bool, animated: Bool) {
        DispatchQueue.main.async {
            guard self.isInFullscreen else {
                self.toolbarView.isHidden = true
                self.pillView.isHidden = true
                return
            }
            self.clampToolbarOffset()
            if expanded {
                self.pillView.cancelHover()
                self.toolbarView.isHidden = false
                self.pillView.isHidden = true
            } else {
                self.toolbarView.isHidden = true
                self.pillView.isHidden = self.toolbarHidden
            }
            if animated {
                let target: NSView? = expanded ? self.toolbarView : (self.toolbarHidden ? nil : self.pillView)
                if let target {
                    target.alphaValue = 0.0
                    NSAnimationContext.runAnimationGroup { ctx in
                        ctx.duration = 0.14
                        target.animator().alphaValue = 1.0
                    }
                }
            } else {
                self.toolbarView.alphaValue = 1.0
                self.pillView.alphaValue = 1.0
            }
        }
    }

    @objc private func pillClicked() {
        guard isInFullscreen else { return }
        collapseTimer?.invalidate()
        setToolbarExpanded(true, animated: true)
    }

    func toggleToolbarPin() {
        if !isInFullscreen {
            toolbarPinned.toggle()
            UserDefaults.standard.set(toolbarPinned, forKey: "nya.toolbarPinned")
            return
        }
        // In fullscreen (including when the top handle is completely hidden),
        // Ctrl+Option+Shift+T toggles between pinned-open and collapsed/hidden.
        if !toolbarView.isHidden && toolbarPinned {
            toolbarPinned = false
            UserDefaults.standard.set(false, forKey: "nya.toolbarPinned")
            setToolbarExpanded(false, animated: true)
        } else {
            toolbarPinned = true
            UserDefaults.standard.set(true, forKey: "nya.toolbarPinned")
            collapseTimer?.invalidate()
            setToolbarExpanded(true, animated: true)
        }
    }

    @objc private func menuToggleToolbarHidden() {
        applyToolbarHidden(!toolbarHidden)
        onToolbarHiddenChanged?(toolbarHidden)
    }

    func applyToolbarHidden(_ hidden: Bool) {
        guard toolbarHidden != hidden else { return }
        toolbarHidden = hidden
        if hidden {
            toolbarPinned = false
            UserDefaults.standard.set(false, forKey: "nya.toolbarPinned")
            if isInFullscreen {
                setToolbarExpanded(false, animated: true)
            }
        } else if isInFullscreen && toolbarView.isHidden {
            setToolbarExpanded(false, animated: true)
        }
    }

    // MARK: - State Updates from AppDelegate

    func updateSessionInfo(
        displays: [RemoteDisplayItem],
        virtualDisplayAvailable: Bool,
        micDevice: String
    ) {
        self.displays = displays
        self.virtualDisplayAvailable = virtualDisplayAvailable
        self.micDevice = micDevice
        refreshButtonStates()
        DispatchQueue.main.async { self.refreshCursorScaleIfNeeded() }
    }

    func updateDisplays(_ items: [RemoteDisplayItem]) {
        self.displays = items
        let virtualCount = UInt32(items.filter { $0.isVirtual }.count)
        if virtualCount > 0 {
            self.vdCount = virtualCount
        }
        refreshButtonStates()
        DispatchQueue.main.async { self.refreshCursorScaleIfNeeded() }
    }

    func updateDisplaySetupState(vdCount: UInt32, physicalOff: Bool, blockInput: Bool) {
        self.vdCount = vdCount
        self.physicalOff = physicalOff
        self.blockInput = blockInput
        refreshButtonStates()
    }

    func updateStreamStarted(
        displayId: UInt32,
        width: Int,
        height: Int,
        codec: Int,
        encoderName: String,
        hdr: Bool,
        mode: Int
    ) {
        self.activeDisplayId = displayId
        self.stats.width = width
        self.stats.height = height
        self.stats.encoderName = encoderName
        self.stats.hdr = hdr
        self.stats.codecName = codec == 2 ? "HEVC" : (codec == 3 ? "AV1" : "H.264")
        if mode == 2 { self.isGameMode = true }
        else if mode == 1 { self.isGameMode = false }
        refreshButtonStates()
        DispatchQueue.main.async { self.refreshCursorScaleIfNeeded() }
    }

    func updateTransport(_ via: String, pathLabel: String? = nil, pathShort: String? = nil, relayServer: String? = nil) {
        self.activeTransport = via
        self.stats.transport = via
        if let pl = pathLabel, !pl.isEmpty {
            self.activePathLabel = pl
        } else {
            self.activePathLabel = via.uppercased()
        }
        if let ps = pathShort, !ps.isEmpty {
            self.activePathShort = ps
        } else {
            self.activePathShort = self.activePathLabel
        }
        if let rs = relayServer {
            self.activeRelayServer = rs
        }
        refreshBadges()
    }

    func showNotice(_ text: String, duration: TimeInterval = 6.0) {
        guard !text.isEmpty else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.noticeHideTimer?.invalidate()
            self.reconnectBannerView.layer?.borderColor = NSColor(calibratedRed: 1.0, green: 0.72, blue: 0.25, alpha: 0.65).cgColor
            self.reconnectLabel.textColor = NSColor(calibratedRed: 1.0, green: 0.88, blue: 0.55, alpha: 1.0)
            self.reconnectLabel.stringValue = "⚠ \(text)"
            self.reconnectBannerView.isHidden = false
            self.noticeHideTimer = Timer.scheduledTimer(withTimeInterval: duration, repeats: false) { [weak self] _ in
                self?.reconnectBannerView.isHidden = true
            }
        }
    }

    func updateStats(
        fps: Int,
        bitrateKbps: Int,
        targetKbps: Int,
        encodeMsP50: Double,
        encodeMsP99: Double,
        captureMsP50: Double,
        rttMs: Double,
        lossPct: Double,
        fecPercent: Int,
        bitrateNote: String,
        captureNote: String
    ) {
        stats.fps = fps
        stats.bitrateKbps = bitrateKbps
        stats.targetKbps = targetKbps
        stats.encodeMsP50 = encodeMsP50
        stats.encodeMsP99 = encodeMsP99
        stats.captureMsP50 = captureMsP50
        if rttMs > 0 { stats.rttMs = rttMs }
        stats.lossPct = lossPct
        stats.fecPercent = fecPercent
        stats.bitrateNote = bitrateNote
        stats.captureNote = captureNote
        refreshBadges()
    }

    func updateRtt(rttMs: Double) {
        stats.rttMs = rttMs
        refreshBadges()
    }

    func updateSoundMuted(_ muted: Bool) {
        soundMuted = muted
        refreshButtonStates()
        refreshStatsHud()
    }

    func updateMicEnabled(_ enabled: Bool) {
        micEnabled = enabled
        refreshButtonStates()
    }

    func updateSessionRole(controlling: Bool, controller: String, viewers: [String]) {
        self.controlling = controlling
        DispatchQueue.main.async {
            if controlling {
                self.viewerBannerView.isHidden = true
            } else {
                let who = controller.isEmpty ? "其他设备" : controller
                self.viewerBannerLabel.stringValue = "正在观看 · \(who) 正在操作"
                self.viewerBannerView.isHidden = false
            }
        }
    }

    func updateReconnectBanner(attempt: Int, reason: String) {
        DispatchQueue.main.async {
            if attempt <= 0 {
                if self.noticeHideTimer == nil || !(self.noticeHideTimer?.isValid ?? false) {
                    self.reconnectBannerView.isHidden = true
                }
            } else {
                self.noticeHideTimer?.invalidate()
                self.noticeHideTimer = nil
                self.reconnectBannerView.layer?.borderColor = NSColor(calibratedRed: 0.45, green: 0.75, blue: 1.0, alpha: 0.5).cgColor
                self.reconnectLabel.textColor = .white
                let note = reason.isEmpty ? "" : "（\(reason)）"
                self.reconnectLabel.stringValue = "正在重连（第 \(attempt) 次）\(note)…"
                self.reconnectBannerView.isHidden = false
            }
        }
    }

    func updateFileProgress(
        transferId: UInt64,
        direction: String,
        name: String,
        done: UInt64,
        total: UInt64,
        finished: Bool,
        ok: Bool
    ) {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.transferHideTimer?.invalidate()
            self.activeTransferId = transferId
            self.transferHudView.isHidden = false
            let verb = direction == "send" ? "发送" : "接收"
            let pct = total > 0 ? min(100.0, Double(done) * 100.0 / Double(total)) : (finished ? 100.0 : 0.0)
            self.transferProgressBar.doubleValue = pct
            if finished {
                self.transferTitleLabel.stringValue = ok ? "已\(verb)：\(name)" : "\(verb)中断：\(name)"
                self.transferCancelBtn.isHidden = true
                self.transferDetailLabel.stringValue = Self.formatByteSize(done)
                self.transferHideTimer = Timer.scheduledTimer(withTimeInterval: 2.5, repeats: false) { [weak self] _ in
                    self?.transferHudView.isHidden = true
                }
            } else {
                self.transferTitleLabel.stringValue = "正在\(verb)：\(name)"
                self.transferCancelBtn.isHidden = false
                self.transferDetailLabel.stringValue = String(
                    format: "%@ / %@ (%.0f%%)",
                    Self.formatByteSize(done),
                    Self.formatByteSize(total),
                    pct
                )
            }
        }
    }

    private static func formatByteSize(_ bytes: UInt64) -> String {
        if bytes < 1024 { return "\(bytes) B" }
        let kb = Double(bytes) / 1024.0
        if kb < 1024.0 { return String(format: "%.1f KB", kb) }
        let mb = kb / 1024.0
        if mb < 1024.0 { return String(format: "%.1f MB", mb) }
        return String(format: "%.2f GB", mb / 1024.0)
    }

    private func refreshBadges() {
        DispatchQueue.main.async {
            let rttStr = self.stats.rttMs > 0 ? String(format: "%.0fms", self.stats.rttMs) : "--ms"
            let path = self.activePathShort.isEmpty ? self.activeTransport.uppercased() : self.activePathShort
            self.hostBadgeLabel.stringValue = "\(self.hostTitle) · \(path) · \(rttStr)"
            self.pillView.title = "▾ \(self.hostTitle)"
            if let win = self.window {
                win.title = self.slot == 0
                    ? "\(self.hostTitle) · \(path) · \(rttStr)"
                    : "\(self.hostTitle) [显示器 \(self.slot + 1)] · \(path) · \(rttStr)"
            }
            if self.isInFullscreen {
                self.clampToolbarOffset()
            }
        }
        refreshStatsHud()
    }

    private func refreshStatsHud() {
        guard statsVisible else { return }
        DispatchQueue.main.async {
            let res = self.stats.width > 0 ? "\(self.stats.width)×\(self.stats.height)" : "--"
            let dyn = self.stats.hdr ? "HDR10" : "SDR"
            let enc = self.stats.encoderName.isEmpty ? self.stats.codecName : "\(self.stats.codecName) (\(self.stats.encoderName))"
            let mbps = Double(self.stats.bitrateKbps) / 1000.0
            let tgt = Double(self.stats.targetKbps) / 1000.0
            let rateStr = self.stats.targetKbps > 0
                ? String(format: "%.1f / %.1f Mbps", mbps, tgt)
                : String(format: "%.1f Mbps", mbps)
            let fecStr = self.stats.fecPercent > 0 ? " · FEC \(self.stats.fecPercent)%" : ""
            let encP99 = self.stats.encodeMsP99 > 0 ? String(format: " (p99 %.1f)", self.stats.encodeMsP99) : ""
            let soundStr = self.soundMuted ? "静音" : "正常"
            let micStr = self.micEnabled ? " · 麦克风开" : ""
            var lines = [
                "\(res) \(dyn) · \(enc)",
                String(format: "%d fps · %@", self.stats.fps, rateStr),
                "连接：\(self.activePathLabel)",
                String(format: "RTT %.0f ms · 丢包 %.1f%% · %@%@", self.stats.rttMs, self.stats.lossPct, self.activeTransport.uppercased(), fecStr),
                String(format: "采集 %.1f ms · 编码 %.1f ms%@", self.stats.captureMsP50, self.stats.encodeMsP50, encP99),
                "声音：\(soundStr)\(micStr) · 模式：\(self.isGameMode ? "游戏" : "办公")",
            ]
            if !self.stats.bitrateNote.isEmpty {
                lines.append("码率调节：\(self.stats.bitrateNote)")
            }
            if !self.stats.captureNote.isEmpty {
                lines.append("⚠ \(self.stats.captureNote)")
            }
            self.statsHudLabel.stringValue = lines.joined(separator: "\n")
        }
    }

    private func refreshButtonStates() {
        DispatchQueue.main.async {
            self.soundBtn.title = self.soundMuted ? "静音" : "声音"
            self.soundBtn.contentTintColor = self.soundMuted
                ? NSColor(calibratedRed: 1.0, green: 0.65, blue: 0.35, alpha: 1.0)
                : nil

            let hasMic = !self.micDevice.isEmpty
            self.micBtn.isEnabled = hasMic
            self.micBtn.title = self.micEnabled ? "麦克风(开)" : "麦克风"
            self.micBtn.contentTintColor = self.micEnabled
                ? NSColor(calibratedRed: 0.35, green: 0.88, blue: 0.55, alpha: 1.0)
                : nil
            self.micBtn.toolTip = hasMic
                ? "将本机麦克风传入被控端（\(self.micDevice)）"
                : "被控端未安装虚拟音频线（VB-Cable），无法回传麦克风"

            let modeLabel = self.isGameMode ? "游戏" : "办公"
            self.pictureMenuBtn.title = "\(modeLabel) ▾"

            let privActive = self.physicalOff && self.blockInput && self.vdCount > 0
            self.displayMenuBtn.title = privActive ? "隐私屏 ▾" : "显示器 ▾"
            self.displayMenuBtn.contentTintColor = privActive
                ? NSColor(calibratedRed: 0.55, green: 0.78, blue: 1.0, alpha: 1.0)
                : nil
            if self.isInFullscreen {
                self.clampToolbarOffset()
            } else {
                self.updateTitlebarAccessorySize()
            }
        }
    }

    // MARK: - Cursor

    /// Premultiply straight-alpha RGBA (`nya.v1.CursorShape`) for AppKit/CoreGraphics
    /// hardware cursors so semi-transparent anti-aliased edges and `alpha == 0` pixels
    /// never overflow or produce white halos on Retina / Display P3 panels.
    private static func premultiplyRgba(_ rgba: Data, pixelCount: Int) -> Data {
        let byteCount = pixelCount * 4
        var out = Data(count: byteCount)
        rgba.withUnsafeBytes { srcRaw in
            out.withUnsafeMutableBytes { dstRaw in
                guard let src = srcRaw.baseAddress?.assumingMemoryBound(to: UInt8.self),
                      let dst = dstRaw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
                for i in stride(from: 0, to: byteCount, by: 4) {
                    let a = Int(src[i + 3])
                    if a == 0 {
                        dst[i] = 0
                        dst[i + 1] = 0
                        dst[i + 2] = 0
                        dst[i + 3] = 0
                    } else if a == 255 {
                        dst[i] = src[i]
                        dst[i + 1] = src[i + 1]
                        dst[i + 2] = src[i + 2]
                        dst[i + 3] = 255
                    } else {
                        dst[i] = UInt8((Int(src[i]) * a + 127) / 255)
                        dst[i + 1] = UInt8((Int(src[i + 1]) * a + 127) / 255)
                        dst[i + 2] = UInt8((Int(src[i + 2]) * a + 127) / 255)
                        dst[i + 3] = UInt8(a)
                    }
                }
            }
        }
        return out
    }

    private func currentBackingScaleFactor() -> CGFloat {
        max(1.0, window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2.0)
    }

    /// Remote physical cursor pixel -> local window logical point ratio.
    /// Windows DXGI `GetFramePointerShape` returns cursor bitmaps in the physical
    /// display's native pixel coordinate space (`RemoteDisplayItem.width`, e.g. 64x64
    /// on a 3840x2160 200%-DPI monitor), whereas `NSCursor` expects logical points.
    private func currentVideoToPointScale() -> CGFloat {
        let backing = currentBackingScaleFactor()
        let rect = videoView.videoRectInBounds()
        let nativeW = displays.first(where: { $0.id == activeDisplayId })?.width
            ?? displays.first(where: { $0.primary })?.width
            ?? 0
        let remoteW = nativeW > 0 ? nativeW : max(stats.width, videoView.videoWidth)
        guard rect.width > 32, remoteW > 0 else {
            return 1.0 / backing
        }
        return min(1.0, max(0.2, rect.width / CGFloat(remoteW)))
    }

    private func currentCursorScaleKey() -> Int {
        let v = Int((currentVideoToPointScale() * 500.0).rounded())
        let b = Int((currentBackingScaleFactor() * 10.0).rounded())
        return v * 100 + b
    }

    private func buildNSCursor(from raw: RawCursorShape) -> NSCursor? {
        guard let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: raw.width,
            pixelsHigh: raw.height,
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: raw.width * 4,
            bitsPerPixel: 32
        ), let dst = rep.bitmapData else { return nil }
        raw.premulRgba.copyBytes(to: dst, count: raw.width * raw.height * 4)
        let finalRep = rep.retagging(with: .sRGB) ?? rep

        let videoScale = currentVideoToPointScale()
        let backingCap = 1.0 / currentBackingScaleFactor()
        var scale = min(videoScale, backingCap)
        let maxDim = max(raw.width, raw.height)
        if maxDim >= 24 && CGFloat(maxDim) * scale < 24.0 {
            scale = min(videoScale, 24.0 / CGFloat(maxDim))
        }
        scale = max(0.2, min(1.0, scale))

        let logicalW = max(1.0, (CGFloat(raw.width) * scale).rounded())
        let logicalH = max(1.0, (CGFloat(raw.height) * scale).rounded())
        let img = NSImage(size: NSSize(width: logicalW, height: logicalH))
        img.addRepresentation(finalRep)

        let scaleX = logicalW / CGFloat(raw.width)
        let scaleY = logicalH / CGFloat(raw.height)
        let clampedHotX = CGFloat(max(0, min(raw.width - 1, raw.hotX))) * scaleX
        let clampedHotY = CGFloat(max(0, min(raw.height - 1, raw.hotY))) * scaleY
        let hot = NSPoint(
            x: max(0.0, min(logicalW - 0.01, clampedHotX)),
            y: max(0.0, min(logicalH - 0.01, clampedHotY))
        )
        return NSCursor(image: img, hotSpot: hot)
    }

    private func setLocalCursorHidden(_ shouldHide: Bool) {
        if shouldHide && !localCursorHidden {
            NSCursor.hide()
            localCursorHidden = true
        } else if !shouldHide && localCursorHidden {
            NSCursor.unhide()
            localCursorHidden = false
        }
    }

    private func isPointOverHudChrome(_ ptInRoot: NSPoint) -> Bool {
        let overlays: [NSView] = [pillView, toolbarView, viewerBannerView, transferHudView]
        for v in overlays where !v.isHidden && v.alphaValue > 0.01 {
            if v.frame.insetBy(dx: -2, dy: -2).contains(ptInRoot) {
                return true
            }
        }
        return false
    }

    private func isMouseInsideRemoteContent() -> Bool {
        guard let win = window, win.isVisible else { return false }
        let ptInWin = win.mouseLocationOutsideOfEventStream
        let ptInRoot = rootView.convert(ptInWin, from: nil)
        return rootView.bounds.contains(ptInRoot) && !isPointOverHudChrome(ptInRoot)
    }

    /// Reconcile macOS cursor visibility and shape with current focus, pointer position,
    /// menu/HUD state, relative mouse lock, and remote host cursor state.
    private func syncLocalCursor() {
        guard let win = window, win.isVisible, win.isKeyWindow, NSApp.isActive else {
            setLocalCursorHidden(false)
            return
        }
        if relativeMouse {
            setLocalCursorHidden(true)
            return
        }
        if isMenuOpen || !isMouseInsideRemoteContent() {
            setLocalCursorHidden(false)
            NSCursor.arrow.set()
            return
        }
        if !currentCursorVisible {
            setLocalCursorHidden(true)
        } else {
            setLocalCursorHidden(false)
            if let cur = cursorCache[currentCursorShapeId] {
                cur.set()
            } else {
                NSCursor.arrow.set()
            }
        }
    }

    private func removeAppActivationObservers() {
        if let obs = appDidResignActiveObserver {
            NotificationCenter.default.removeObserver(obs)
            appDidResignActiveObserver = nil
        }
        if let obs = appDidBecomeActiveObserver {
            NotificationCenter.default.removeObserver(obs)
            appDidBecomeActiveObserver = nil
        }
    }

    /// Unconditionally restore system cursor visibility, mouse association, and arrow shape.
    /// Safe and idempotent across focus loss, app deactivation, session disconnect, and window close.
    func releaseCursorAndMouseCapture() {
        pillView.cancelDragIfNeeded()
        if relativeMouse {
            CGAssociateMouseAndMouseCursorPosition(1)
            relativeMouse = false
        }
        setLocalCursorHidden(false)
        NSCursor.arrow.set()
    }

    private func refreshCursorScaleIfNeeded() {
        let key = currentCursorScaleKey()
        guard key != lastCursorScaleKey else { return }
        lastCursorScaleKey = key
        guard !rawCursorShapes.isEmpty else { return }
        cursorCache.removeAll(keepingCapacity: true)
        for (id, raw) in rawCursorShapes {
            if let cur = buildNSCursor(from: raw) {
                cursorCache[id] = cur
            }
        }
        syncLocalCursor()
    }

    func updateCursorShape(id: UInt32, width: Int, height: Int, hotX: Int, hotY: Int, rgba: Data) {
        let pixelCount = width * height
        guard width > 0, height > 0, rgba.count >= pixelCount * 4 else { return }
        let premul = Self.premultiplyRgba(rgba, pixelCount: pixelCount)
        let raw = RawCursorShape(width: width, height: height, hotX: hotX, hotY: hotY, premulRgba: premul)
        DispatchQueue.main.async {
            if self.rawCursorShapes.count >= 256 && self.rawCursorShapes[id] == nil {
                self.rawCursorShapes.removeAll(keepingCapacity: true)
                self.cursorCache.removeAll(keepingCapacity: true)
            }
            self.rawCursorShapes[id] = raw
            self.lastCursorScaleKey = self.currentCursorScaleKey()
            if let cur = self.buildNSCursor(from: raw) {
                self.cursorCache[id] = cur
                if id == self.currentCursorShapeId {
                    self.syncLocalCursor()
                }
            }
        }
    }

    func updateCursorState(shapeId: UInt32, visible: Bool) {
        DispatchQueue.main.async {
            self.currentCursorShapeId = shapeId
            self.currentCursorVisible = visible
            self.syncLocalCursor()
        }
    }

    func updateCaretState(visible: Bool, x: UInt32, y: UInt32, width: UInt32, height: UInt32) {
        DispatchQueue.main.async {
            self.rootView.remoteCaret = RemoteInputContainerView.RemoteCaret(
                visible: visible,
                x: x,
                y: y,
                width: width,
                height: height
            )
        }
    }

    // MARK: - Menus (Windows Parity)

    private func popupMenu(_ menu: NSMenu, below button: NSButton) {
        menu.delegate = self
        isMenuOpen = true
        collapseTimer?.invalidate()
        syncLocalCursor()
        let pt = NSPoint(x: 0, y: button.bounds.height + 4)
        menu.popUp(positioning: nil, at: pt, in: button)
    }

    func menuDidClose(_ menu: NSMenu) {
        isMenuOpen = false
        syncLocalCursor()
        if !toolbarPinned {
            scheduleAutoCollapse(delay: 1.0)
        }
    }

    @objc private func showDisplayMenu() {
        let menu = NSMenu(title: "显示器")

        if displays.isEmpty {
            let item = NSMenuItem(title: "主显示器", action: nil, keyEquivalent: "")
            item.isEnabled = false
            menu.addItem(item)
        } else {
            for (idx, d) in displays.enumerated() {
                var tags: [String] = []
                tags.append(d.isVirtual ? "虚拟" : "物理")
                if d.primary { tags.append("主") }
                if d.hdr { tags.append("HDR") }
                let label = "屏幕 \(idx + 1) · \(tags.joined(separator: "·"))  \(d.width)×\(d.height)"
                let item = NSMenuItem(title: label, action: #selector(menuSwitchDisplay(_:)), keyEquivalent: "")
                item.target = self
                item.tag = Int(d.id)
                if d.id == activeDisplayId || (activeDisplayId == 0 && d.primary) {
                    item.state = .on
                }
                menu.addItem(item)
            }

            if displays.count > 1 {
                let openWinItem = NSMenuItem(title: "在新窗口打开…", action: nil, keyEquivalent: "")
                let sub = NSMenu(title: "在新窗口打开")
                for (idx, d) in displays.enumerated() {
                    let kind = d.isVirtual ? "虚拟" : "物理"
                    let mi = NSMenuItem(
                        title: "屏幕 \(idx + 1) · \(kind)  \(d.width)×\(d.height)",
                        action: #selector(menuOpenDisplayInNewWindow(_:)),
                        keyEquivalent: ""
                    )
                    mi.target = self
                    mi.tag = Int(d.id)
                    sub.addItem(mi)
                }
                openWinItem.submenu = sub
                menu.addItem(openWinItem)
            }
        }

        menu.addItem(.separator())

        if virtualDisplayAvailable {
            let addVd = NSMenuItem(
                title: "＋ 新建虚拟屏，在新窗口显示",
                action: #selector(menuCreateVirtualWindow),
                keyEquivalent: ""
            )
            addVd.target = self
            addVd.isEnabled = vdCount < 4
            menu.addItem(addVd)

            let vdCountItem = NSMenuItem(title: "虚拟显示器数量（当前：\(vdCount == 0 ? "不用" : "\(vdCount) 个")）", action: nil, keyEquivalent: "")
            let vdSub = NSMenu(title: "虚拟显示器数量")
            for n in 0...4 {
                let title = n == 0 ? "不使用虚拟屏" : "\(n) 个虚拟屏"
                let mi = NSMenuItem(title: title, action: #selector(menuSetVdCount(_:)), keyEquivalent: "")
                mi.target = self
                mi.tag = n
                if UInt32(n) == vdCount { mi.state = .on }
                vdSub.addItem(mi)
            }
            vdCountItem.submenu = vdSub
            menu.addItem(vdCountItem)

            let physOffItem = NSMenuItem(
                title: "关闭被控端物理显示器（黑屏）",
                action: #selector(menuTogglePhysicalOff),
                keyEquivalent: ""
            )
            physOffItem.target = self
            physOffItem.state = physicalOff ? .on : .off
            physOffItem.isEnabled = vdCount > 0
            menu.addItem(physOffItem)

            let blockItem = NSMenuItem(
                title: "屏蔽被控端本地键盘鼠标",
                action: #selector(menuToggleBlockInput),
                keyEquivalent: ""
            )
            blockItem.target = self
            blockItem.state = blockInput ? .on : .off
            menu.addItem(blockItem)

            menu.addItem(.separator())

            let privacyItem = NSMenuItem(
                title: "一键隐私屏（虚拟屏 + 黑屏 + 禁键鼠）",
                action: #selector(menuEnablePrivacyScreen),
                keyEquivalent: ""
            )
            privacyItem.target = self
            menu.addItem(privacyItem)

            let restoreItem = NSMenuItem(
                title: "恢复被控端原样",
                action: #selector(menuRestoreDisplays),
                keyEquivalent: ""
            )
            restoreItem.target = self
            restoreItem.isEnabled = (vdCount > 0 || physicalOff || blockInput)
            menu.addItem(restoreItem)
        } else {
            let hint = NSMenuItem(title: "被控端未安装虚拟显示器驱动", action: nil, keyEquivalent: "")
            hint.isEnabled = false
            menu.addItem(hint)
        }

        popupMenu(menu, below: displayMenuBtn)
    }

    @objc private func showPictureMenu() {
        let menu = NSMenu(title: "画面与网络")

        let officeItem = NSMenuItem(title: "办公 · 清晰", action: #selector(menuSetOfficeMode), keyEquivalent: "")
        officeItem.target = self
        officeItem.state = isGameMode ? .off : .on
        menu.addItem(officeItem)

        let gameItem = NSMenuItem(title: "游戏 · 流畅", action: #selector(menuSetGameMode), keyEquivalent: "")
        gameItem.target = self
        gameItem.state = isGameMode ? .on : .off
        menu.addItem(gameItem)

        menu.addItem(.separator())

        let policyHeader = NSMenuItem(title: "网络变差时", action: nil, keyEquivalent: "")
        policyHeader.isEnabled = false
        menu.addItem(policyHeader)

        let policies: [(String, String)] = [
            ("auto", "自动（办公保清晰 / 游戏保流畅）"),
            ("quality", "清晰优先"),
            ("balanced", "均衡"),
            ("smooth", "流畅优先"),
            ("fixed", "固定码率"),
        ]
        for (key, label) in policies {
            let mi = NSMenuItem(title: label, action: #selector(menuSetBitratePolicy(_:)), keyEquivalent: "")
            mi.target = self
            mi.representedObject = key
            mi.state = (bitratePolicy == key) ? .on : .off
            menu.addItem(mi)
        }

        if stats.bitrateKbps > 0 || stats.targetKbps > 0 {
            let cur = Double(stats.bitrateKbps) / 1000.0
            let tgt = Double(stats.targetKbps) / 1000.0
            let rateText = stats.targetKbps > 0
                ? String(format: "当前 %.1f / 目标 %.1f Mbps", cur, tgt)
                : String(format: "当前 %.1f Mbps", cur)
            let rateItem = NSMenuItem(title: rateText, action: nil, keyEquivalent: "")
            rateItem.isEnabled = false
            menu.addItem(rateItem)
        }

        menu.addItem(.separator())

        let transportHeader = NSMenuItem(title: "连接方式（当前：\(activeTransport.uppercased())）", action: nil, keyEquivalent: "")
        transportHeader.isEnabled = false
        menu.addItem(transportHeader)

        let transports: [(String, String)] = [
            ("auto", "自动（UDP 优先，不通回退 TCP）"),
            ("udp", "仅 UDP（低延迟）"),
            ("tcp", "仅 TCP（防 UDP 限速/丢包）"),
        ]
        for (key, label) in transports {
            let mi = NSMenuItem(title: label, action: #selector(menuSetTransport(_:)), keyEquivalent: "")
            mi.target = self
            mi.representedObject = key
            mi.state = (transportPref == key) ? .on : .off
            menu.addItem(mi)
        }

        menu.addItem(.separator())

        let routeHeader = NSMenuItem(title: "寻址路径（当前：\(activePathShort)）", action: nil, keyEquivalent: "")
        routeHeader.isEnabled = false
        menu.addItem(routeHeader)

        let hasRelays = !availableRelays.isEmpty
        let routeModes: [(String, String, Bool)] = [
            ("auto", "自动（直连 → P2P → 中继）", true),
            ("direct", "仅直连 IP", true),
            ("p2p", "P2P 打洞（不通退回中继）", hasRelays),
            ("relay", "强制中继", hasRelays),
        ]
        for (key, label, enabled) in routeModes {
            let mi = NSMenuItem(title: label, action: #selector(menuSetRouteMode(_:)), keyEquivalent: "")
            mi.target = self
            mi.representedObject = key
            mi.state = (routeModePref == key) ? .on : .off
            mi.isEnabled = enabled
            menu.addItem(mi)
        }

        if hasRelays {
            let relaySub = NSMenu(title: "中继服务器")
            let autoRelay = NSMenuItem(title: "自动（延迟最低）", action: #selector(menuSetPreferredRelay(_:)), keyEquivalent: "")
            autoRelay.target = self
            autoRelay.representedObject = ""
            autoRelay.state = preferredRelay.isEmpty ? .on : .off
            relaySub.addItem(autoRelay)
            relaySub.addItem(.separator())
            for r in availableRelays {
                let isCurrent = !activeRelayServer.isEmpty && (activeRelayServer.caseInsensitiveCompare(r) == .orderedSame || activeRelayServer.caseInsensitiveCompare("\(r):47101") == .orderedSame)
                let title = isCurrent ? "\(r)（当前）" : r
                let mi = NSMenuItem(title: title, action: #selector(menuSetPreferredRelay(_:)), keyEquivalent: "")
                mi.target = self
                mi.representedObject = r
                mi.state = (preferredRelay.caseInsensitiveCompare(r) == .orderedSame) ? .on : .off
                relaySub.addItem(mi)
            }
            let relayRoot = NSMenuItem(
                title: preferredRelay.isEmpty ? "中继服务器：自动" : "中继服务器：\(preferredRelay)",
                action: nil,
                keyEquivalent: ""
            )
            relayRoot.submenu = relaySub
            menu.addItem(relayRoot)
        }

        popupMenu(menu, below: pictureMenuBtn)
    }

    @objc private func showInputMenu() {
        let menu = NSMenu(title: "键鼠控制")

        let grabItem = NSMenuItem(
            title: "捕获系统快捷键（Cmd+Tab 等）  ⌃⌥⇧Q",
            action: #selector(toggleKeyboardGrab),
            keyEquivalent: ""
        )
        grabItem.target = self
        grabItem.state = keyboardGrabbed ? .on : .off
        menu.addItem(grabItem)

        let relItem = NSMenuItem(
            title: "锁定鼠标（相对模式）  ⌃⌥⇧R",
            action: #selector(toggleRelativeMouse),
            keyEquivalent: ""
        )
        relItem.target = self
        relItem.state = relativeMouse ? .on : .off
        menu.addItem(relItem)

        let swapItem = NSMenuItem(
            title: "互换 Command 与 Ctrl",
            action: #selector(toggleSwapCmdCtrl),
            keyEquivalent: ""
        )
        swapItem.target = self
        swapItem.state = swapCmdCtrl ? .on : .off
        menu.addItem(swapItem)

        let scrollItem = NSMenuItem(
            title: "反转滚轮方向",
            action: #selector(toggleInvertScroll),
            keyEquivalent: ""
        )
        scrollItem.target = self
        scrollItem.state = invertScroll ? .on : .off
        menu.addItem(scrollItem)

        let imeItem = NSMenuItem(
            title: "本机输入法直传（Mac IME）",
            action: #selector(toggleLocalIme),
            keyEquivalent: ""
        )
        imeItem.target = self
        imeItem.state = localImeEnabled ? .on : .off
        menu.addItem(imeItem)

        menu.addItem(.separator())

        let sasItem = NSMenuItem(
            title: "发送 Ctrl+Alt+Del  ⌃⌥⇧D",
            action: #selector(sendSas),
            keyEquivalent: ""
        )
        sasItem.target = self
        menu.addItem(sasItem)

        popupMenu(menu, below: inputMenuBtn)
    }

    @objc private func showMoreMenu() {
        let menu = NSMenu(title: "更多")

        let homeItem = NSMenuItem(title: "打开主界面  ⌃⌥⇧H", action: #selector(showLauncherClicked), keyEquivalent: "")
        homeItem.target = self
        menu.addItem(homeItem)

        if let peers = peerSessionsProvider?(), peers.count >= 2 {
            let switchItem = NSMenuItem(title: "切换远程设备（\(peers.count) 台）", action: nil, keyEquivalent: "")
            let switchSub = NSMenu(title: "切换远程设备")
            for p in peers {
                let pi = NSMenuItem(title: p.title, action: #selector(focusPeerSessionClicked(_:)), keyEquivalent: "")
                pi.target = self
                pi.representedObject = p.id
                pi.state = p.isCurrent ? .on : .off
                switchSub.addItem(pi)
            }
            switchItem.submenu = switchSub
            menu.addItem(switchItem)
        }

        let tabbedCount = window?.tabbedWindows?.count ?? 0
        if tabbedCount > 1 {
            let detachTab = NSMenuItem(title: "将当前标签页移出为独立窗口", action: #selector(moveTabToNewWindowClicked), keyEquivalent: "")
            detachTab.target = self
            menu.addItem(detachTab)
        }
        if let peers = peerSessionsProvider?(), peers.count >= 2 || (window != nil && NSApp.windows.filter({ $0.isVisible && $0.tabbingIdentifier == Self.sessionTabbingIdentifier }).count >= 2) {
            let mergeTabs = NSMenuItem(title: "合并所有远程窗口为标签页", action: #selector(mergeAllTabsClicked), keyEquivalent: "")
            mergeTabs.target = self
            menu.addItem(mergeTabs)
        }

        menu.addItem(.separator())

        let sendFileItem = NSMenuItem(title: "发送文件…", action: #selector(pickAndSendFiles), keyEquivalent: "")
        sendFileItem.target = self
        menu.addItem(sendFileItem)

        let shareItem = NSMenuItem(
            title: sharedFolders.isEmpty ? "共享文件夹…" : "共享文件夹（\(sharedFolders.count) 个）",
            action: nil,
            keyEquivalent: ""
        )
        let shareSub = NSMenu(title: "共享文件夹")
        if !folderMountNote.isEmpty {
            let statusItem = NSMenuItem(title: folderMountNote, action: nil, keyEquivalent: "")
            statusItem.isEnabled = false
            shareSub.addItem(statusItem)
            shareSub.addItem(.separator())
        }
        for (idx, f) in sharedFolders.enumerated() {
            let name = f["name"] as? String ?? "folder"
            let ro = f["read_only"] as? Bool ?? false
            let mi = NSMenuItem(
                title: "移除：\(name)\(ro ? "（只读）" : "")",
                action: #selector(removeSharedFolder(_:)),
                keyEquivalent: ""
            )
            mi.target = self
            mi.tag = idx
            shareSub.addItem(mi)
        }
        if !sharedFolders.isEmpty {
            shareSub.addItem(.separator())
        }
        let addRw = NSMenuItem(title: "＋ 共享本机文件夹（读写）…", action: #selector(addSharedFolderRW), keyEquivalent: "")
        addRw.target = self
        shareSub.addItem(addRw)
        let addRo = NSMenuItem(title: "＋ 共享本机文件夹（只读）…", action: #selector(addSharedFolderRO), keyEquivalent: "")
        addRo.target = self
        shareSub.addItem(addRo)
        if !sharedFolders.isEmpty {
            let clearAll = NSMenuItem(title: "取消全部共享", action: #selector(clearSharedFolders), keyEquivalent: "")
            clearAll.target = self
            shareSub.addItem(clearAll)
        }
        shareItem.submenu = shareSub
        menu.addItem(shareItem)

        let statsItem = NSMenuItem(
            title: "统计信息面板  ⌃⌥⇧S",
            action: #selector(toggleStatsPanel),
            keyEquivalent: ""
        )
        statsItem.target = self
        statsItem.state = statsVisible ? .on : .off
        menu.addItem(statsItem)

        let pinItem = NSMenuItem(
            title: "全屏固定顶部工具条  ⌃⌥⇧T",
            action: #selector(menuTogglePin),
            keyEquivalent: ""
        )
        pinItem.target = self
        pinItem.state = toolbarPinned ? .on : .off
        menu.addItem(pinItem)

        let hideHandleItem = NSMenuItem(
            title: "全屏隐藏顶部把手（用 ⌃⌥⇧T 呼出）",
            action: #selector(menuToggleToolbarHidden),
            keyEquivalent: ""
        )
        hideHandleItem.target = self
        hideHandleItem.state = toolbarHidden ? .on : .off
        menu.addItem(hideHandleItem)

        let fsItem = NSMenuItem(title: "切换全屏  ⌃⌥⇧F", action: #selector(toggleFullscreen), keyEquivalent: "")
        fsItem.target = self
        menu.addItem(fsItem)

        popupMenu(menu, below: moreMenuBtn)
    }

    // MARK: - Actions

    func currentBackingPixelSize() -> (UInt32, UInt32) {
        let sz = videoView.convertToBacking(videoView.bounds.size)
        let w = max(640, UInt32(max(0, sz.width)) & ~7)
        let h = max(480, UInt32(max(0, sz.height)) & ~1)
        return (w, h)
    }

    @objc private func menuSwitchDisplay(_ sender: NSMenuItem) {
        let id = UInt32(sender.tag)
        activeDisplayId = id
        session.switchDisplay(slot: slot, displayId: id)
        if slot == 0 {
            onPrimaryDisplaySwitched?(id)
        }
    }

    @objc private func menuOpenDisplayInNewWindow(_ sender: NSMenuItem) {
        onOpenNewWindow?(UInt32(sender.tag))
    }

    @objc private func menuCreateVirtualWindow() {
        onCreateVirtualAndOpenWindow?()
    }

    @objc private func menuSetVdCount(_ sender: NSMenuItem) {
        let count = UInt32(max(0, min(4, sender.tag)))
        let physOff = count > 0 ? physicalOff : false
        let (w, h) = currentBackingPixelSize()
        onDisplaySetupChanged?(count, physOff, blockInput, w, h)
    }

    @objc private func menuTogglePhysicalOff() {
        let next = !physicalOff
        let (w, h) = currentBackingPixelSize()
        onDisplaySetupChanged?(vdCount, next, blockInput, w, h)
    }

    @objc private func menuToggleBlockInput() {
        let next = !blockInput
        let (w, h) = currentBackingPixelSize()
        onDisplaySetupChanged?(vdCount, physicalOff, next, w, h)
    }

    @objc private func menuEnablePrivacyScreen() {
        let count = max(1, vdCount)
        let (w, h) = currentBackingPixelSize()
        onDisplaySetupChanged?(count, true, true, w, h)
    }

    @objc private func menuRestoreDisplays() {
        onDisplaySetupChanged?(0, false, false, 0, 0)
    }

    @objc private func menuSetOfficeMode() {
        isGameMode = false
        session.setMode("office")
        onModeChanged?("office")
        refreshButtonStates()
    }

    @objc private func menuSetGameMode() {
        isGameMode = true
        session.setMode("game")
        onModeChanged?("game")
        refreshButtonStates()
    }

    @objc private func toggleMode() {
        isGameMode.toggle()
        let next = isGameMode ? "game" : "office"
        session.setMode(next)
        onModeChanged?(next)
        refreshButtonStates()
    }

    @objc private func menuSetBitratePolicy(_ sender: NSMenuItem) {
        guard let policy = sender.representedObject as? String else { return }
        bitratePolicy = policy
        session.setBitratePolicy(policy)
        onBitratePolicyChanged?(policy)
    }

    @objc private func menuSetTransport(_ sender: NSMenuItem) {
        guard let pref = sender.representedObject as? String else { return }
        transportPref = pref
        onTransportChanged?(pref)
    }

    @objc private func menuSetRouteMode(_ sender: NSMenuItem) {
        guard let mode = sender.representedObject as? String else { return }
        routeModePref = mode
        onRouteChanged?(mode, preferredRelay)
    }

    @objc private func menuSetPreferredRelay(_ sender: NSMenuItem) {
        guard let relay = sender.representedObject as? String else { return }
        preferredRelay = relay
        if !relay.isEmpty && routeModePref == "direct" {
            routeModePref = "relay"
        }
        onRouteChanged?(routeModePref, preferredRelay)
    }

    @objc private func toggleSoundMute() {
        soundMuted.toggle()
        onSoundMuteToggle?(soundMuted)
        refreshButtonStates()
    }

    @objc private func toggleMic() {
        guard !micDevice.isEmpty else { return }
        micEnabled.toggle()
        onMicToggle?(micEnabled)
        refreshButtonStates()
    }

    func applyKeyboardGrab(_ enabled: Bool, promptIfDenied: Bool) {
        if enabled {
            guard !keyboardGrabbed || !keyboardGrabber.isActive else { return }
            if let win = window {
                keyboardGrabbed = keyboardGrabber.start(
                    window: win,
                    promptIfDenied: promptIfDenied,
                    onHotkey: { [weak self] code in self?.handleSessionHotkey(code) ?? false },
                    onKey: { [weak self] code, down in
                        guard let self, self.controlling else { return }
                        if let sc = KeyMap.macToScancode(code, swapCmdCtrl: self.swapCmdCtrl) {
                            self.session.sendKey(scancode: sc.code, extended: sc.extended, down: down)
                        }
                    }
                )
            }
        } else {
            let wasActive = keyboardGrabbed || keyboardGrabber.isActive
            keyboardGrabber.stop()
            keyboardGrabbed = false
            if wasActive {
                session.sendReleaseAll()
            }
        }
    }

    func applyLocalIme(_ enabled: Bool) {
        guard localImeEnabled != enabled else { return }
        localImeEnabled = enabled
        rootView.localImeEnabled = enabled
        if !enabled {
            rootView.resetImeSessionState()
        }
    }

    @objc private func toggleKeyboardGrab() {
        let wasGrabbed = keyboardGrabbed
        applyKeyboardGrab(!wasGrabbed, promptIfDenied: true)
        if keyboardGrabbed != wasGrabbed {
            onKeyboardGrabChanged?(keyboardGrabbed)
        }
    }

    @objc private func toggleRelativeMouse() {
        relativeMouse.toggle()
        CGAssociateMouseAndMouseCursorPosition(boolean_t(relativeMouse ? 0 : 1))
        syncLocalCursor()
    }

    @objc private func toggleSwapCmdCtrl() {
        swapCmdCtrl.toggle()
        onSwapCmdCtrlChanged?(swapCmdCtrl)
    }

    @objc private func toggleInvertScroll() {
        invertScroll.toggle()
        onInvertScrollChanged?(invertScroll)
    }

    @objc private func toggleLocalIme() {
        applyLocalIme(!localImeEnabled)
        onLocalImeChanged?(localImeEnabled)
    }

    @objc private func toggleStatsPanel() {
        statsVisible.toggle()
        statsHudView.isHidden = !statsVisible
        if statsVisible {
            refreshStatsHud()
        }
        onStatsVisibilityChanged?(statsVisible)
    }

    @objc private func takeControlClicked() {
        onTakeControl?(false)
    }

    @objc private func kickControlClicked() {
        onTakeControl?(true)
    }

    @objc private func cancelActiveTransfer() {
        if activeTransferId > 0 {
            session.cancelTransfer(activeTransferId)
        }
        transferHudView.isHidden = true
    }

    @objc private func addSharedFolderRW() { pickSharedFolder(readOnly: false) }
    @objc private func addSharedFolderRO() { pickSharedFolder(readOnly: true) }

    private func pickSharedFolder(readOnly: Bool) {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.prompt = readOnly ? "只读共享" : "读写共享"
        if panel.runModal() == .OK, let url = panel.url {
            var next = sharedFolders
            let name = url.lastPathComponent.isEmpty ? "MacFolder" : url.lastPathComponent
            next.removeAll { ($0["name"] as? String) == name }
            next.append(["name": name, "path": url.path, "read_only": readOnly])
            sharedFolders = next
            onUpdateSharedFolders?(next)
        }
    }

    @objc private func removeSharedFolder(_ sender: NSMenuItem) {
        let idx = sender.tag
        guard idx >= 0, idx < sharedFolders.count else { return }
        sharedFolders.remove(at: idx)
        onUpdateSharedFolders?(sharedFolders)
    }

    @objc private func clearSharedFolders() {
        sharedFolders.removeAll()
        onUpdateSharedFolders?([])
    }

    @objc private func menuTogglePin() {
        toggleToolbarPin()
    }

    @objc private func pickAndSendFiles() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = true
        if panel.runModal() == .OK {
            sendFilePaths(panel.urls.map { $0.path })
        }
    }

    private func sendFilePaths(_ paths: [String]) {
        guard !paths.isEmpty,
              let data = try? JSONSerialization.data(withJSONObject: paths),
              let json = String(data: data, encoding: .utf8) else { return }
        session.sendFiles(pathsJson: json)
    }

    @objc private func sendSas() {
        session.sendSas()
    }

    @objc private func toggleFullscreen() {
        window?.toggleFullScreen(nil)
    }

    @objc private func showLauncherClicked() {
        onShowLauncher?()
    }

    @objc private func focusPeerSessionClicked(_ sender: NSMenuItem) {
        if let id = sender.representedObject as? UUID {
            onFocusPeerSession?(id)
        }
    }

    @objc private func mergeAllTabsClicked() {
        onMergeAllTabs?()
    }

    @objc private func moveTabToNewWindowClicked() {
        window?.moveTabToNewWindow(nil)
    }

    @objc private func disconnectClicked() {
        close()
    }

    /// Ctrl + Option + Shift + Key hotkeys (matching Windows Ctrl+Alt+Shift+...)
    private func handleSessionHotkey(_ keyCode: UInt16) -> Bool {
        switch keyCode {
        case 0x04: // H: show main launcher window
            showLauncherClicked()
            return true
        case 0x11: // T: pin / unpin toolbar
            toggleToolbarPin()
            return true
        case 0x0C: // Q: toggle keyboard grab
            toggleKeyboardGrab()
            return true
        case 0x01: // S: toggle stats HUD
            toggleStatsPanel()
            return true
        case 0x2E: // M: office/game mode
            toggleMode()
            return true
        case 0x0F: // R: relative mouse
            toggleRelativeMouse()
            return true
        case 0x03: // F: fullscreen
            toggleFullscreen()
            return true
        case 0x02: // D: Ctrl+Alt+Del
            sendSas()
            return true
        case 0x07: // X: disconnect
            disconnectClicked()
            return true
        default:
            return false
        }
    }

    func windowDidResize(_ notification: Notification) {
        let (w, h) = currentBackingPixelSize()
        onWindowBackingSizeChanged?(w, h)
        refreshCursorScaleIfNeeded()
        if isInFullscreen {
            clampToolbarOffset()
        }
    }

    func windowWillEnterFullScreen(_ notification: Notification) {
        isInFullscreen = true
        attachToolbarStack(toTitlebar: false)
    }

    func windowDidEnterFullScreen(_ notification: Notification) {
        clampToolbarOffset()
    }

    func windowWillExitFullScreen(_ notification: Notification) {
        isInFullscreen = false
        attachToolbarStack(toTitlebar: true)
    }

    func windowDidExitFullScreen(_ notification: Notification) {
        updateTitlebarAccessorySize()
    }

    func windowDidChangeBackingProperties(_ notification: Notification) {
        let (w, h) = currentBackingPixelSize()
        onWindowBackingSizeChanged?(w, h)
        refreshCursorScaleIfNeeded()
    }

    func windowDidBecomeKey(_ notification: Notification) {
        onBecameKey?()
        syncLocalCursor()
    }

    func windowDidResignKey(_ notification: Notification) {
        rootView.resetImeSessionState()
        session.sendReleaseAll()
        releaseCursorAndMouseCapture()
    }

    func windowWillClose(_ notification: Notification) {
        removeAppActivationObservers()
        collapseTimer?.invalidate()
        transferHideTimer?.invalidate()
        noticeHideTimer?.invalidate()
        keyboardGrabber.stop()
        releaseCursorAndMouseCapture()
        if slot == 0 {
            onDisconnect?()
        } else {
            session.stopStream(slot: slot)
            onSecondaryWindowClosed?(slot)
        }
    }
}

/// Captures keyboard, optional macOS IME (`NSTextInputClient`), mouse, scroll,
/// session hotkeys, and drag-and-drop file events over the video view.
final class RemoteInputContainerView: NSView, NSTextInputClient {
    struct RemoteCaret {
        var visible: Bool
        var x: UInt32      // normalized 0..65535 left edge
        var y: UInt32      // normalized 0..65535 top edge
        var width: UInt32  // normalized 0..65535 width
        var height: UInt32 // normalized 0..65535 line height
    }

    var onHotkey: ((UInt16) -> Bool)?
    var onKeyEvent: ((UInt16, Bool) -> Void)?
    var onTextInput: ((String) -> Void)?
    var onMouseMove: ((NSPoint, CGFloat, CGFloat) -> Void)?
    var onPointerPresenceChanged: (() -> Void)?
    var onMouseButton: ((UInt32, Bool) -> Void)?
    var onWheel: ((Int32, Int32) -> Void)?
    var onFilesDropped: (([String]) -> Void)?
    var videoRectProvider: (() -> NSRect)?
    var localImeEnabled: Bool = false
    var remoteCaret = RemoteCaret(visible: false, x: 0, y: 0, width: 0, height: 0)

    private var markedString = NSMutableAttributedString()
    private var markedRangeStorage = NSRange(location: NSNotFound, length: 0)
    private var selectedRangeStorage = NSRange(location: 0, length: 0)
    private var lastImeKeyCode: UInt16?
    private var imeHandledCurrentKey = false
    private var inInterpretKeyEvents = false
    private var imeCurrentKeyWasComposing = false
    private var imeSuppressedKeyCodes: Set<UInt16> = []
    private var lastClickPointInView: NSPoint?
    private var lastMousePointInView: NSPoint?

    override var acceptsFirstResponder: Bool { true }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        registerForDraggedTypes([.fileURL])
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) not supported") }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        for area in trackingAreas {
            removeTrackingArea(area)
        }
        addTrackingArea(NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        ))
    }

    override func mouseEntered(with event: NSEvent) {
        super.mouseEntered(with: event)
        onPointerPresenceChanged?()
    }

    override func mouseExited(with event: NSEvent) {
        super.mouseExited(with: event)
        onPointerPresenceChanged?()
    }

    func resetImeSessionState() {
        if hasMarkedText() {
            inputContext?.discardMarkedText()
        }
        unmarkText()
        imeSuppressedKeyCodes.removeAll()
    }

    override func keyDown(with event: NSEvent) {
        let mods = event.modifierFlags.intersection([.control, .option, .shift])
        if mods == [.control, .option, .shift], onHotkey?(event.keyCode) == true {
            return
        }
        if localImeEnabled {
            let wasComposing = hasMarkedText()
            let hasShortcutMod = !event.modifierFlags.intersection([.command, .control]).isEmpty
                || (!wasComposing && event.modifierFlags.contains(.option))
            if !hasShortcutMod {
                lastImeKeyCode = event.keyCode
                imeHandledCurrentKey = false
                imeCurrentKeyWasComposing = wasComposing
                inInterpretKeyEvents = true
                interpretKeyEvents([event])
                inInterpretKeyEvents = false
                imeCurrentKeyWasComposing = false
                // Swallow the physical key if the IME handled it (insertText / setMarkedText /
                // unmarkText), if composition is still active, or if composition was active
                // before this key (e.g. Backspace deleting the last preedit character or Esc
                // cancelling composition) so it never leaks to the remote input field.
                if imeHandledCurrentKey || hasMarkedText() || wasComposing {
                    imeSuppressedKeyCodes.insert(event.keyCode)
                    return
                }
            }
        }
        // Clear any stale suppression (e.g. held Backspace transitioning from IME into remote)
        // so the eventual keyUp is always paired with this forwarded keyDown.
        imeSuppressedKeyCodes.remove(event.keyCode)
        onKeyEvent?(event.keyCode, true)
    }

    override func keyUp(with event: NSEvent) {
        if imeSuppressedKeyCodes.remove(event.keyCode) != nil {
            return
        }
        if localImeEnabled && hasMarkedText() {
            return
        }
        onKeyEvent?(event.keyCode, false)
    }

    // MARK: - NSTextInputClient (macOS IME direct text input)

    func insertText(_ string: Any, replacementRange: NSRange) {
        let text: String
        if let attr = string as? NSAttributedString {
            text = attr.string
        } else if let s = string as? String {
            text = s
        } else {
            return
        }
        let hadMarked = hasMarkedText()
        unmarkText()
        // Uncomposed plain Space (" ") must travel as a physical Space scancode rather than
        // Unicode text injection so space-based shortcuts (video play/pause, hold-for-2x,
        // canvas hand/pan tool, page down, Quick Look) keep working alongside normal text.
        if inInterpretKeyEvents && !imeCurrentKeyWasComposing && !hadMarked && lastImeKeyCode == 0x31 && text == " " {
            return
        }
        if !text.isEmpty {
            imeHandledCurrentKey = true
            onTextInput?(text)
        } else if hadMarked {
            imeHandledCurrentKey = true
        }
    }

    func setMarkedText(_ string: Any, selectedRange: NSRange, replacementRange: NSRange) {
        if let attr = string as? NSAttributedString {
            markedString = NSMutableAttributedString(attributedString: attr)
        } else if let s = string as? String {
            markedString = NSMutableAttributedString(string: s)
        } else {
            markedString = NSMutableAttributedString()
        }
        if markedString.length > 0 {
            markedRangeStorage = NSRange(location: 0, length: markedString.length)
            selectedRangeStorage = selectedRange
            imeHandledCurrentKey = true
        } else {
            // Deleting the last preedit character or cancelling composition calls setMarkedText("")
            // and exits composition; still mark the key as consumed by the IME.
            imeHandledCurrentKey = true
            unmarkText()
        }
    }

    func unmarkText() {
        let hadMarked = hasMarkedText()
        markedString = NSMutableAttributedString()
        markedRangeStorage = NSRange(location: NSNotFound, length: 0)
        selectedRangeStorage = NSRange(location: 0, length: 0)
        if inInterpretKeyEvents && hadMarked {
            imeHandledCurrentKey = true
        }
    }

    func selectedRange() -> NSRange { selectedRangeStorage }
    func markedRange() -> NSRange { markedRangeStorage }
    func hasMarkedText() -> Bool { markedRangeStorage.location != NSNotFound && markedRangeStorage.length > 0 }

    func attributedSubstring(forProposedRange range: NSRange, actualRange: NSRangePointer?) -> NSAttributedString? {
        guard hasMarkedText(), range.location != NSNotFound else { return nil }
        let len = markedString.length
        guard range.location < len else { return nil }
        let clampedLen = min(range.length, len - range.location)
        let actual = NSRange(location: range.location, length: clampedLen)
        actualRange?.pointee = actual
        return markedString.attributedSubstring(from: actual)
    }

    func validAttributesForMarkedText() -> [NSAttributedString.Key] { [] }

    func firstRect(forCharacterRange range: NSRange, actualRange: NSRangePointer?) -> NSRect {
        guard let win = window else { return .zero }

        let anchorRect: NSRect
        if remoteCaret.visible,
           let vRect = videoRectProvider?(),
           vRect.width > 16, vRect.height > 16 {
            // Priority 1: Exact remote text caret reported by the host (normalized 0..65535, top-down).
            let nx = CGFloat(min(remoteCaret.x, 65535)) / 65535.0
            let ny = CGFloat(min(remoteCaret.y, 65535)) / 65535.0
            let nw = CGFloat(min(remoteCaret.width, 65535)) / 65535.0
            let nh = CGFloat(min(remoteCaret.height, 65535)) / 65535.0
            let vx = vRect.minX + nx * vRect.width
            let vw = max(2.0, min(vRect.width, nw * vRect.width))
            let vh = max(16.0, min(64.0, nh * vRect.height))
            let vTop = vRect.minY + (1.0 - ny) * vRect.height
            anchorRect = NSRect(x: vx, y: vTop - vh, width: vw, height: vh)
        } else if let pt = lastClickPointInView ?? lastMousePointInView {
            // Priority 2/3: Fallback to last mouse click (or pointer) position in view.
            anchorRect = NSRect(x: pt.x, y: pt.y - 12, width: 2, height: 22)
        } else {
            // Priority 4: Default bottom-center of the remote display window.
            anchorRect = NSRect(x: bounds.midX - 60, y: 80, width: 120, height: 24)
        }

        let safe = bounds.insetBy(dx: 8, dy: 8)
        let clampedX = safe.width > 0 ? max(safe.minX, min(safe.maxX - 2, anchorRect.origin.x)) : anchorRect.origin.x
        let clampedY = safe.height > 0 ? max(safe.minY, min(safe.maxY - anchorRect.height, anchorRect.origin.y)) : anchorRect.origin.y
        let clamped = NSRect(x: clampedX, y: clampedY, width: anchorRect.width, height: anchorRect.height)

        let winRect = convert(clamped, to: nil)
        return win.convertToScreen(winRect)
    }

    func characterIndex(for point: NSPoint) -> Int { 0 }

    override func doCommand(by selector: Selector) {
        // Non-character command keys (Enter, Backspace, Tab, Arrows, Esc) fall back to
        // physical scancodes when not composing. Do not reset imeHandledCurrentKey here
        // in case the IME already processed composition during this keyDown.
    }
    override func flagsChanged(with event: NSEvent) {
        let down: Bool
        switch event.keyCode {
        case 0x38, 0x3C: down = event.modifierFlags.contains(.shift)
        case 0x3B, 0x3E: down = event.modifierFlags.contains(.control)
        case 0x3A, 0x3D: down = event.modifierFlags.contains(.option)
        case 0x37, 0x36: down = event.modifierFlags.contains(.command)
        case 0x39: down = event.modifierFlags.contains(.capsLock)
        default: down = false
        }
        onKeyEvent?(event.keyCode, down)
    }

    override func mouseMoved(with event: NSEvent) {
        let p = convert(event.locationInWindow, from: nil)
        lastMousePointInView = p
        onMouseMove?(p, event.deltaX, event.deltaY)
    }
    override func mouseDragged(with event: NSEvent) { mouseMoved(with: event) }
    override func rightMouseDragged(with event: NSEvent) { mouseMoved(with: event) }
    override func otherMouseDragged(with event: NSEvent) { mouseMoved(with: event) }

    override func mouseDown(with event: NSEvent) {
        let p = convert(event.locationInWindow, from: nil)
        lastClickPointInView = p
        lastMousePointInView = p
        if localImeEnabled && hasMarkedText() {
            inputContext?.discardMarkedText()
            unmarkText()
        }
        window?.makeFirstResponder(self)
        onMouseButton?(1, true)
    }
    override func mouseUp(with event: NSEvent) { onMouseButton?(1, false) }
    override func rightMouseDown(with event: NSEvent) { onMouseButton?(2, true) }
    override func rightMouseUp(with event: NSEvent) { onMouseButton?(2, false) }
    override func otherMouseDown(with event: NSEvent) {
        if let btn = Self.mapOtherMouseButton(event.buttonNumber) {
            onMouseButton?(btn, true)
        }
    }
    override func otherMouseUp(with event: NSEvent) {
        if let btn = Self.mapOtherMouseButton(event.buttonNumber) {
            onMouseButton?(btn, false)
        }
    }

    private static func mapOtherMouseButton(_ buttonNumber: Int) -> UInt32? {
        switch buttonNumber {
        case 2: return 3 // Middle
        case 3: return 4 // X1 (Back)
        case 4: return 5 // X2 (Forward)
        default: return nil
        }
    }

    override func scrollWheel(with event: NSEvent) {
        let dx = Int32(event.scrollingDeltaX * (event.hasPreciseScrollingDeltas ? 4.0 : 120.0))
        let dy = Int32(event.scrollingDeltaY * (event.hasPreciseScrollingDeltas ? 4.0 : 120.0))
        onWheel?(dx, dy)
    }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation { .copy }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        guard let urls = sender.draggingPasteboard.readObjects(forClasses: [NSURL.self]) as? [URL] else {
            return false
        }
        let paths = urls.map { $0.path }
        if !paths.isEmpty {
            onFilesDropped?(paths)
            return true
        }
        return false
    }
}

/// Slim top-edge handle shown in fullscreen when the HUD toolbar is collapsed.
/// Supports horizontal dragging along the top edge, click-to-expand, and
/// 0.25s dwell-to-expand (only when no mouse button is held down).
final class DraggableTopHandleView: NSVisualEffectView {
    private let label: NSTextField
    private var dwellTimer: Timer?
    private var dragStartScreenX: CGFloat = 0
    private var didDrag = false
    private var isDragging = false

    var onClick: (() -> Void)?
    var onHoverExpand: (() -> Void)?
    var onDragOffsetDelta: ((CGFloat) -> Void)?
    var onDragEnded: (() -> Void)?

    var title: String {
        get { label.stringValue }
        set { label.stringValue = newValue }
    }

    init(title: String) {
        self.label = NSTextField(labelWithString: title)
        super.init(frame: .zero)
        material = .hudWindow
        blendingMode = .withinWindow
        state = .active
        appearance = NSAppearance(named: .darkAqua)
        wantsLayer = true
        layer?.cornerRadius = 8
        layer?.maskedCorners = [.layerMinXMinYCorner, .layerMaxXMinYCorner]
        layer?.borderWidth = 0.5
        layer?.borderColor = NSColor(white: 1.0, alpha: 0.16).cgColor

        label.translatesAutoresizingMaskIntoConstraints = false
        label.font = .monospacedDigitSystemFont(ofSize: 10.5, weight: .medium)
        label.textColor = NSColor(white: 0.88, alpha: 1.0)
        label.lineBreakMode = .byTruncatingTail
        label.maximumNumberOfLines = 1
        addSubview(label)
        NSLayoutConstraint.activate([
            label.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10),
            label.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -10),
            label.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) not supported") }

    func cancelHover() {
        dwellTimer?.invalidate()
        dwellTimer = nil
        cancelDragIfNeeded()
    }

    func cancelDragIfNeeded() {
        if isDragging {
            NSCursor.pop()
            isDragging = false
            didDrag = false
        }
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        for area in trackingAreas {
            removeTrackingArea(area)
        }
        addTrackingArea(NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
            owner: self,
            userInfo: nil
        ))
    }

    override func mouseEntered(with event: NSEvent) {
        super.mouseEntered(with: event)
        guard !isDragging, NSEvent.pressedMouseButtons == 0 else { return }
        dwellTimer?.invalidate()
        dwellTimer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: false) { [weak self] _ in
            guard let self, !self.isDragging, NSEvent.pressedMouseButtons == 0 else { return }
            self.onHoverExpand?()
        }
    }

    override func mouseExited(with event: NSEvent) {
        super.mouseExited(with: event)
        cancelHover()
    }

    override func mouseDown(with event: NSEvent) {
        cancelHover()
        dragStartScreenX = NSEvent.mouseLocation.x
        didDrag = false
        isDragging = true
        NSCursor.closedHand.push()
    }

    override func mouseDragged(with event: NSEvent) {
        guard isDragging else { return }
        let nowX = NSEvent.mouseLocation.x
        let dx = nowX - dragStartScreenX
        if !didDrag && abs(dx) >= 3 {
            didDrag = true
        }
        if didDrag {
            dragStartScreenX = nowX
            onDragOffsetDelta?(dx)
        }
    }

    override func mouseUp(with event: NSEvent) {
        guard isDragging else { return }
        NSCursor.pop()
        let wasDrag = didDrag
        isDragging = false
        didDrag = false
        if wasDrag {
            onDragEnded?()
        } else {
            onClick?()
        }
    }
}
