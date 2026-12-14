import SwiftUI
import UIKit

final class KeyboardViewController: UIInputViewController {
    private let controller = KeyboardController(surfaceDefaults: .standard)
    private var inKeyboardDictation: InKeyboardDictationSession?
    private var hostingController: UIHostingController<KeyboardRootView>?
    private let touchPlaneView = KeyboardTouchPlaneView()
    private let launchSnapshotView = UIImageView()
    private var keyboardHeightConstraint: NSLayoutConstraint?
    private var hasEnteredAppearance = false
    private var isKeyboardPresented = false
    private var inputModeObserver: NSObjectProtocol?
    private var hasActivatedKeyboardRuntime = false
    private var appearanceGuard = MuesliKeyboardAppearanceGuard()
    private var stableGeometryFrameCount = 0
    private var launchSnapshotWidth: CGFloat = 0
    private var launchSnapshotSignature: LaunchSnapshotSignature?
    private var launchGeometryDisplayLink: CADisplayLink?
    private var launchFallbackWorkItem: DispatchWorkItem?

    /// What the launch snapshot paints. A repeated presentation of the same keyboard can reuse the image while
    /// these hold; drawing a `UIImage` costs more than the few frames the snapshot hides.
    private struct LaunchSnapshotSignature: Equatable {
        let width: CGFloat
        let surface: TypingSurface
        let page: TypingPage
        let uppercase: Bool
        let showsGlobe: Bool
        let layout: KeyboardLayout
    }

    /// Defer iOS bottom/side system edge gestures so fast taps on Q/A/Z/P/L/123/Space/Return never stall or drop.
    override var preferredScreenEdgesDeferringSystemGestures: UIRectEdge {
        [.bottom, .left, .right]
    }

    /// Disable iOS 3-finger undo/redo/copy/paste gestures over the keyboard so rapid multi-finger typing is never
    /// hijacked or cancelled by system editing overlays.
    override var editingInteractionConfiguration: UIEditingInteractionConfiguration {
        .none
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        MuesliHaptics.attach(to: view)
        view.isMultipleTouchEnabled = true
        view.isExclusiveTouch = false
        inputView?.isMultipleTouchEnabled = true
        inputView?.isExclusiveTouch = false

        // The Record key is this keyboard's dictation. UIKit documents that setting this disables the system
        // dictation key under the keyboard, which when started here runs against ours and leaves both stuck.
        hasDictationKey = true

        // Keep UIKit's system-created input view, but declare the keyboard's
        // settled height before its first presentation. The host temporarily
        // supplies full-screen and intermediate required heights on iOS 26;
        // this 999-priority request declares the final envelope without
        // fighting those required constraints. The launch snapshot masks the
        // transient negotiation until both model and presentation settle.
        inputView?.allowsSelfSizing = false
        inputView?.backgroundColor = .clear
        inputView?.isOpaque = false
        view.backgroundColor = .clear
        view.isOpaque = false
        if let inputView {
            let heightConstraint = inputView.heightAnchor.constraint(
                equalToConstant: KeyboardRootView.preferredHeight
            )
            heightConstraint.priority = UILayoutPriority(999)
            keyboardHeightConstraint = heightConstraint
        }

        controller.textInserter = { [weak self] text in
            self?.textDocumentProxy.insertText(text)
        }
        controller.textDeleter = { [weak self] count in
            guard count > 0 else { return }
            for _ in 0..<count {
                self?.textDocumentProxy.deleteBackward()
            }
        }
        // Dictated words are typed into the field as marked text while you speak; see KeyboardLiveTyper.
        controller.liveTypingHost = ProxyLiveTypingHost { [weak self] in self?.textDocumentProxy }
        controller.textContextProvider = { [weak self] in
            KeyboardTextContext(
                selectedText: self?.textDocumentProxy.selectedText,
                textBeforeCursor: self?.textDocumentProxy.documentContextBeforeInput
            )
        }
        let typingDocument = controller.typing.document
        typingDocument.beforeReader = { [weak self] in self?.textDocumentProxy.documentContextBeforeInput }
        typingDocument.afterReader = { [weak self] in self?.textDocumentProxy.documentContextAfterInput }
        // Not `textDocumentProxy.documentIdentifier`: that getter traps while the host has no document yet.
        typingDocument.identifierReader = { [weak self] in
            self.flatMap { TypingDocumentIdentity.read(from: $0.textDocumentProxy as AnyObject) }
        }
        typingDocument.selectionReader = { [weak self] in self?.textDocumentProxy.selectedText }
        controller.inputModeSwitcher = { [weak self] in
            self?.advanceToNextInputMode()
        }
        controller.inputModeListPresenter = { [weak self] view, event in
            guard let event else { return }
            self?.handleInputModeList(from: view, with: event)
        }
        controller.keyboardDismisser = { [weak self] in
            self?.dismissKeyboard()
        }
        controller.currentFullAccess = { [weak self] in self?.hasFullAccess ?? false }
        controller.prepareInitialPresentationState()

        let hostingController = UIHostingController(
            rootView: KeyboardRootView(controller: controller)
        )
        hostingController.sizingOptions = []
        hostingController.safeAreaRegions = []
        hostingController.view.backgroundColor = .clear
        hostingController.view.isOpaque = false
        hostingController.view.isMultipleTouchEnabled = true
        hostingController.view.isExclusiveTouch = false
        self.hostingController = hostingController

        addChild(hostingController)
        view.addSubview(hostingController.view)
        hostingController.view.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            hostingController.view.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            hostingController.view.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            hostingController.view.topAnchor.constraint(equalTo: view.topAnchor),
            hostingController.view.bottomAnchor.constraint(equalTo: view.bottomAnchor)
        ])
        hostingController.didMove(toParent: self)

        configureTouchPlane()

        launchSnapshotView.translatesAutoresizingMaskIntoConstraints = false
        launchSnapshotView.backgroundColor = .clear
        launchSnapshotView.contentMode = .scaleToFill
        launchSnapshotView.clipsToBounds = true
        launchSnapshotView.isUserInteractionEnabled = false
        launchSnapshotView.accessibilityElementsHidden = true
        view.addSubview(launchSnapshotView)
        NSLayoutConstraint.activate([
            launchSnapshotView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            launchSnapshotView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            launchSnapshotView.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            launchSnapshotView.heightAnchor.constraint(equalToConstant: KeyboardRootView.preferredHeight)
        ])
        refreshLaunchSnapshot()
    }

    private func configureInlineDictation() {
        guard hasFullAccess else {
            inKeyboardDictation?.tearDown()
            controller.inKeyboardDictation = nil
            controller.keyboardRunnableModelIDs = nil
            inKeyboardDictation = nil
            KeyboardParakeetEngine.shared.unload()
            return
        }
        controller.keyboardRunnableModelIDs = { KeyboardSpeechModel.runnableModelIDs() }
        let parakeet = KeyboardParakeetEngine.shared
        parakeet.onReady = { [weak self] in
            self?.controller.refreshInKeyboardAvailability()
        }
        if parakeet.needsFirstTimeCompile {
            parakeet.prepareIfPossible()
        }
        controller.onTranscriptionModelChanged = {
            if KeyboardParakeetEngine.shared.canTranscribe || KeyboardParakeetEngine.shared.needsFirstTimeCompile {
                KeyboardParakeetEngine.shared.prepareIfPossible()
            }
        }
        guard inKeyboardDictation == nil else { return }
        let session = InKeyboardDictationSession(model: parakeet)
        session.onReady = { [weak self] in
            self?.controller.refreshInKeyboardAvailability()
        }
        inKeyboardDictation = session
        controller.inKeyboardDictation = session
        session.attach(to: view)
    }

    override func didReceiveMemoryWarning() {
        super.didReceiveMemoryWarning()
        controller.typing.releaseMemory()
        guard controller.isInKeyboardCaptureActive == false else { return }
        KeyboardDiagnosticsLog.record("parakeet.memoryWarning", [
            "footprintMB": String(KeyboardParakeetEngine.footprint() / 1_048_576)
        ])
        KeyboardParakeetEngine.shared.unload()
        controller.refreshInKeyboardAvailability()
    }

    deinit {
        MainActor.assumeIsolated { inKeyboardDictation?.tearDown() }
    }

    override func viewWillAppear(_ animated: Bool) {
        MuesliHaptics.prepare()
        configureInlineDictation()
        appearanceGuard.beginAppearance()
        // The layout is chosen here, before the launch snapshot is drawn, and nowhere else: a change in Settings
        // shows the next time the keyboard opens. Without Full Access this read fails and the keyboard is Full.
        controller.loadTypingSettings(appliesLayout: true)
        controller.refreshInKeyboardAvailability()
        controller.isLaunchSettled = false
        controller.defersLiveTyping = true
        controller.prepareInitialPresentationState()
        refreshLaunchSnapshot()
        launchSnapshotView.isHidden = false

        super.viewWillAppear(animated)

        refreshTypingTraits()
        controller.typing.loadLexicon(from: self)

        controller.systemDictationEnabled = SystemDictation.isEnabled
        observeSystemDictation()
        isKeyboardPresented = true
        hasEnteredAppearance = true
        hasActivatedKeyboardRuntime = false
        stableGeometryFrameCount = 0
        view.setNeedsUpdateConstraints()
        inputView?.setNeedsUpdateConstraints()
        // A keyboard that is already at its settled height (a repeat presentation of the same instance) shows its
        // live surface now instead of waiting two display-link frames for the geometry it already has.
        if launchGeometryIsSettled() {
            activateKeyboardRuntimeIfNeeded()
        } else {
            startLaunchGeometryGate()
        }
    }

    override func updateViewConstraints() {
        super.updateViewConstraints()

        guard hasEnteredAppearance, let keyboardHeightConstraint else { return }
        keyboardHeightConstraint.constant = KeyboardRootView.preferredHeight
        if !keyboardHeightConstraint.isActive {
            keyboardHeightConstraint.isActive = true
        }
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        touchPlaneView.enableMultiTouchAcrossAncestors()
        refreshSystemGlobeNeed()
    }

    /// `needsInputModeSwitchKey` can change with a hardware keyboard, rotation or a new device state.
    override func viewWillLayoutSubviews() {
        super.viewWillLayoutSubviews()
        refreshSystemGlobeNeed()
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()

        // The first layout can already hold the settled envelope: reveal now instead of waiting for two frames.
        if isKeyboardPresented, !hasActivatedKeyboardRuntime, launchGeometryIsSettled() {
            activateKeyboardRuntimeIfNeeded()
            return
        }

        let laidOutWidth = view.bounds.width
        guard isKeyboardPresented,
              !hasActivatedKeyboardRuntime,
              !launchSnapshotView.isHidden,
              laidOutWidth > 0,
              abs(laidOutWidth - launchSnapshotWidth) > 1 else { return }
        refreshLaunchSnapshot()
    }

    override func textDidChange(_ textInput: UITextInput?) {
        super.textDidChange(textInput)
        refreshTypingTraits()
        controller.liveTypingHostDidChange()
    }

    override func selectionDidChange(_ textInput: UITextInput?) {
        super.selectionDidChange(textInput)
        refreshTypingTraits()
        controller.liveTypingHostDidChange()
    }

    override func viewWillDisappear(_ animated: Bool) {
        touchPlaneView.resetAllTouches()
        MuesliHaptics.suspend()
        controller.typing.flushAdaptiveState()
        appearanceGuard.endAppearance()
        super.viewWillDisappear(animated)

        isKeyboardPresented = false
        hasEnteredAppearance = false
        stopLaunchGeometryGate()
        controller.isLaunchSettled = false
        launchSnapshotView.isHidden = false

        controller.stopObservingSharedState()
        if let inputModeObserver { NotificationCenter.default.removeObserver(inputModeObserver) }
        inputModeObserver = nil
    }
}

private extension KeyboardViewController {
    /// Installs `KeyboardTouchPlaneView` directly on `view` above `hostingController.view`, bypassing SwiftUI's
    /// `_UIHostingView` gesture graph and `PlatformViewHost` hit-test clipping so fast two-thumb typing and
    /// edge/bottom Spacebar taps are never dropped.
    func configureTouchPlane() {
        touchPlaneView.translatesAutoresizingMaskIntoConstraints = false
        touchPlaneView.isAccessibilityElement = false
        touchPlaneView.accessibilityElementsHidden = true
        touchPlaneView.isActiveProvider = { [weak self] in
            self?.controller.surface == .type
        }
        touchPlaneView.rowsProvider = { [weak self] in
            guard let self else { return [] }
            let grid = self.controller.typing.keyGridState
            return TypingLayout.rows(
                page: grid.page,
                uppercase: grid.isUppercase,
                traits: TypingTraits(
                    autocapitalization: grid.autocapitalization,
                    returnKey: grid.returnKey,
                    variant: grid.variant
                ),
                showsGlobe: self.controller.typing.showsGlobe
            )
        }
        touchPlaneView.isSwipeEnabledProvider = { [weak self] in
            self?.controller.typing.keyGridState.page == .letters
        }
        touchPlaneView.resolveLetter = { [weak self] touch, staticLetter in
            self?.controller.typing.resolveSpatialLetter(at: touch, staticLetter: staticLetter) ?? staticLetter
        }
        touchPlaneView.onAction = { [weak self] action, touch in
            self?.controller.typing.perform(action, at: touch)
        }
        touchPlaneView.onSwipe = { [weak self] points in
            self?.controller.typing.performSwipe(points) ?? false
        }
        view.addSubview(touchPlaneView)
        let rowHeight = CGFloat(TypingMetrics.keyHeight + TypingMetrics.rowSpacing)
        let bottomOffset = CGFloat(TypingMetrics.bottomInset) - CGFloat(TypingMetrics.rowSpacing) / 2
        NSLayoutConstraint.activate([
            touchPlaneView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            touchPlaneView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            touchPlaneView.bottomAnchor.constraint(equalTo: view.bottomAnchor, constant: -bottomOffset),
            touchPlaneView.heightAnchor.constraint(equalToConstant: CGFloat(TypingMetrics.rowCount) * rowHeight)
        ])
    }

    /// The mic iOS draws under the keyboard cannot be hidden, and tapping it while Muesli records leaves both
    /// dictations stuck. When the system takes the input mode over, Muesli's dictation ends first.
    func observeSystemDictation() {
        guard inputModeObserver == nil else { return }
        inputModeObserver = NotificationCenter.default.addObserver(
            forName: UITextInputMode.currentInputModeDidChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, SystemDictation.isDictationMode(self.textInputMode) else { return }
                self.controller.systemDictationDidStart()
            }
        }
    }

    /// Traits can arrive late or change when focus moves to another field, so they are re-read on every host
    /// change instead of once at launch. The host's keyboard appearance picks light or dark for the whole panel.
    func refreshTypingTraits() {
        let proxy = textDocumentProxy
        controller.typing.setDocumentLanguage(proxy.documentInputMode?.primaryLanguage)
        controller.typing.hostDidChange(traits: proxy)
        let style: UIUserInterfaceStyle = switch controller.typing.state.traits.appearance {
        case .dark: .dark
        case .light: .light
        case .unspecified: .unspecified
        }
        hostingController?.overrideUserInterfaceStyle = style
        touchPlaneView.overrideUserInterfaceStyle = style
        refreshSystemGlobeNeed()
    }

    /// Our globe appears only when the system says it draws none. The value is only reliable once the view is in
    /// a window, so it is read from appearance on, and the launch snapshot is redrawn when the answer moves it.
    func refreshSystemGlobeNeed() {
        guard isViewLoaded, controller.typing.setNeedsInputModeSwitchKey(needsInputModeSwitchKey) else { return }
        if isKeyboardPresented, !launchSnapshotView.isHidden { refreshLaunchSnapshot() }
    }

    static let settledHeightTolerance: CGFloat = 1
    static let requiredStableGeometryFrames = 2

    func startLaunchGeometryGate() {
        stopLaunchGeometryGate()

        let displayLink = CADisplayLink(target: self, selector: #selector(evaluateLaunchGeometry))
        displayLink.preferredFrameRateRange = CAFrameRateRange(minimum: 60, maximum: 120, preferred: 120)
        displayLink.add(to: .main, forMode: .common)
        launchGeometryDisplayLink = displayLink

        let fallback = DispatchWorkItem { [weak self] in
            self?.activateKeyboardRuntimeIfNeeded()
        }
        launchFallbackWorkItem = fallback
        // A host that never settles must not freeze the keyboard: reveal after a quarter second rather than three
        // quarters.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25, execute: fallback)
    }

    func stopLaunchGeometryGate() {
        launchGeometryDisplayLink?.invalidate()
        launchGeometryDisplayLink = nil
        launchFallbackWorkItem?.cancel()
        launchFallbackWorkItem = nil
        stableGeometryFrameCount = 0
    }

    /// The input view and the layer on screen both hold the settled height. The presentation layer is what iOS is
    /// showing while it negotiates the host's transient full-screen and intermediate regions.
    func launchGeometryIsSettled() -> Bool {
        let targetHeight = KeyboardRootView.preferredHeight
        let modelHeight = inputView?.bounds.height ?? view.bounds.height
        guard abs(modelHeight - targetHeight) <= Self.settledHeightTolerance else { return false }
        let presentationHeight = inputView?.layer.presentation()?.bounds.height
            ?? view.layer.presentation()?.bounds.height
        guard let presentationHeight else { return true }
        return abs(presentationHeight - targetHeight) <= Self.settledHeightTolerance
    }

    @objc
    func evaluateLaunchGeometry() {
        if launchGeometryIsSettled() {
            stableGeometryFrameCount += 1
        } else {
            stableGeometryFrameCount = 0
        }

        guard stableGeometryFrameCount >= Self.requiredStableGeometryFrames else { return }
        activateKeyboardRuntimeIfNeeded()
    }

    func activateKeyboardRuntimeIfNeeded() {
        guard isKeyboardPresented, !hasActivatedKeyboardRuntime else { return }
        let generation = appearanceGuard.generation
        hasActivatedKeyboardRuntime = true
        stopLaunchGeometryGate()
        revealLiveKeyboardSurface()

        // Start App Group reads and observable updates on the next run-loop
        // turn, after the settled geometry has already been presented. Keep
        // launch animations disabled while the observer performs its first
        // reconciliation so presentation state cannot visibly cross-fade.
        DispatchQueue.main.async { [weak self] in
            guard let self,
                  self.appearanceGuard.acceptsDeferredWork(
                    from: generation,
                    isPresented: self.isKeyboardPresented,
                    hasActivatedRuntime: self.hasActivatedKeyboardRuntime
                  ) else { return }
            self.controller.currentFullAccess = { [weak self] in self?.hasFullAccess ?? false }
            self.controller.defersLiveTyping = false
            self.controller.startObservingSharedState(hasOpenAccess: self.hasFullAccess)

            DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self] in
                guard let self,
                      self.appearanceGuard.acceptsDeferredWork(
                        from: generation,
                        isPresented: self.isKeyboardPresented,
                        hasActivatedRuntime: self.hasActivatedKeyboardRuntime
                      ) else { return }
                self.controller.isLaunchSettled = true
            }
        }
    }

    func refreshLaunchSnapshot() {
        let width = view.bounds.width
        guard width > 0 else { return }
        let state = controller.typing.state
        let signature = LaunchSnapshotSignature(
            width: width,
            surface: controller.surface,
            page: state.page,
            uppercase: state.isUppercase,
            showsGlobe: controller.typing.showsGlobe,
            layout: controller.layout
        )
        guard signature != launchSnapshotSignature else { return }
        launchSnapshotSignature = signature
        launchSnapshotWidth = width

        let snapshotHost = UIHostingController(
            rootView: KeyboardRootView(controller: controller)
        )
        snapshotHost.sizingOptions = []
        snapshotHost.safeAreaRegions = []
        snapshotHost.view.backgroundColor = .clear
        snapshotHost.view.isOpaque = false
        snapshotHost.view.frame = CGRect(
            x: 0,
            y: 0,
            width: width,
            height: KeyboardRootView.preferredHeight
        )
        snapshotHost.view.setNeedsLayout()
        snapshotHost.view.layoutIfNeeded()

        let format = UIGraphicsImageRendererFormat()
        format.opaque = false
        format.scale = max(view.traitCollection.displayScale, 1)
        let renderer = UIGraphicsImageRenderer(
            size: snapshotHost.view.bounds.size,
            format: format
        )
        launchSnapshotView.image = renderer.image { context in
            snapshotHost.view.layer.render(in: context.cgContext)
        }
    }

    func revealLiveKeyboardSurface() {
        UIView.performWithoutAnimation {
            launchSnapshotView.isHidden = true
        }
    }
}
