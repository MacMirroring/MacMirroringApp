import SwiftUI
import Network
import Combine
@preconcurrency import AVFoundation

@main final class ClientAppDelegate: UIResponder, UIApplicationDelegate {
    func application(_ application: UIApplication, configurationForConnecting connectingSceneSession: UISceneSession,
                     options: UIScene.ConnectionOptions) -> UISceneConfiguration {
        let configuration = UISceneConfiguration(name: "Remote", sessionRole: connectingSceneSession.role)
        configuration.delegateClass = RemoteSceneDelegate.self
        return configuration
    }
    func application(_ application: UIApplication, supportedInterfaceOrientationsFor window: UIWindow?) -> UIInterfaceOrientationMask {
        OrientationLock.mask
    }
}

/// Settings › Orientation › Lock Orientation. Off follows the device. On keeps the orientation the app was
/// in when it was turned on: portrait, or landscape either way up. Stored as "", "portrait" or "landscape".
enum OrientationLock {
    static let key = "OrientationLock"
    /// Set while the Duo is half folded: the desktop and keyboard split needs portrait.
    nonisolated(unsafe) static var halfFoldForcesPortrait = false
    /// Reports geometry-request results to the host log while we learn how the Duo reacts.
    nonisolated(unsafe) static var report: ((String) -> Void)?
    // Half fold only asks for portrait; it never locks the current (maybe landscape) orientation.
    static var isLocked: Bool { !halfFoldForcesPortrait && !(UserDefaults.standard.string(forKey: key) ?? "").isEmpty }
    static var mask: UIInterfaceOrientationMask {
        if halfFoldForcesPortrait { return .portrait }
        return switch UserDefaults.standard.string(forKey: key) {
        case "portrait": .portrait
        case "landscape": .landscape
        default: UIDevice.current.userInterfaceIdiom == .pad ? .all : .allButUpsideDown
        }
    }
    @MainActor static var currentIsPortrait: Bool {
        let scene = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
        if #available(iOS 26.0, *) { return scene?.effectiveGeometry.interfaceOrientation.isPortrait ?? true }
        return scene?.interfaceOrientation.isPortrait ?? true
    }
    @MainActor static func apply() {
        for scene in UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }) {
            for root in scene.windows.compactMap(\.rootViewController) {
                root.setNeedsUpdateOfSupportedInterfaceOrientations()
                // iOS 26 ignores the orientation mask for resizable apps (iPad, iPhone Duo); this preference
                // locks the current orientation while the app fills the screen.
                if #available(iOS 26.0, *) { root.setNeedsUpdateOfPrefersInterfaceOrientationLocked() }
            }
            let wanted = mask
            scene.requestGeometryUpdate(.iOS(interfaceOrientations: wanted)) { error in
                report?("Orientation request \(wanted.rawValue) failed: \(error.localizedDescription)")
            }
            Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(900))
                let size = scene.keyWindow?.bounds.size ?? .zero
                report?("Orientation after request: portrait=\(currentIsPortrait) window=\(Int(size.width))x\(Int(size.height)) forced=\(halfFoldForcesPortrait)")
            }
        }
    }
}

final class RemoteSceneDelegate: UIResponder, UIWindowSceneDelegate {
    var window: UIWindow?
    let client = ClientModel()
    func scene(_ scene: UIScene, willConnectTo session: UISceneSession, options connectionOptions: UIScene.ConnectionOptions) {
        guard let scene = scene as? UIWindowScene else { return }
        let window = UIWindow(windowScene: scene)
        window.rootViewController = RemoteRootController(client: client)
        self.window = window; window.makeKeyAndVisible()
        #if DEBUG && targetEnvironment(simulator)
        let arguments = ProcessInfo.processInfo.arguments
        if arguments.contains("--design-landscape") {
            scene.requestGeometryUpdate(.iOS(interfaceOrientations: .landscapeLeft))
        }
        if arguments.contains("--design-scribble") || arguments.contains("--design-keyboard") {
            let token = UUID().uuidString
            client.connected = true
            client.textFocus = RemoteTextFocus(token: token, editable: true)
            client.openTextEntry(arguments.contains("--design-keyboard") ? .keyboard : .scribble)
            if arguments.contains("--verify-panel-hit-testing") {
                DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
                    let point = CGPoint(x: 24, y: window.bounds.height * 0.25)
                    let hit = window.hitTest(point, with: nil)
                    print("Floating panel outside hit reaches canvas: \(hit === self.client.video)")
                }
            }
        }
        if let index = arguments.firstIndex(of: "--demo"), index + 1 < arguments.count {
            let desktop = arguments.firstIndex(of: "--demo-desktop").flatMap {
                $0 + 1 < arguments.count ? UIImage(contentsOfFile: arguments[$0 + 1]) : nil
            }
            scene.requestGeometryUpdate(.iOS(interfaceOrientations: arguments.contains("--demo-portrait") ? .portrait : .landscapeRight))
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { self.client.showDemo(arguments[index + 1], desktop: desktop) }
        }
        if arguments.contains("--design-coach") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) { self.client.designPreviewSession() }
        }
        if arguments.contains("--design-settings") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { self.client.settingsVisible = true }
        }
        #endif
    }
    func sceneDidBecomeActive(_ scene: UIScene) {
        client.homeIsActive = true; client.setTextMonitoring(true); client.sendBatteryStatus()
        window?.rootViewController?.setNeedsUpdateOfScreenEdgesDeferringSystemGestures()
        window?.rootViewController?.children.forEach { $0.setNeedsUpdateOfScreenEdgesDeferringSystemGestures() }
        client.pictureInPicture.finishForegroundReturn()
        client.pictureInPicture.resumeInlinePresentation()
    }
    func sceneWillResignActive(_ scene: UIScene) {
        client.homeIsActive = false; client.setTextMonitoring(false)
        client.pictureInPicture.prepareForPotentialBackground()
    }
    func sceneDidEnterBackground(_ scene: UIScene) { client.enterBackground() }
    func sceneWillEnterForeground(_ scene: UIScene) { client.enterForeground() }
    func sceneDidDisconnect(_ scene: UIScene) { client.disconnect() }
}

final class RemoteRootController: UIViewController {
    let client: ClientModel
    private var subscription: AnyCancellable?
    private var displaySubscription: AnyCancellable?
    init(client: ClientModel) { self.client = client; super.init(nibName: nil, bundle: nil) }
    required init?(coder: NSCoder) { fatalError() }
    override var prefersStatusBarHidden: Bool { client.connected }
    override var prefersHomeIndicatorAutoHidden: Bool { false }
    override var supportedInterfaceOrientations: UIInterfaceOrientationMask { OrientationLock.mask }
    @available(iOS 26.0, *) override var prefersInterfaceOrientationLocked: Bool { OrientationLock.isLocked }
    override var preferredScreenEdgesDeferringSystemGestures: UIRectEdge { client.connected ? .all : [] }
    override var childForScreenEdgesDeferringSystemGestures: UIViewController? { nil }
    override var prefersPointerLocked: Bool { client.connected && client.lockRequested && client.inputActive && client.textEntryMode == nil && view.window?.windowScene?.activationState == .foregroundActive }
    override func viewDidLoad() {
        super.viewDidLoad()
        let host = SessionHostingController(rootView: ClientScreen(client: client), client: client)
        addChild(host); host.view.translatesAutoresizingMaskIntoConstraints = false; view.addSubview(host.view)
        NSLayoutConstraint.activate([host.view.leadingAnchor.constraint(equalTo: view.leadingAnchor), host.view.trailingAnchor.constraint(equalTo: view.trailingAnchor), host.view.topAnchor.constraint(equalTo: view.topAnchor), host.view.bottomAnchor.constraint(equalTo: view.bottomAnchor)])
        host.didMove(toParent: self)
        displaySubscription = client.$connected.removeDuplicates().sink { [weak self] _ in
            DispatchQueue.main.async {
                self?.setNeedsStatusBarAppearanceUpdate()
                self?.setNeedsUpdateOfHomeIndicatorAutoHidden()
                self?.setNeedsUpdateOfScreenEdgesDeferringSystemGestures()
                self?.children.forEach { $0.setNeedsUpdateOfScreenEdgesDeferringSystemGestures() }
            }
        }
        subscription = client.$lockRequested.combineLatest(client.$inputActive, client.$textEditorFocused, client.$textEntryMode).sink { [weak self] _ in
            DispatchQueue.main.async { self?.setNeedsUpdateOfPrefersPointerLocked() }
        }
    }
}

private final class SessionHostingController: UIHostingController<ClientScreen> {
    private let client: ClientModel
    init(rootView: ClientScreen, client: ClientModel) { self.client = client; super.init(rootView: rootView) }
    @MainActor required dynamic init?(coder aDecoder: NSCoder) { fatalError() }
    override var preferredScreenEdgesDeferringSystemGestures: UIRectEdge { client.connected ? .all : [] }
    override var childForScreenEdgesDeferringSystemGestures: UIViewController? { nil }
    override var prefersHomeIndicatorAutoHidden: Bool { false }
}

struct ClientScreen: View {
    @State private var phoneFunctionRowsVisible = false
    @StateObject private var keyboardDictation = EnglishDictation()
    @State private var keyboardDictationNotice = ""
    @Environment(\.accessibilityReduceMotion) private var reduceKeyboardMotion
    @AppStorage("ShortcutRow") private var showShortcutRow = true
    @ObservedObject var client: ClientModel
    @State private var addingMac = false
    @AppStorage("WelcomeSeenV1") private var welcomeSeen = false
    @State private var showWelcome = false
    @State private var renaming: SavedDevice?
    @State private var forgetting: SavedDevice?
    @State private var restartingMac: SavedDevice?
    @State private var editedName = ""
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @State private var tipShownThisSession = false
    /// First connection: pick Touch or Trackpad, then try the way into settings.
    @AppStorage("FirstConnectCoachV1") private var coachDone = false
    /// The first time a keyboard is there: the shortcut that brings the menu back.
    @AppStorage("KeyboardCoachV1") private var keyboardCoachDone = false
    /// After the first guide, the settings gesture is shown on two more connections, unless turned off.
    @AppStorage("CoachRemindersLeftV1") private var coachRemindersLeft = 0
    @AppStorage("CoachNeverV1") private var coachNever = false
    @State private var coach: FirstConnectCoach.Phase?
    @AppStorage("FloatingKeyboardY") private var floatingKeyboardY = 1.0
    @AppStorage("FloatingKeyboardX") private var floatingKeyboardX = 1.0
    @State private var controlsHovered = false
    private func finishFirstGuide() {
        coachDone = true; tipShownThisSession = true
        coachRemindersLeft = coachNever ? 0 : 2
    }
    private func startCoach(_ phase: FirstConnectCoach.Phase) {
        // Start with the controls hidden, so opening them is something the person does.
        client.controlsOpenedByPerson = false; client.controlsVisible = false
        withAnimation(.easeOut(duration: 0.3)) { coach = phase }
    }
    private func toggleKeyboardDictation() {
        guard client.fullMacKeyboardActive else { return }
        keyboardDictationNotice = ""
        if keyboardDictation.recording { keyboardDictation.stop(); return }
        guard !keyboardDictation.starting, !keyboardDictation.finalizing else { return }
        // Keystrokes go to whatever has focus; say so when nothing editable is selected.
        if !client.textFocus.editable {
            keyboardDictationNotice = "No text field selected on the Mac. Click one first."
        }
        // Type each phrase on the Mac as it settles, through the same raw keyboard path as typing.
        Task {
            await keyboardDictation.begin(client: client, onSegment: { text in
                _ = client.sendKeyboardDictation(text, target: nil)
            })
        }
    }

    var body: some View {
        Group {
            if client.connected { desktop }
            else { home }
        }
        .sheet(isPresented: Binding(get: { client.textEntryMode == .voice }, set: { if !$0 { client.closeTextEntry() } })) {
            TextEntryPanel(client: client, mode: .voice, target: client.textEntryTarget ?? "")
        }
        .fullScreenCover(isPresented: $client.dropCameraVisible) {
            DropCamera { image in
                client.dropCameraVisible = false
                guard let image else { return }
                client.sendDropCameraPhoto(image)
            }.ignoresSafeArea()
        }
        .sheet(isPresented: $client.dropPhotosPickerVisible) {
            if #available(iOS 18, *) {
                DropPhotoPickerSheet(upload: client.uploads, paste: client.dropPasteSelected).presentationSizing(.form)
            } else {
                DropPhotoPickerSheet(upload: client.uploads, paste: client.dropPasteSelected)
            }
        }
        .sheet(isPresented: $addingMac) { AddMacView(client: client) }
        .overlay {
            if showWelcome {
                // Fades out over the home screen, so it is not a cover that snaps away.
                WelcomeView(onLeave: { welcomeSeen = true }, finish: { showWelcome = false })
                    .ignoresSafeArea()
            }
        }
        .task { if !welcomeSeen && client.savedDevices.isEmpty { showWelcome = true } }
        .sheet(isPresented: $client.settingsVisible) { RemoteSettingsView(client: client) }
        .sheet(isPresented: $client.technicalDetailsVisible) { TechnicalDetailsView(client: client) }
        .onReceive(NotificationCenter.default.publisher(for:UIResponder.keyboardWillChangeFrameNotification)) { client.phoneKeyboardChanged($0) }
        .onReceive(NotificationCenter.default.publisher(for:UIResponder.keyboardWillHideNotification)) { client.phoneKeyboardChanged($0) }
        .onChange(of: client.address) { _, _ in client.loadSavedPairing() }
        .alert("Rename Mac", isPresented: Binding(get: { renaming != nil }, set: { if !$0 { renaming = nil } })) {
            TextField("Name", text: $editedName)
            Button("Cancel", role: .cancel) { renaming = nil }
            Button("Save") {
                if let device = renaming { client.rename(device, name: editedName) }
                renaming = nil
            }.disabled(editedName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
        .confirmationDialog("Forget this Mac?", isPresented: Binding(get: { forgetting != nil }, set: { if !$0 { forgetting = nil } }), titleVisibility: .visible) {
            Button("Forget Mac", role: .destructive) {
                if let device = forgetting { client.forget(device) }
                forgetting = nil
            }
        } message: { Text("You’ll need the Mac’s pairing code to connect again.") }
        .confirmationDialog("Restart Mac Mirroring Helper?", isPresented: Binding(get: { restartingMac != nil }, set: { if !$0 { restartingMac = nil } }), titleVisibility: .visible) {
            Button("Restart Helper", role: .destructive) {
                if let device = restartingMac { client.restartHelper(device) }
                restartingMac = nil
            }
        } message: {
            Text("Ends any active remote session, then reopens the helper. Your Mac stays on and pairing is preserved.")
        }
        .task(id: "\(coachDone)-\(client.connected)-\(client.keyboardConnected)-\(client.controlsVisible)-\(controlsHovered)-\(client.settingsVisible)-\(client.technicalDetailsVisible)-\(client.dropBoxPanelVisible)-\(client.sessionMenuVisible)") {
            guard client.connected, client.keyboardConnected || UIDevice.current.userInterfaceIdiom == .phone, client.controlsVisible,
                  coach == nil, coachDone, !(client.keyboardConnected && client.controlsOpenedByPerson), !controlsHovered, !client.settingsVisible, !client.technicalDetailsVisible, !client.dropBoxPanelVisible, !client.sessionMenuVisible else { return }
            // iPad with a physical keyboard: tuck the controls away almost at once.
            do { try await Task.sleep(for: .seconds(UIDevice.current.userInterfaceIdiom == .phone ? 4 : (client.keyboardConnected ? 1 : 5))) } catch { return }
            guard !Task.isCancelled, !client.sessionMenuVisible, !client.dropBoxPanelVisible, !client.settingsVisible, !client.technicalDetailsVisible else { return }
            withAnimation(.easeInOut(duration: 0.2)) {
                client.controlsVisible = false
            }
        }
        .task(id: client.fileStatus) {
            let message = client.fileStatus
            guard !message.isEmpty else { return }
            do { try await Task.sleep(for: .seconds(5)) } catch { return }
            guard !Task.isCancelled, client.fileStatus == message else { return }
            withAnimation(.easeOut(duration: 0.2)) { client.fileStatus = "" }
        }
        .alert("Another Session Is Active", isPresented: Binding(get: { client.takeoverOffer != nil }, set: { _ in })) {
            Button("Cancel", role: .cancel) { client.cancelTakeover() }
            Button("End Session and Connect", role: .destructive) { client.confirmTakeover() }
        } message: {
            Text("Connecting will end the current remote session and start a new session on this device.")
        }
        .onChange(of: client.keyboardConnected) { _, _ in
            client.controlsOpenedByPerson = false
            if client.connected { client.controlsVisible = true }
        }
        .onChange(of: client.controlsVisible) { _, visible in
            if !visible { client.sessionMenuVisible = false }
        }
    }
    private var homeDevices: [SavedDevice] {
        if client.connecting, let address = client.connectingAddress, !client.savedDevices.contains(where: { $0.address == address }) {
            return client.savedDevices + [SavedDevice(address: address, name: "New Mac")]
        }
        return client.savedDevices
    }
    private var home: some View {
        let compact = horizontalSizeClass == .compact
        return NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    VStack(alignment: .leading, spacing: 10) {
                        Text("Your Macs")
                            .font(.system(size: compact ? 34 : 46, weight: .bold))
                            .tracking(compact ? -0.5 : -0.9)
                            .accessibilityAddTraits(.isHeader)
                        Text("Choose a Mac to connect.")
                            .font(.system(size: compact ? 17 : 21))
                            .foregroundStyle(.white.opacity(0.72))
                    }
                    if homeDevices.isEmpty {
                        ContentUnavailableView {
                            Label(UIDevice.current.userInterfaceIdiom == .phone ? "Your Mac, on iPhone" : "Your Mac, on iPad", systemImage: "macstudio")
                        } description: {
                            Text("Add your Mac to get started. Your connection is saved for next time.")
                        } actions: {
                            Button("Add Mac", systemImage: "plus") { addingMac = true }
                                .buttonStyle(.borderedProminent).controlSize(.large)
                        }.frame(minHeight: 360)
                    } else {
                        LazyVGrid(columns: [GridItem(.adaptive(minimum: compact ? 280 : 300, maximum: 380), spacing: 28)], alignment: .leading, spacing: 28) {
                            ForEach(homeDevices) { device in
                                deviceCard(device)
                            }
                        }.padding(.top, compact ? 32 : 52)
                    }
                    if !client.connecting && !["Ready", "Disconnected"].contains(client.status) {
                        Label(client.status, systemImage: "info.circle")
                            .font(.callout).foregroundStyle(.white.opacity(0.62)).textSelection(.enabled)
                            .padding(.top, 28)
                    }
                }
                .padding(.horizontal, compact ? 20 : 64).padding(.top, compact ? 4 : 12).padding(.bottom, 40)
                .frame(maxWidth: 1240, alignment: .leading).frame(maxWidth: .infinity)
            }
            // Pinned to the bottom edge and centered across the full width, whatever the content or scroll position.
            .safeAreaInset(edge: .bottom, spacing: 0) {
                if !homeDevices.isEmpty {
                    Text("Tap + to pair another Mac.")
                        .font(.system(size: 15)).foregroundStyle(.white.opacity(0.62))
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: .infinity).padding(.vertical, 16)
                        .background(Color.black)
                }
            }
            .background(Color.black.ignoresSafeArea())
            .foregroundStyle(.white)
            .environment(\.colorScheme, .dark)
            // Same system toolbar as before the redesign: iOS places these items itself (both on the right edge
            // on the Duo, at either end of the bar on iPad). The large title lives in the content instead.
            .navigationTitle("")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("Settings", systemImage: "gearshape") { Haptics.tap(); client.settingsVisible = true }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Add Mac", systemImage: "plus") { Haptics.tap(); addingMac = true }.disabled(client.connecting)
                }
            }
            .task(id: "\(client.homeIsActive)-\(client.connecting)-\(client.savedDevices.map(\.address).joined(separator: ","))") {
                guard client.homeIsActive, !client.connecting else { return }
                await client.watchSavedMacs()
            }
        }
    }
    private func deviceCard(_ device: SavedDevice) -> some View {
        let availability = client.macAvailability[device.address] ?? .checking
        let name = device.name == device.address ? "Mac" : device.name
        let busy = client.connecting || client.restartingAddress != nil
        return VStack(alignment: .leading, spacing: 18) {
            Button { client.connect(to: device) } label: {
                VStack(alignment: .leading, spacing: 18) {
                    HomeMacPreview(availability: availability)
                    HStack(spacing: 14) {
                        Image(systemName: HomeMacPreview.symbol(for: name))
                            .font(.system(size: 26, weight: .regular))
                            .foregroundStyle(Color(red: 0.84, green: 0.84, blue: 0.86))
                            .frame(width: 40, height: 30)
                            .accessibilityHidden(true)
                        VStack(alignment: .leading, spacing: 4) {
                            Text(name).font(.system(size: 22, weight: .semibold)).tracking(-0.2)
                                .lineLimit(1).minimumScaleFactor(0.75)
                            HStack(spacing: 8) {
                                Circle().fill(HomeMacPreview.dotColor(availability)).frame(width: 9, height: 9)
                                Text(HomeMacPreview.statusLine(availability, address: device.address))
                                    .lineLimit(1).minimumScaleFactor(0.8)
                            }
                            .font(.system(size: 16)).foregroundStyle(.white.opacity(0.72))
                        }
                    }.padding(.leading, 8).padding(.trailing, 56)
                }.contentShape(Rectangle())
            }
            .buttonStyle(.plain).disabled(busy)
            .accessibilityLabel("Connect to \(name)")
            // Press and hold for the same options as the … button. The system menu brings its own haptic.
            .contentShape(.contextMenuPreview, RoundedRectangle(cornerRadius: 26, style: .continuous))
            .contextMenu {
                if client.restartingAddress != device.address, !(client.connecting && client.connectingAddress == device.address) {
                    macOptions(device)
                }
            }
            if client.restartingAddress == device.address {
                HStack {
                    ProgressView().controlSize(.small)
                    Text("Restarting helper…")
                    Spacer()
                }
                .font(.system(size: 15)).foregroundStyle(.white.opacity(0.62))
                .padding(.horizontal, 8)
            } else if client.connecting && client.connectingAddress == device.address {
                HStack {
                    ProgressView().controlSize(.small)
                    Text("Connecting…")
                    Spacer()
                    Button("Cancel") { client.disconnect() }.frame(minHeight: 44)
                        .foregroundStyle(.white)
                }
                .font(.system(size: 15)).foregroundStyle(.white.opacity(0.62))
                .padding(.horizontal, 8)
            }
        }
        .padding(.horizontal, 14).padding(.top, 14).padding(.bottom, 20)
        .overlay(alignment: .bottomTrailing) {
            if client.restartingAddress != device.address, !(client.connecting && client.connectingAddress == device.address) {
                Menu {
                    macOptions(device)
                } label: {
                    Image(systemName: "ellipsis").font(.system(size: 18, weight: .bold)).foregroundStyle(.white)
                        .frame(width: 44, height: 44)
                        .background(.white.opacity(0.12), in: Circle())
                        .overlay(Circle().strokeBorder(.white.opacity(0.22), lineWidth: 1))
                        .contentShape(Circle())
                }
                .simultaneousGesture(TapGesture().onEnded { Haptics.tap() })
                .accessibilityLabel("Options for \(name)")
                .padding(.bottom, 24).padding(.trailing, 22)
            }
        }
        .modifier(HomeGlassCard(online: availability != .unreachable && availability != .pairingRequired))
    }
    @ViewBuilder private func macOptions(_ device: SavedDevice) -> some View {
        Button("Restart Helper", systemImage: "arrow.clockwise") { restartingMac = device }
            .disabled(client.restartingAddress != nil)
        Divider()
        Button("Rename", systemImage: "pencil") { editedName = device.name; renaming = device }
        Button("Forget Mac", systemImage: "trash", role: .destructive) { forgetting = device }
    }
    private var desktop: some View {
        ZStack(alignment: .topTrailing) {
            HingeObserver { client.hingeChanged(partiallyOpen: $0, angle: $1) }
                .frame(width: 0, height: 0).allowsHitTesting(false).accessibilityHidden(true)
                .onChange(of: client.halfFoldActive) { _, _ in client.halfFoldLayoutChanged() }
                .onAppear { client.halfFoldLayoutChanged() }
            PortraitWorkspace(client: client)
                .overlay {
                    // Fold/unfold: one clean cover while rotation, layout and the Mac's new display size settle.
                    if let transition = client.laptopTransition {
                        ZStack {
                            Color.black
                            // Upper half of the screen: that is the part you can read while the phone is folded.
                            GeometryReader { geometry in
                                // Sideways: Preparing and the turn prompt sit centered in the right half, the part you can read
                                // when folded. Upright: the upper half. The two messages cross-fade in place; nothing slides or tilts.
                                let sideways = geometry.size.width > geometry.size.height
                                let rightHalf = transition == .entering && (client.laptopNeedsRotation || sideways)
                                let width = min(rightHalf ? geometry.size.width / 2 - 40 : geometry.size.width - 40, 420)
                                let center = CGPoint(x: rightHalf ? geometry.size.width * 0.75 : geometry.size.width / 2,
                                                     y: rightHalf ? geometry.size.height / 2 : geometry.size.height * 0.25)
                                ZStack {
                                    if client.laptopNeedsRotation {
                                        TurnToPortraitPrompt().transition(.opacity)
                                    } else {
                                        LaptopTransitionStatus(transition: transition).transition(.opacity)
                                    }
                                }
                                .animation(.easeInOut(duration: 0.35), value: client.laptopNeedsRotation)
                                .frame(width: width)
                                .position(center)
                            }
                        }
                        .ignoresSafeArea()
                        .transition(.opacity)
                        .accessibilityElement(children: .combine)
                    }
                }
                .animation(.easeInOut(duration: 0.28), value: client.laptopTransition)
                .overlay {
                    // Turned: one clean cover while the Mac switches its display and its new picture arrives.
                    if client.orientationCover {
                        ZStack {
                            Color.black
                            VStack(spacing: 14) {
                                Image(systemName: UIDevice.current.userInterfaceIdiom == .phone
                                      ? (client.interfaceIsPortrait ? "iphone" : "iphone.landscape")
                                      : (client.interfaceIsPortrait ? "ipad" : "ipad.landscape"))
                                    .font(.system(size: 46, weight: .light)).frame(height: 56)
                                Text(client.interfaceIsPortrait ? "Switching to portrait" : "Switching to landscape").font(.headline)
                                ProgressView()
                            }.foregroundStyle(.white)
                        }
                        .ignoresSafeArea().transition(.opacity).accessibilityElement(children: .combine)
                    }
                }
                .animation(.easeInOut(duration: 0.28), value: client.orientationCover)
                .onGeometryChange(for: Bool.self) { $0.size.width > $0.size.height } action: { _ in client.windowOrientationChanged() }
                .overlay {
                    if !client.desktopSettled {
                        ProgressView("Preparing desktop…").padding(24)
                            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 20))
                            .allowsHitTesting(false)
                    }
                }
            if client.controlsVisible {
                SessionControlBar(client: client, showSettings: { client.settingsVisible = true })
                    .onHover { controlsHovered = $0 }
                    .padding(16)
                    // iPhone: a touch more room from the top and right edges.
                    .padding(.top, 8)
                    .padding(.trailing, 8)
                    .transition(.opacity)
            }
            if let coach {
                // The first question has to be answered, so it takes the middle and blurs the Mac behind it.
                // Later tips ask for taps on the screen, so they stay at the top and block nothing.
                if coach == .mode {
                    Rectangle().fill(.ultraThinMaterial)
                        .overlay(Color.black.opacity(0.25))
                        .ignoresSafeArea()
                        .contentShape(Rectangle())
                        .onTapGesture {}
                        .accessibilityHidden(true)
                        .transition(.opacity)
                }
                FirstConnectCoach(phase: coach, hasKeyboard: client.keyboardConnected, choose: { mode in
                    client.touchMode = mode
                    UISelectionFeedbackGenerator().selectionChanged()
                    withAnimation(.easeOut(duration: 0.25)) { self.coach = .tryIt }
                }, skip: {
                    if coach == .keyboard { keyboardCoachDone = true } else if coach != .reminder { finishFirstGuide() }
                    withAnimation(.easeOut(duration: 0.25)) { self.coach = nil }
                }, neverAgain: {
                    coachNever = true; coachRemindersLeft = 0
                    withAnimation(.easeOut(duration: 0.25)) { self.coach = nil }
                })
                .padding(.top, coach == .mode ? 0 : 60).padding(.horizontal, 20)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: coach == .mode ? .center : .top)
                .transition(.opacity.combined(with: .move(edge: .top)))
            }
            if !client.fileStatus.isEmpty {
                VStack { Spacer(); Text(client.fileStatus).font(.callout).padding(14)
                    .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16)) }
                    .frame(maxWidth: 360).padding(20).allowsHitTesting(false)
            }
        }
        .ignoresSafeArea(.all, edges: client.portraitWorkspaceActive ? .all : [])
        .onChange(of: client.connected) { _, connected in if !connected { tipShownThisSession = false; coach = nil } }
        .task(id: client.desktopSettled) {
            guard client.desktopSettled else { return }
            do { try await Task.sleep(for: .milliseconds(900)) } catch { return }
            guard client.connected, coach == nil else { return }
            if !coachDone { startCoach(.mode) }
            else if client.keyboardConnected && !keyboardCoachDone { startCoach(.keyboard) }
            else if !coachNever && coachRemindersLeft > 0 && !tipShownThisSession {
                coachRemindersLeft -= 1; tipShownThisSession = true
                startCoach(.reminder)
            }
        }
        .onChange(of: client.keyboardConnected) { _, attached in
            guard attached, client.connected, client.desktopSettled, coach == nil, coachDone, !keyboardCoachDone else { return }
            startCoach(.keyboard)
        }
        .onChange(of: client.controlsVisible) { _, visible in
            guard visible, client.connected else { return }
            if coach == .reminder { withAnimation(.easeOut(duration: 0.25)) { coach = nil }; return }
            guard coach == .tryIt || coach == .keyboard else { return }
            if coach == .keyboard { keyboardCoachDone = true } else { finishFirstGuide() }
            UINotificationFeedbackGenerator().notificationOccurred(.success)
            withAnimation(.easeOut(duration: 0.25)) { coach = .done }
        }
        .task(id: coach) {
            if coach == .reminder {
                do { try await Task.sleep(for: .seconds(9)) } catch { return }
                withAnimation(.easeOut(duration: 0.25)) { coach = nil }
                return
            }
            guard coach == .done else { return }
            do { try await Task.sleep(for: .seconds(6)) } catch { return }
            withAnimation(.easeOut(duration: 0.25)) { coach = nil }
            guard client.connected, client.keyboardConnected, !keyboardCoachDone else { return }
            do { try await Task.sleep(for: .milliseconds(700)) } catch { return }
            guard client.connected, coach == nil else { return }
            startCoach(.keyboard)
        }
        .overlay(alignment: .top) {
            if !client.screenshotNotice.isEmpty {
                Label(client.screenshotNotice, systemImage: client.screenshotSucceeded ? "checkmark.viewfinder" : "exclamationmark.triangle")
                    .font(.callout.weight(.medium))
                    .padding(.horizontal,18).padding(.vertical,12)
                    .modifier(RemoteGlass(shape:.capsule)).padding(.top,24)
                    .allowsHitTesting(false)
                    .transition(.opacity.combined(with:.scale(scale:0.92,anchor:.top)))
            }
        }
        .animation(.spring(response:0.3,dampingFraction:0.85),value:client.screenshotNotice)
        .overlay {
            if client.phoneMacKeyboardPresented {
                GeometryReader { geometry in
                    let isPad = UIDevice.current.userInterfaceIdiom == .pad
                    let baseHeight = isPad ? min(285, max(104, geometry.size.height * 0.38)) : min(240, max(104, geometry.size.height * 0.34))
                    let extensionHeight = (baseHeight - 9) / 2
                    FullMacKeyboard(client: client, compactBaseHeight: baseHeight, onFunctionPageChanged: { expanded in
                        withAnimation(reduceKeyboardMotion ? nil : .easeInOut(duration: 0.22)) {
                            phoneFunctionRowsVisible = expanded
                        }
                    }, onDictation: toggleKeyboardDictation, dictationRecording: keyboardDictation.recording)
                        .frame(height: baseHeight + FullMacKeyboard.KeyboardDeck.compactBottomLift + (phoneFunctionRowsVisible ? extensionHeight : 0))
                        .onDisappear {
                            phoneFunctionRowsVisible = false
                            keyboardDictation.cancel()
                        }
                        .onChange(of: client.fullMacKeyboardActive) { _, active in
                            if !active { keyboardDictation.cancel() }
                        }
                        .background(.regularMaterial)
                        .clipShape(UnevenRoundedRectangle(bottomLeadingRadius: 20, bottomTrailingRadius: 20))
                        .overlay(alignment: .top) {
                            let status = keyboardDictationNotice.isEmpty ? keyboardDictation.status : keyboardDictationNotice
                            if !status.isEmpty {
                                Text(status)
                                    .font(.footnote)
                                    .padding(8)
                                    .modifier(RemoteGlass(shape: .capsule))
                                    .alignmentGuide(.top) { $0[.bottom] + 8 }
                                    .allowsHitTesting(false)
                            }
                        }
                        .task(id: keyboardDictationNotice) {
                            let notice = keyboardDictationNotice
                            guard !notice.isEmpty else { return }
                            do { try await Task.sleep(for: .seconds(4)) } catch { return }
                            keyboardDictationNotice = ""
                        }
                        .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: {
                            client.reportPhoneMacKeyboardFrame($0)
                        }
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
                    if showShortcutRow && !client.halfFoldActive {
                        // Level with the voice and keyboard buttons, between them, and rising with the fn rows.
                        let keyboardHeight = baseHeight + FullMacKeyboard.KeyboardDeck.compactBottomLift + (phoneFunctionRowsVisible ? extensionHeight : 0)
                        MacShortcutStrip(client: client)
                            .frame(height: 44)
                            // Room for the round buttons; Drop Box sits to the left of the keyboard button.
                            .padding(.leading, 72)
                            .padding(.trailing, client.filesAvailable ? 128 : 72)
                            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
                            .padding(.bottom, keyboardHeight + 8)
                    }
                }
                .ignoresSafeArea(.container, edges: .bottom)
            }
        }
        .overlay {
            // With a physical keyboard on iPad no on-screen keyboard button is shown.
            if coach != .mode && client.floatingKeyboardAvailable && !(client.keyboardConnected && UIDevice.current.userInterfaceIdiom != .phone) {
                FloatingSessionKeyboard(client: client)
                    .ignoresSafeArea(.container, edges: [.bottom, .trailing])
            }
        }
        .overlay {
            // iPhone: a round voice button level with the keyboard button, on the left edge.
            if !client.halfFoldActive && !client.portraitWorkspaceActive && !client.keyboardConnected && client.textFocus.editable && client.textEntryMode == nil {
                GeometryReader { geometry in
                    let margin: CGFloat = 36 // Same geometry as the keyboard button.
                    // Edge padding mirrors the keyboard button's distance from the right edge.
                    let edge = 12 + (1 - min(1, max(0, floatingKeyboardX))) * max(1, geometry.size.width - margin * 2)
                    let leading = 24 + min(48, max(12, edge)) + 8 // button radius + padding
                    let height = max(1, geometry.size.height - margin * 2)
                    // With a keyboard open the keyboard button docks above it; follow that same row.
                    let frame = geometry.frame(in: .global)
                    let keyboardRect = client.phoneKeyboardFrameInWindow?.intersection(frame)
                    let dockedY: CGFloat? = keyboardRect.flatMap { rect -> CGFloat? in
                        guard !rect.isNull, !rect.isEmpty else { return nil }
                        return min(height, max(0, rect.minY - frame.minY - margin - 32))
                    }
                    let rowY = margin + (dockedY ?? min(1, max(0, floatingKeyboardY)) * height)
                    Button { Haptics.press(); client.openTextEntry(.voice) } label: {
                        Image(systemName: "mic").font(.system(size: 19, weight: .medium))
                            .frame(width: 48, height: 48).modifier(RemoteGlass(shape: .capsule))
                            .contentShape(Capsule())
                    }
                    .buttonStyle(.plain).accessibilityLabel("Voice")
                    .position(x: leading - 8, y: rowY)
                    .animation(reduceKeyboardMotion ? nil : .easeInOut(duration: 0.24), value: dockedY)
                }
                .ignoresSafeArea(.container, edges: [.bottom, .trailing])
            }
        }
        .overlay(alignment: .bottomTrailing) {
            if UIDevice.current.userInterfaceIdiom != .phone && client.pencilMode && !client.floatingKeyboardPresented && !client.portraitWorkspaceActive && !client.keyboardConnected && client.textFocus.editable && client.textEntryMode == nil {
                HStack(spacing: 4) {
                    Button("Scribble", systemImage: "pencil.tip") { client.openTextEntry(.scribble) }
                }.buttonStyle(.borderless).controlSize(.large).padding(12)
                    .modifier(RemoteGlass(shape: .capsule)).padding(20)
            }
        }
        .overlay {
            if client.floatingKeyboardPresented && !client.phoneMacKeyboardPresented {
                PortraitKeyboardHost(client: client)
                    .frame(width: 1, height: 1).allowsHitTesting(false).accessibilityHidden(true)
            } else if client.textEntryMode == .keyboard && client.hostSupportsLiveText {
                DirectMacKeyboard(client: client).id(client.textEntryTarget)
            } else if client.directPencilWriting {
                if !client.liveKeyboardError.isEmpty {
                    VStack { Spacer(); Text(client.liveKeyboardError).font(.caption)
                        .padding(12).background(.regularMaterial, in: Capsule()).padding(20) }
                }
            } else if let mode = client.textEntryMode, mode != .voice, !client.portraitWorkspaceActive {
                FloatingWritingPanel(client: client, mode: mode).id(mode)
            }
        }
        .overlay(alignment: .trailing) {
            if client.dropBoxPanelVisible {
                ZStack(alignment: .trailing) {
                    // Consume the dismissal touch instead of forwarding it to the remote desktop.
                    Color.clear.contentShape(Rectangle()).ignoresSafeArea()
                        .onTapGesture { client.dropBoxPanelVisible = false }
                        .accessibilityLabel("Dismiss Drop Box")
                        .accessibilityAddTraits(.isButton)
                    DropBoxPanel(client: client, upload: client.uploads)
                        .padding(.trailing, 16).padding(.top, 76).padding(.bottom, 16)
                        .transition(.move(edge: .trailing).combined(with: .opacity))
                }
                .transition(.opacity)
            }
        }
        .ignoresSafeArea(.keyboard, edges: .bottom)
        .animation(.spring(response: 0.36, dampingFraction: 0.9), value: client.dropBoxPanelVisible)
        .defersSystemGestures(on: .all)
        .persistentSystemOverlays(.automatic).statusBarHidden(true)
    }
}

/// Reports whether the hinge is at a laptop-like angle (iOS 27.1 and later; always false before that).
private struct HingeObserver: UIViewRepresentable {
    var changed: (Bool, Double) -> Void
    func makeUIView(context: Context) -> UIView {
        let view = UIView(); view.isUserInteractionEnabled = false
        if #available(iOS 27.1, *) {
            view.addInteraction(UIHingeInteraction { _, update in
                let partly = update.hinge?.status == .partiallyOpen
                let angle = Double(update.hinge?.angle ?? 0)
                Task { @MainActor in changed(partly, angle) }
            })
        }
        return view
    }
    func updateUIView(_ view: UIView, context: Context) {}
}

/// One Touch Bar style shortcut: a Mac key chord sent through the same route as the on-screen keyboard.
struct MacShortcut: Identifiable {
    let id: String, symbol: String, modifiers: [Int], key: Int
    /// True for buttons that belong to the app in front on the Mac (shown after the general set, in the accent colour).
    var contextual = false
    private static let cmd = [227], shiftCmd = [225, 227], optCmd = [226, 227], ctrl = [224]
    private static func app(_ id: String, _ symbol: String, _ modifiers: [Int], _ key: Int) -> MacShortcut {
        MacShortcut(id: id, symbol: symbol, modifiers: modifiers, key: key, contextual: true)
    }
    /// A name for the set an app gets, so views can tell when it changed.
    static func setName(for bundle: String?) -> String {
        guard let bundle else { return "general" }
        switch bundle {
        case "com.apple.Safari", "com.google.Chrome", "company.thebrowser.Browser", "org.mozilla.firefox", "com.brave.Browser", "com.microsoft.edgemac": return "browser"
        case "com.apple.finder": return "finder"
        case "com.apple.mail": return "mail"
        case "com.apple.MobileSMS": return "messages"
        case "com.apple.Notes": return "notes"
        case "com.apple.Terminal", "com.googlecode.iterm2": return "terminal"
        case "com.apple.dt.Xcode": return "xcode"
        default: return "general"
        }
    }
    static func contextual(for bundle: String?) -> [MacShortcut] {
        switch setName(for: bundle) {
        case "browser": return [
            app("Back", "chevron.backward", cmd, 47), app("Forward", "chevron.forward", cmd, 48),
            app("New Tab", "plus.square.on.square", cmd, 23), app("Close Tab", "xmark", cmd, 26),
            app("Reopen Closed Tab", "arrow.uturn.backward.circle", shiftCmd, 23),
            app("Reload", "arrow.clockwise", cmd, 21), app("Address Bar", "link", cmd, 15)]
        case "finder": return [
            app("New Folder", "folder.badge.plus", shiftCmd, 17), app("Get Info", "info.circle", cmd, 12),
            app("Quick Look", "eye", [], 44), app("Duplicate", "plus.rectangle.on.rectangle", cmd, 7),
            app("Go to Folder", "arrow.right.circle", shiftCmd, 10), app("Show Hidden Files", "eye.slash", shiftCmd, 55),
            app("Move to Trash", "trash", cmd, 42)]
        case "mail": return [
            app("New Message", "square.and.pencil", cmd, 17), app("Reply", "arrowshape.turn.up.left", cmd, 21),
            app("Reply All", "arrowshape.turn.up.left.2", shiftCmd, 21), app("Forward", "arrowshape.turn.up.right", shiftCmd, 9),
            app("Archive", "archivebox", [224, 227], 4), app("Delete", "trash", cmd, 42),
            app("Get Mail", "arrow.down.circle", shiftCmd, 17)]
        case "messages": return [
            app("New Message", "square.and.pencil", cmd, 17), app("Search", "magnifyingglass", cmd, 9),
            app("Details", "info.circle", cmd, 12), app("Previous Conversation", "chevron.up", [224, 225], 43),
            app("Next Conversation", "chevron.down", ctrl, 43)]
        case "notes": return [
            app("New Note", "square.and.pencil", cmd, 17), app("Checklist", "checklist", shiftCmd, 15),
            app("Bold", "bold", cmd, 5), app("Italic", "italic", cmd, 12),
            app("Table", "tablecells", optCmd, 23), app("Search Notes", "magnifyingglass", optCmd, 9)]
        case "terminal": return [
            app("Tab Key", "arrow.right.to.line", [], 43), app("Escape", "escape", [], 41),
            app("Interrupt", "stop.circle", ctrl, 6), app("Clear", "text.badge.xmark", cmd, 14),
            app("New Tab", "plus.square.on.square", cmd, 23), app("Close Tab", "xmark", cmd, 26),
            app("Previous Tab", "chevron.left", shiftCmd, 47), app("Next Tab", "chevron.right", shiftCmd, 48)]
        case "xcode": return [
            app("Build", "hammer", cmd, 5), app("Run", "play.fill", cmd, 21), app("Stop", "stop.fill", cmd, 55),
            app("Test", "checkmark.diamond", cmd, 24), app("Open Quickly", "magnifyingglass", shiftCmd, 18),
            app("Navigator", "sidebar.left", cmd, 39), app("Debug Area", "rectangle.bottomthird.inset.filled", shiftCmd, 28)]
        default: return []
        }
    }
    /// The general set first, always in the same place; the front app's own buttons follow on the right.
    static func set(for bundle: String?) -> [MacShortcut] { all + contextual(for: bundle) }
    static let modifierBits: [Int: UInt] = [224: 1<<18, 225: 1<<17, 226: 1<<19, 227: 1<<20]
    static let all: [MacShortcut] = [
        .init(id: "Mission Control", symbol: "rectangle.3.group", modifiers: [224], key: 82),
        .init(id: "Previous Desktop", symbol: "chevron.left.2", modifiers: [224], key: 80),
        .init(id: "Next Desktop", symbol: "chevron.right.2", modifiers: [224], key: 79),
        .init(id: "Spotlight", symbol: "magnifyingglass", modifiers: [227], key: 44),
        .init(id: "Switch App", symbol: "square.on.square", modifiers: [227], key: 43),
        .init(id: "Emoji", symbol: "face.smiling", modifiers: [224, 227], key: 44),
        .init(id: "Undo", symbol: "arrow.uturn.backward", modifiers: [227], key: 29),
        .init(id: "Redo", symbol: "arrow.uturn.forward", modifiers: [225, 227], key: 29),
        .init(id: "Cut", symbol: "scissors", modifiers: [227], key: 27),
        .init(id: "Copy", symbol: "doc.on.doc", modifiers: [227], key: 6),
        .init(id: "Paste", symbol: "doc.on.clipboard", modifiers: [227], key: 25),
        .init(id: "Select All", symbol: "checkmark.rectangle", modifiers: [227], key: 4),
        .init(id: "Screenshot Options", symbol: "camera.viewfinder", modifiers: [225, 227], key: 34),
    ]
    @MainActor func send(through client: ClientModel) { client.sendShortcut(modifiers: modifiers, key: key) }
}

/// Touch Bar style shortcut buttons in a sideways-scrolling row.
private struct MacShortcutStrip: View {
    @ObservedObject var client: ClientModel
    @State private var contentWidth: CGFloat = 0
    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 2) {
                ForEach(MacShortcut.set(for: client.frontAppBundle)) { shortcut in
                    if shortcut.contextual && shortcut.id == MacShortcut.contextual(for: client.frontAppBundle).first?.id {
                        Divider().frame(height: 22).overlay(Color.white.opacity(0.3)).padding(.horizontal, 4)
                    }
                    Button { Haptics.tap(); shortcut.send(through: client) } label: {
                        Image(systemName: shortcut.symbol).font(.system(size: 17, weight: .medium))
                            .frame(width: 44, height: 40).contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(shortcut.contextual ? Color.accentColor : .white)
                    .accessibilityLabel(shortcut.id)
                }
            }
            .padding(.horizontal, 8)
            .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { contentWidth = $0 }
        }
        // One clean glass pill behind all the buttons, hugging them and centered when they fit.
        .frame(maxWidth: contentWidth > 0 ? contentWidth : nil)
        .frame(height: 44)
        .modifier(RemoteGlass(shape: .capsule))
        .clipShape(Capsule())
    }
}

/// "Turn your phone to portrait": a phone that swings upright and back. Only this icon ever rotates.
private struct TurnToPortraitPrompt: View {
    @State private var angle = 90.0
    var body: some View {
        VStack(spacing: 14) {
            Image(systemName: "iphone").font(.system(size: 46, weight: .light))
                .rotationEffect(.degrees(angle)).frame(height: 56)
            Text("Turn your phone to portrait").font(.title3.weight(.semibold))
            Text("The laptop layout needs the phone upright.").font(.subheadline).foregroundStyle(.white.opacity(0.7))
        }
        .multilineTextAlignment(.center).foregroundStyle(.white)
        .onAppear { angle = 90; withAnimation(.easeInOut(duration: 1.1).repeatForever(autoreverses: true)) { angle = 0 } }
    }
}

/// "Preparing laptop layout" / "Restoring layout": a still icon that never rotates, and a spinner.
private struct LaptopTransitionStatus: View {
    let transition: ClientModel.LaptopTransition
    var body: some View {
        VStack(spacing: 14) {
            Image(systemName: transition == .entering ? "laptopcomputer" : "iphone")
                .font(.system(size: 46, weight: .light)).frame(height: 56)
            Text(transition == .entering ? "Preparing laptop layout" : "Restoring layout").font(.headline)
            ProgressView()
        }
        .multilineTextAlignment(.center).foregroundStyle(.white)
    }
}

/// Lower half of a half-folded Duo: the whole half is a multitouch trackpad. A round button at the bottom right
/// brings up the regular Mac keyboard, anchored to the bottom edge. One row above the keyboard holds the voice
/// button (left), Touch Bar style shortcuts (middle) and that button (right); the trackpad stays live around them.
private struct HalfFoldLowerHalf: View {
    @ObservedObject var client: ClientModel
    @State private var keyboardShown = false
    @State private var functionRows = false
    var body: some View {
        GeometryReader { geometry in
            let base = min(300, max(140, geometry.size.height * 0.58))
            let extra = (base - 9) / 2
            let keyboardHeight = base + FullMacKeyboard.KeyboardDeck.compactBottomLift + (functionRows ? extra : 0)
            ZStack(alignment: .bottom) {
                PortraitTouchSurface(client: client)
                if keyboardShown {
                    FullMacKeyboard(client: client, compactBaseHeight: base, onFunctionPageChanged: { expanded in
                        withAnimation(.snappy(duration: 0.2)) { functionRows = expanded }
                    })
                    .frame(height: keyboardHeight)
                    .background(.regularMaterial)
                    .transition(.move(edge: .bottom))
                }
                HStack(spacing: 10) {
                    if client.textFocus.editable {
                        Button { Haptics.press(); client.openTextEntry(.voice) } label: {
                            Image(systemName: "mic").font(.system(size: 19, weight: .medium))
                                .frame(width: 48, height: 48).background(.regularMaterial, in: Circle())
                        }
                        .accessibilityLabel("Voice")
                    }
                    if keyboardShown {
                        MacShortcutStrip(client: client)
                        .transition(.opacity)
                    } else {
                        Spacer(minLength: 0)
                    }
                    Button {
                        Haptics.tap()
                        withAnimation(.snappy(duration: 0.22)) { keyboardShown.toggle(); if !keyboardShown { functionRows = false } }
                    } label: {
                        Image(systemName: keyboardShown ? "rectangle.and.hand.point.up.left" : "keyboard")
                            .font(.system(size: 20, weight: .medium))
                            .frame(width: 48, height: 48).background(.regularMaterial, in: Circle())
                    }
                    .accessibilityLabel(keyboardShown ? "Show trackpad only" : "Show keyboard")
                }
                .foregroundStyle(.white)
                .padding(.horizontal, 12)
                // Slides up with the keyboard, and again when the function rows open.
                .padding(.bottom, (keyboardShown ? keyboardHeight : 0) + 12)
            }
        }
        .background(Color.black)
        .clipped()
        // The strip's icons are white, so the trackpad and keys behind them stay dark in Light Mode too.
        .environment(\.colorScheme, .dark)
        #if DEBUG && targetEnvironment(simulator)
        // Screenshots show the Mac keyboard up, except in the trackpad scene.
        .onAppear {
            let arguments = ProcessInfo.processInfo.arguments
            if arguments.contains("--demo") { keyboardShown = !arguments.contains("trackpad") }
        }
        #endif
    }
}

private struct PortraitWorkspace: View {
    @ObservedObject var client: ClientModel
    // Reserve six comfortable rows, shared by every input choice to prevent switching jumps.
    @State private var keyboardHeight: CGFloat = 420
    @State private var dockCalibrated = false
    var body: some View {
        VStack(spacing: 0) {
            GeometryReader { geometry in
                RemoteCanvas(client: client)
                    .onAppear { if UIDevice.current.userInterfaceIdiom == .pad { client.reportPortraitViewport(geometry.size) } }
                    .onChange(of: geometry.size) { _, size in
                        if UIDevice.current.userInterfaceIdiom == .pad { client.reportPortraitViewport(size) }
                    }
                    .onChange(of: client.portraitWorkspaceActive) { _, _ in client.reportPortraitViewport(geometry.size) }
            }
            if client.portraitWorkspaceActive {
                HStack(spacing: 16) {
                    Text(client.portraitKeyboardStatus.isEmpty ? "iPad Portrait Mode" : client.portraitKeyboardStatus)
                        .font(.footnote).foregroundStyle(.secondary).lineLimit(1)
                    Spacer(minLength: 0)
                    Picker("Input", selection: $client.portraitInput) {
                        Label("Keyboard", systemImage: "keyboard").tag("keyboard")
                        Label("Trackpad", systemImage: "hand.draw").tag("trackpad")
                        Text("Full Keyboard").tag("full").disabled(!client.hostSupportsFullKeyboard)
                    }.pickerStyle(.segmented).frame(width: 430)
                }.padding(.horizontal, 16).padding(.vertical, 10)
                    .background(.regularMaterial)
                ZStack {
                    PortraitTouchSurface(client: client)
                        .opacity(client.portraitInput == "trackpad" ? 1 : 0)
                        .allowsHitTesting(client.portraitInput == "trackpad")
                        .accessibilityHidden(client.portraitInput != "trackpad")
                    FullMacKeyboard(client: client)
                        .opacity(client.portraitInput == "full" ? 1 : 0)
                        .allowsHitTesting(client.portraitInput == "full")
                        .accessibilityHidden(client.portraitInput != "full")
                    if client.portraitInput == "trackpad" {
                        VStack { Spacer(); Text("Move · Tap to click · Two-finger scroll · Pinch to zoom")
                            .font(.footnote).foregroundStyle(.secondary).padding(20) }.allowsHitTesting(false)
                    }
                }
                .frame(height: keyboardHeight).clipped()
                .animation(.easeInOut(duration: 0.18), value: client.portraitInput)
            } else if client.halfFoldActive {
                // Half-folded Duo: the desktop keeps the top half; the lower half has the keyboard over a trackpad.
                HalfFoldLowerHalf(client: client)
                    .containerRelativeFrame(.vertical) { height, _ in height / 2 }
            }
        }
        .background(Color.black)
        .ignoresSafeArea(.container)
        .ignoresSafeArea(.keyboard)
        .overlay(alignment: .bottomLeading) {
            if client.portraitWorkspaceActive {
                PortraitKeyboardHost(client: client).frame(width: 1, height: 1).allowsHitTesting(false).accessibilityHidden(true)
            }
        }
        .onChange(of: client.portraitInput) { _, _ in dockCalibrated = true; client.refreshPortraitInput() }
        .onChange(of: client.portraitWorkspaceActive) { _, active in if !active { dockCalibrated = false } }
        .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardDidShowNotification)) { notification in
            guard client.portraitKeyboardActive, !dockCalibrated, let rect = notification.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? CGRect,
                  rect.height > 160, rect.width > UIScreen.main.bounds.width * 0.7,
                  rect.minY < UIScreen.main.bounds.height else { return }
            let height = min(500,max(420,rect.height.rounded()))
            if keyboardHeight != height { client.invalidatePortraitViewport(); keyboardHeight = height }
            dockCalibrated = true
        }
    }
}

private struct AddMacView: View {
    @ObservedObject var client: ClientModel
    @Environment(\.dismiss) private var dismiss
    @State private var scanning = false
    @State private var scannedPairing: MacPairingQR?
    // Starts empty: this sheet is for adding another Mac, not for showing the one already saved.
    @State private var newAddress = ""
    @State private var newCode = ""
    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Button("Scan to Add Mac",systemImage:"qrcode.viewfinder") { scanning = true }
                } footer: { Text("Show the pairing QR code on your Mac. Use Tailscale, or the same Wi-Fi at home.") }

                Section {
                    TextField("Mac address", text: $newAddress)
                        .textInputAutocapitalization(.never).autocorrectionDisabled().keyboardType(.URL)
                    SecureField("Pairing code", text: $newCode)
                        .textInputAutocapitalization(.never).autocorrectionDisabled()
                } header: { Text("Enter Manually") } footer: {
                    Text("Enter the address and pairing code shown in Mac Mirroring on your Mac. Use its Tailscale address, or turn on local network in the Mac settings.")
                }
            }
            .navigationTitle("Add Mac").navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Connect") {
                        client.address = newAddress.trimmingCharacters(in: .whitespacesAndNewlines)
                        client.code = newCode.trimmingCharacters(in: .whitespacesAndNewlines)
                        dismiss(); client.connect()
                    }
                    .fontWeight(.semibold)
                    .disabled(newAddress.trimmingCharacters(in: .whitespaces).isEmpty || newCode.trimmingCharacters(in: .whitespaces).isEmpty || client.connecting)
                }
            }
        }
        .fullScreenCover(isPresented:$scanning,onDismiss:{
            guard let payload = scannedPairing else { return }
            scannedPairing = nil
            client.useExperimentHost = true // QR version1 identifies the current49734 helper.
            client.address = payload.address
            client.loadSavedPairing()
            client.code = payload.code
            if payload.local != nil || payload.lan != nil { client.pendingRoutes[payload.address] = (payload.local, payload.lan) }
            dismiss()
            client.connect()
        }) {
            NavigationStack {
                MacPairingScanner { payload in scannedPairing = payload; scanning = false }
                    .ignoresSafeArea(edges:.bottom)
                    .navigationTitle("Scan Mac QR Code").navigationBarTitleDisplayMode(.inline)
                    .toolbar { ToolbarItem(placement:.cancellationAction) { Button("Cancel") { scanning = false } } }
            }
        }
        .presentationDetents([.medium, .large])
    }
}

private struct FloatingSessionKeyboard: View {
    @ObservedObject var client: ClientModel
    @AppStorage("FloatingKeyboardX") private var x = 1.0
    @AppStorage("FloatingKeyboardY") private var y = 1.0
    @GestureState private var drag = CGSize.zero
    @State private var openPosition: CGPoint?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        GeometryReader { geometry in
            let margin: CGFloat = 36 // 24-point button radius plus 12 points of edge padding.
            let width = max(1, geometry.size.width - margin * 2)
            let height = max(1, geometry.size.height - margin * 2)
            let frame = geometry.frame(in: .global)
            let keyboard = client.phoneKeyboardFrameInWindow?.intersection(frame)
            let dock = keyboard.flatMap { rect -> CGPoint? in
                guard !rect.isNull, !rect.isEmpty else { return nil }
                let deleteCenter = rect.maxX - max(24, rect.width / 29)
                return CGPoint(x: min(width, max(0, deleteCenter - frame.minX - margin)),
                               y: min(height, max(0, rect.minY - frame.minY - margin - 32)))
            }
            let limit = dock?.y ?? height
            let stored = dock == nil ? CGPoint(x: x, y: y) : openPosition
            let resting = stored.map { CGPoint(x: $0.x * width, y: min(limit, $0.y * height)) }
                ?? dock ?? CGPoint(x: x * width, y: y * height)
            // The camera sits in the display on a closed Duo; keep both buttons out from under it.
            let centerX = margin + min(width, max(0, resting.x + drag.width))
            let side: CGFloat = centerX < 110 ? 56 : -56
            let rowY = clearOfCamera(y: margin + min(limit, max(0, resting.y + drag.height)),
                                     centers: client.filesAvailable ? [centerX, centerX + side] : [centerX], in: geometry)
            let label = client.floatingKeyboardPresented ? "Hide keyboard" : "Show keyboard"
            Image(systemName: client.floatingKeyboardPresented ? "keyboard.chevron.compact.down" : "keyboard")
                .frame(width: 48, height: 48)
                .modifier(RemoteGlass(shape: .capsule))
                .contentShape(Capsule())
                .gesture(DragGesture(minimumDistance: 9, coordinateSpace: .global)
                    .exclusively(before: TapGesture())
                    .updating($drag) { value, offset, _ in
                        if case .first(let movement) = value { offset = movement.translation }
                    }
                    .onEnded { value in
                        switch value {
                        case .first(let movement):
                            let position = CGPoint(
                                x: min(width, max(0, resting.x + movement.translation.width)) / width,
                                y: min(limit, max(0, resting.y + movement.translation.height)) / height)
                            if dock != nil { openPosition = position }
                            else { x = position.x; y = position.y }
                        case .second:
                            Haptics.press()
                            client.toggleFloatingKeyboard()
                        }
                    })
                .accessibilityRepresentation {
                    Button(label) { client.toggleFloatingKeyboard() }
                }
                .position(x: centerX, y: rowY)
                .animation(reduceMotion ? nil : .easeInOut(duration: 0.24), value: dock)
            .onChange(of: dock == nil) { _, closed in
                if closed { openPosition = nil }
            }
            if client.filesAvailable {
                // Drop Box sits beside the keyboard button and follows it, on whichever side has room.
                Button { Haptics.press(); client.dropBoxPanelVisible = true } label: {
                    Image(systemName: "tray.and.arrow.up").font(.system(size: 19, weight: .medium))
                        .frame(width: 48, height: 48).modifier(RemoteGlass(shape: .capsule))
                        .contentShape(Capsule())
                }.buttonStyle(.plain).accessibilityLabel("Drop Box")
                    .position(x: centerX + side, y: rowY)
                    .animation(reduceMotion ? nil : .easeInOut(duration: 0.24), value: dock)
            }
        }
    }

    /// Moves the button row above any camera cutout one of its 48-point buttons would sit under.
    private func clearOfCamera(y: CGFloat, centers: [CGFloat], in geometry: GeometryProxy) -> CGFloat {
        guard #available(iOS 27.1, *) else { return y }
        var y = y
        for region in geometry.reservedRegions(kind: .occlusion) {
            let hole = region.frame.insetBy(dx: -6, dy: -6)
            if centers.contains(where: { hole.intersects(CGRect(x: $0 - 24, y: y - 24, width: 48, height: 48)) }) {
                y = max(24, hole.minY - 24)
            }
        }
        return y
    }
}

private struct SessionControlBar: View {
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @ObservedObject var client: ClientModel
    private var vertical: Bool { UIDevice.current.userInterfaceIdiom == .phone && horizontalSizeClass == .regular }
    var showSettings: () -> Void
    var body: some View {
        let layout = vertical ? AnyLayout(VStackLayout(spacing: 2)) : AnyLayout(HStackLayout(spacing: 2))
        layout {
            if UIDevice.current.userInterfaceIdiom != .phone {
            // Pointer lock is for a mouse or trackpad; an iPhone has neither.
            Button {
                client.setPointerLockByUser(!client.lockRequested)
            } label: {
                Image(systemName: client.lockRequested ? "lock.fill" : "lock.open")
                    .frame(width: 48, height: 48).contentShape(Rectangle())
            }.tint(client.lockRequested ? .accentColor : .white)
                .accessibilityLabel(client.lockRequested ? "Unlock pointer" : "Lock pointer")
                .accessibilityValue(client.lockGranted ? "Locked" : client.lockRequested ? "Requested" : "Unlocked")
                .help(client.lockRequested ? "Unlock pointer" : "Lock pointer")
            }
            if UIDevice.current.userInterfaceIdiom == .pad {
            Button { client.setPencilModeByUser(!client.pencilMode) } label: {
                Image(systemName: "pencil.tip").frame(width: 48, height: 48).contentShape(Rectangle())
            }.tint(client.pencilMode ? .accentColor : .white)
                .accessibilityLabel(client.pencilMode ? "Turn Pencil mode off" : "Turn Pencil mode on")
                .accessibilityValue(client.pencilMode ? "On" : "Off")
                .help("Pencil mode")
            }
            if UIDevice.current.userInterfaceIdiom != .phone {
                if vertical { Divider().frame(width: 22) }
                else { Divider().frame(height: 22).padding(.horizontal, 4) }
            }
            Button { client.sessionMenuVisible = true } label: {
                Image(systemName: "ellipsis").rotationEffect(.degrees(vertical ? 90 : 0)).frame(width: 48, height: 48).contentShape(Rectangle())
                    // iPhone: white like the keyboard and mic buttons, not the accent blue.
                    .foregroundStyle(Color.white)
            }
            .accessibilityLabel("Session actions")
            .popover(isPresented: $client.sessionMenuVisible, attachmentAnchor: .rect(.bounds), arrowEdge: vertical ? .trailing : .top) {
                SessionActionsPopover(client: client, showSettings: showSettings)
                    .presentationCompactAdaptation(.popover)
            }

        }.font(.system(size: 19, weight: .medium)).buttonStyle(.borderless)
            // iPhone: just the one round button, the same 48-point circle as the keyboard and mic buttons.
            .padding(UIDevice.current.userInterfaceIdiom == .phone ? 0 : 6).modifier(RemoteGlass(shape: .capsule))
    }
}

/// An explicit presentation survives live diagnostics updates and owns the auto-hide suspension.
private struct SessionActionsPopover: View {
    @ObservedObject var client: ClientModel
    var showSettings: () -> Void
    private func select(_ action: () -> Void) {
        client.sessionMenuVisible = false
        action()
    }
    var body: some View {
        ViewThatFits(in: .vertical) {
            actions.fixedSize(horizontal: false, vertical: true)
            ScrollView { actions }
        }
        .frame(width: 300)
    }
    private var actions: some View {
        VStack(alignment: .leading, spacing: 2) {
            Menu {
                Picker("Touch Mode", selection: $client.touchMode) {
                    Text("Trackpad").tag("trackpad")
                    Text("Touch Laptop").tag("laptop")
                }
            } label: {
                pickerLabel("Touch Mode", icon: "hand.tap",
                            selection: client.touchMode == "laptop" ? "Touch Laptop" : "Trackpad")
            }
            .accessibilityValue(client.touchMode == "laptop" ? "Touch Laptop" : "Trackpad")
            Menu {
                Picker("Video", selection: Binding(get: { client.optimizedVideo }, set: { client.setVideoMode(optimized: $0) })) {
                    Text("Adaptive").tag(true)
                    Text("Full Resolution").tag(false)
                }
            } label: {
                pickerLabel("Video", icon: "sparkles.tv", selection: client.optimizedVideo ? "Adaptive" : "Full Resolution")
            }
            .accessibilityValue(client.optimizedVideo ? "Adaptive" : "Full Resolution")
            if client.hostSupportsRawKeyboard {
                if client.floatingKeyboardEnabled && client.hostSupportsFullKeyboard {
                    Menu {
                        Picker("Keyboard", selection: Binding(
                            get: { client.prefersPhoneMacKeyboard },
                            set: { client.setPhoneMacKeyboardPreferred($0) }
                        )) {
                            Text("iOS Keyboard").tag(false)
                            Text("Mac Keyboard").tag(true)
                        }
                    } label: {
                        pickerLabel("Keyboard", icon: "keyboard",
                                    selection: client.prefersPhoneMacKeyboard ? "Mac Keyboard" : "iOS Keyboard")
                    }
                    .accessibilityValue(client.prefersPhoneMacKeyboard ? "Mac Keyboard" : "iOS Keyboard")
                }
            }
            action("Drop Box", "tray.and.arrow.up") { client.dropBoxPanelVisible = true }
                .disabled(!client.filesAvailable)
            Divider().padding(.vertical, 6)
            action("Settings", "gearshape") { showSettings() }
            action("Connection Details", "info.circle") { client.technicalDetailsVisible = true }
            Divider().padding(.vertical, 6)
            Button(role: .destructive) { select { client.disconnect() } } label: {
                Label("Disconnect", systemImage: "xmark.circle")
                    .frame(maxWidth: .infinity, minHeight: 48, alignment: .leading).padding(.horizontal, 12)
                    .contentShape(Rectangle())
            }
        }.buttonStyle(.plain).font(.body).padding(10)
    }
    private func pickerLabel(_ title: String, icon: String, selection: String) -> some View {
        HStack(spacing: 8) {
            Label(title, systemImage: icon)
            Spacer()
            Text(selection).font(.subheadline).foregroundStyle(.secondary)
            Image(systemName: "chevron.right").font(.caption)
        }
        .frame(minHeight: 48)
        .padding(.horizontal, 12)
        .contentShape(Rectangle())
    }
    private func action(_ title: String, _ icon: String, perform: @escaping () -> Void) -> some View {
        Button { select(perform) } label: {
            Label(title, systemImage: icon)
                .frame(maxWidth: .infinity, minHeight: 48, alignment: .leading).padding(.horizontal, 12)
                .contentShape(Rectangle())
        }
    }
}

private struct RemoteSettingsView: View {
    @ObservedObject var client: ClientModel
    @Environment(\.dismiss) private var dismiss
    @AppStorage(OrientationLock.key) private var orientationLock = ""
    @AppStorage("ShortcutRow") private var shortcutRow = true
    var body: some View {
        NavigationStack {
            List {
                Section {
                    Toggle("Lock Orientation", isOn: Binding(
                        get: { !orientationLock.isEmpty },
                        set: { on in
                            orientationLock = on ? (OrientationLock.currentIsPortrait ? "portrait" : "landscape") : ""
                            OrientationLock.apply()
                        }))
                } header: { Text("Orientation") } footer: {
                    Text(orientationLock.isEmpty
                         ? "Mac Mirroring turns with your \(UIDevice.current.userInterfaceIdiom == .pad ? "iPad" : "iPhone"). Turn this on to keep the orientation it's in now."
                         : "Locked to \(orientationLock == "portrait" ? "portrait" : "landscape") while Mac Mirroring fills the screen. Turn off to follow your \(UIDevice.current.userInterfaceIdiom == .pad ? "iPad" : "iPhone") again.")
                }
                if UIDevice.current.userInterfaceIdiom == .phone {
                    Section {
                        Toggle("Keyboard on Lower Half", isOn: $client.halfFoldLayoutEnabled)
                            .onChange(of: client.halfFoldLayoutEnabled) { _, _ in client.halfFoldLayoutChanged() }
                    } header: { Text("Half-Folded") } footer: {
                        Text("When the Duo is half folded, show the Mac on the top half and the Mac keyboard on the bottom half, in portrait or landscape.")
                    }
                }
                Group {
                    Section {
                        Toggle("Shortcut Row", isOn: $shortcutRow)
                    } header: { Text("Mac Keyboard") } footer: {
                        Text("Show Touch Bar style shortcuts (Mission Control, Spotlight, undo, copy, paste and more) above the Mac keyboard and the iOS keyboard.")
                    }
                }
                Section("Touch Mode") {
                    Picker("Mode", selection: $client.touchMode) {
                        Text("Trackpad").tag("trackpad")
                        Text("Touch Laptop").tag("laptop")
                    }
                    if client.touchMode == "laptop" {
                        Toggle("Taller Mac Menu Bar", isOn: $client.largerTouchMenuBar)
                    }
                    Text(client.touchMode == "laptop"
                         ? "Tap where you want to click. Drag to move windows or select text. Hold still for right-click. Two fingers scroll in the touched area. Turn Pencil Mode off to use fingers."
                         : "Move one finger to move the pointer. Two fingers scroll. Physical keyboard, mouse and trackpad work in either mode.")
                        .font(.footnote).foregroundStyle(.secondary)
                }
                Section("Pinch Zoom") {
                    Picker("Zoom", selection: $client.pinchZoomMode) {
                        Text("Entire Screen").tag("screen")
                        Text("Inside Mac App").tag("app")
                    }.onChange(of: client.pinchZoomMode) { _, _ in client.video?.resetViewport() }
                    Button("Reset Screen Zoom") { client.video?.resetViewport() }
                    Text("Two fingers moving together scroll. Pinch apart or together to zoom. Inside Mac App uses Command–Plus/Minus in apps that support these shortcuts.")
                        .font(.footnote).foregroundStyle(.secondary)
                }
                Section("Experience") {
                    NavigationLink { VideoSettings(client: client) } label: { Label("Video", systemImage: "display") }
                    NavigationLink { AudioSettings(client: client) } label: { Label("Audio", systemImage: "speaker.wave.2") }
                    NavigationLink { InputSettings(client: client) } label: { Label("Mouse & Trackpad", systemImage: "computermouse") }
                    if UIDevice.current.userInterfaceIdiom == .pad {
                    NavigationLink { PencilSettings(client: client) } label: { Label("Apple Pencil", systemImage: "pencil.tip") }
                    }
                }
                Section("Sharing") {
                    NavigationLink { ClipboardSettings(client: client) } label: { Label("Clipboard", systemImage: "doc.on.clipboard") }
                    NavigationLink { PiPSettings(client: client) } label: { Label("Picture in Picture", systemImage: "pip") }
                }
                Section {
                    LabeledContent("Version", value: "\(Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "") (\(Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? ""))")
                    LabeledContent("App", value: "Mac Mirroring")
                    LabeledContent("Release", value: "V3")
                    Text(UIDevice.current.userInterfaceIdiom == .phone
                         ? "Double-tap with three fingers to show or hide session controls and settings. Triple-tap with three fingers takes a screenshot."
                         : "⌘⇧M shows and hides session controls.").font(.footnote).foregroundStyle(.secondary)
                }
                Section {
                    MadeInSanFrancisco()
                        .listRowBackground(Color.clear)
                        .listRowInsets(EdgeInsets())
                }
            }.navigationTitle("Settings").navigationBarTitleDisplayMode(.inline)
                .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
        }.presentationDetents([.large])
    }
}

/// The sign-off at the bottom of Settings, the same one Bare shows on Android: a small Golden Gate Bridge
/// with a car crossing now and then, fog drifting past the towers and two slow waves, over
/// "Made with ❤️ in San Francisco". Drawn at 150 × 56 with Bare's colors and timings; it stands still
/// when Reduce Motion is on.
private struct MadeInSanFrancisco: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var start = Date()
    var body: some View {
        VStack(spacing: 8) {
            TimelineView(.animation(paused: reduceMotion)) { timeline in
                GoldenGateSignOff(time: reduceMotion ? 3 : timeline.date.timeIntervalSince(start))
                    .frame(width: 150, height: 56)
            }
            .accessibilityHidden(true)
            Text("Made with ❤️ in San Francisco")
                .font(.system(size: 14, weight: .medium))
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity)
        .padding(.top, 24).padding(.bottom, 32)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Made with love in San Francisco")
    }
}

private struct GoldenGateSignOff: View {
    var time: Double
    private let orange = Color(hex: 0xC73829), sun = Color(hex: 0xFFD60A)
    private let water = Color(hex: 0x0A84FF), car = Color(hex: 0x30B0C7)
    var body: some View {
        Canvas { context, size in
            let w = size.width, h = size.height
            let deckY = h * 0.66
            let towers = [w * 0.28, w * 0.72]
            let towerTop = h * 0.10

            // A pale sun behind the first tower, breathing a little.
            let pulse = 0.5 + 0.5 * sin(time * 0.8)
            context.fill(Path(ellipseIn: CGRect(x: w * 0.10, y: h * 0.06, width: 22, height: 22)),
                         with: .color(sun.opacity(0.22 + 0.1 * pulse)))

            // Water: two slow waves under the deck.
            for (index, offset) in [h * 0.84, h * 0.93].enumerated() {
                var wave = Path()
                for x in stride(from: 0.0, through: w, by: 2) {
                    let y = offset + sin(x / 9 + time * (1.6 + Double(index) * 0.5) + Double(index)) * 1.4
                    if x == 0 { wave.move(to: CGPoint(x: x, y: y)) } else { wave.addLine(to: CGPoint(x: x, y: y)) }
                }
                context.stroke(wave, with: .color(water.opacity(index == 0 ? 0.45 : 0.28)),
                               style: StrokeStyle(lineWidth: 1.4, lineCap: .round, lineJoin: .round))
            }

            // Main cable and the two side spans.
            var cable = Path()
            cable.move(to: CGPoint(x: 0, y: deckY - 4))
            cable.addQuadCurve(to: CGPoint(x: towers[0], y: towerTop), control: CGPoint(x: towers[0] * 0.55, y: deckY - 4))
            cable.addQuadCurve(to: CGPoint(x: towers[1], y: towerTop), control: CGPoint(x: w / 2, y: deckY - 2))
            cable.addQuadCurve(to: CGPoint(x: w, y: deckY - 4), control: CGPoint(x: towers[1] + (w - towers[1]) * 0.45, y: deckY - 4))
            context.stroke(cable, with: .color(orange), style: StrokeStyle(lineWidth: 1.6, lineCap: .round, lineJoin: .round))

            // Hangers between the towers, from the cable down to the deck.
            for x in stride(from: towers[0] + 6, through: towers[1] - 6, by: 6) {
                let t = (x - towers[0]) / (towers[1] - towers[0])
                let cableY = towerTop + 2 * t * (1 - t) * (deckY - 2 - towerTop)
                var hanger = Path()
                hanger.move(to: CGPoint(x: x, y: cableY + 1)); hanger.addLine(to: CGPoint(x: x, y: deckY))
                context.stroke(hanger, with: .color(orange.opacity(0.7)), style: StrokeStyle(lineWidth: 0.7, lineCap: .butt))
            }

            // Deck.
            var deck = Path()
            deck.move(to: CGPoint(x: 0, y: deckY)); deck.addLine(to: CGPoint(x: w, y: deckY))
            context.stroke(deck, with: .color(orange), style: StrokeStyle(lineWidth: 2.6, lineCap: .round))

            // Towers: two legs and three cross beams each.
            for x in towers {
                for dx in [-2.6, 2.6] {
                    var leg = Path()
                    leg.move(to: CGPoint(x: x + dx, y: towerTop - 1)); leg.addLine(to: CGPoint(x: x + dx, y: deckY + 5))
                    context.stroke(leg, with: .color(orange), style: StrokeStyle(lineWidth: 2.2, lineCap: .butt))
                }
                for fraction in [0.0, 0.3, 0.6] {
                    let y = towerTop + 5 + (deckY - towerTop - 10) * fraction
                    var beam = Path()
                    beam.move(to: CGPoint(x: x - 2.6, y: y)); beam.addLine(to: CGPoint(x: x + 2.6, y: y))
                    context.stroke(beam, with: .color(orange), style: StrokeStyle(lineWidth: 1.2, lineCap: .butt))
                }
            }

            // A little car crossing the deck every 9 s.
            let travel = time.truncatingRemainder(dividingBy: 9) / 9 * 1.6 - 0.3
            if travel > -0.1 && travel < 1.1 {
                let x = w * travel
                context.fill(Path(roundedRect: CGRect(x: x - 4, y: deckY - 5, width: 8, height: 3.6), cornerRadius: 1.5), with: .color(car))
                context.fill(Path(ellipseIn: CGRect(x: x - 3, y: deckY - 2, width: 2, height: 2)), with: .color(.primary.opacity(0.7)))
                context.fill(Path(ellipseIn: CGRect(x: x + 1, y: deckY - 2, width: 2, height: 2)), with: .color(.primary.opacity(0.7)))
            }

            // Fog drifting across the lower half of the towers.
            for (index, speed) in [14.0, 9.0].enumerated() {
                let x = (time * speed + Double(index) * 70).truncatingRemainder(dividingBy: w + 60) - 40
                let fog = Path(roundedRect: CGRect(x: x, y: h * (0.50 + 0.07 * Double(index)), width: 46, height: 6), cornerRadius: 3)
                context.fill(fog, with: .color(.white.opacity(0.22)))
            }
        }
    }
}

private struct VideoSettings: View {
    @ObservedObject var client: ClientModel
    var body: some View {
        Form {
            Section {
                Picker("Video", selection: Binding(get: { client.optimizedVideo }, set: { client.setVideoMode(optimized: $0) })) {
                    Text("Adaptive").tag(true); Text("Full Resolution").tag(false)
                }.pickerStyle(.segmented)
            } footer: { Text("Adaptive lowers quality or resolution on a slow connection to keep motion smooth. Full Resolution never does, so it may stutter. You can switch during a session.") }
            Section {
                Toggle("Turn Display Black", isOn: $client.turnDisplayBlack)
            } footer: { Text("Darkens the Mac’s physical monitor during mirroring when supported.") }
        }.navigationTitle("Video").modifier(SettingsPageChrome(client: client))
    }
}
private struct AudioSettings: View {
    @ObservedObject var client: ClientModel
    var body: some View {
        Form {
            Section { Toggle("Play Mac audio", isOn: $client.audioEnabled) }
            if let audio = client.audioPlaybackReport {
                Section("Output") {
                    LabeledContent("Device", value: audio.route.isEmpty ? "System output" : audio.route)
                    LabeledContent("Volume", value: "\(Int(audio.volume * 100))%")
                }
            }
            Section {
                Button("Test iPad Sound") { client.testIPadAudio() }
                Button("Test Mac Sound") { client.testMacAudio() }.disabled(!client.connected)
            } footer: { Text("Audio plays through your iPad’s current output. Adjust its volume with the iPad volume controls.") }
        }.navigationTitle("Audio").modifier(SettingsPageChrome(client: client))
    }
}
private struct InputSettings: View {
    @ObservedObject var client: ClientModel
    var body: some View {
        Form {
            Section {
                Toggle("Open Keyboard for Text Fields", isOn: $client.directKeyboardAutomatically)
            } footer: { Text("When no physical keyboard is connected, opens the iPad keyboard for Mac text fields detected through Accessibility. Password fields and some custom editors aren't detected.") }

            Group {
                Section("Keyboard") {
                    Toggle("Floating Keyboard Button", isOn: Binding(
                        get: { client.floatingKeyboardEnabled },
                        set: { client.setFloatingKeyboardEnabled($0) }
                    ))
                }
            }

            Section {
                Picker("Scrolling Device", selection: $client.scrollDevice) {
                    Text("Automatic").tag("auto"); Text("Mouse").tag("mouse"); Text("Trackpad").tag("trackpad")
                }
                Toggle("Inertial Trackpad Scrolling", isOn: $client.trackpadMomentum)
                Toggle("Reverse Trackpad Scrolling", isOn: $client.reverseTrackpad)
                Toggle("Reverse Mouse Scrolling", isOn: $client.reverseMouse)
            } footer: { Text("Automatic uses the scroll event type. If a smooth-scrolling mouse behaves like a trackpad, choose Mouse.") }
            if client.connected {
                Section {
                    Toggle("Lock Pointer", isOn: Binding(get: { client.lockRequested }, set: { client.setPointerLockByUser($0) }))
                    LabeledContent("Status", value: client.lockGranted ? "Locked" : client.lockRequested ? "Requested" : "Unlocked")
                }
            }
            Section { Text("Input switches automatically. Unlock stays in effect until you choose Lock again. Customize mouse buttons in Mac Mirroring settings on your Mac.").foregroundStyle(.secondary) }
        }.navigationTitle("Mouse & Trackpad").modifier(SettingsPageChrome(client: client))
    }
}
private struct PencilSettings: View {
    @ObservedObject var client: ClientModel
    var body: some View {
        Form {
            Section {
                Toggle("Pencil Mode", isOn: Binding(get: { client.pencilMode }, set: { client.setPencilModeByUser($0) }))
                Toggle("Squeeze to Scroll", isOn: $client.pencilSqueezeScrolling)
                Toggle("Hover Dot & Shadow", isOn: $client.pencilHoverFeedback)
            }
            Section("Writing Controls") {
                Picker("Side", selection: $client.pencilControlsSide) {
                    Text("Left").tag("left")
                    Text("Right").tag("right")
                }.pickerStyle(.segmented)
                Text("Controls appear halfway down this edge. Drag them to fine-tune their position.")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            Section("On the Desktop") {
                LabeledContent("Tap", value: "Left click")
                LabeledContent("Double-tap", value: "Double click")
                LabeledContent("Touch and drag", value: "Click and drag")
                LabeledContent("Squeeze without moving", value: "Right click")
                LabeledContent("Squeeze and hover", value: "Natural scrolling")
                LabeledContent("Triple squeeze", value: "Show or hide session bar")
                LabeledContent("Double squeeze", value: "Reserved")
            }
            Section { Text("Pencil mode hides the pointer and protects writing from accidental palm touches. After lifting Pencil away briefly, a deliberate finger tap or drag switches to touch mode. Squeeze actions require Apple Pencil Pro.").foregroundStyle(.secondary) }
        }.navigationTitle("Apple Pencil").modifier(SettingsPageChrome(client: client))
    }
}
private struct ClipboardSettings: View {
    @ObservedObject var client: ClientModel
    var body: some View {
        Form {
            Section {
                Toggle("Share Clipboard", isOn: $client.shareMacClipboard)
                Button("Copy from Mac") { client.requestClipboard() }.disabled(!client.clipboardTransferEnabled)
                HStack {
                    Text("Send to Mac"); Spacer()
                    PasteButton(payloadType: String.self) { if let text = $0.first { client.sendClipboard(text) } }.disabled(!client.clipboardTransferEnabled)
                }
            } footer: { Text("New text copied on the Mac appears in your iOS clipboard while connected. Use Paste here to send text to the Mac.") }
            if client.connected { Section { Text(client.clipboardStatus).font(.footnote).foregroundStyle(.secondary) } }
            else { Section { Text("Connect to a Mac to share its clipboard.").foregroundStyle(.secondary) } }
        }.navigationTitle("Clipboard").modifier(SettingsPageChrome(client: client))
    }
}
private struct PiPSettings: View {
    @ObservedObject var client: ClientModel
    var body: some View {
        Form {
            Section {
                Toggle("Automatic PiP", isOn: $client.automaticPiP)
                    .onChange(of: client.automaticPiP) { _, _ in client.pictureInPicture.updateAutomaticPreference() }
                Button(client.pipActive ? "Stop Picture in Picture" : "Start Picture in Picture", systemImage: "pip") { client.pictureInPicture.toggle() }
                    .disabled(!client.connected || ((!client.pipPossible && !client.pipActive) || client.pipStarting))
            } footer: { Text("Automatic PiP keeps the desktop visible when you leave a connected session. Turn it off to disconnect on leaving unless you start PiP manually. iPadOS must allow Picture in Picture.") }
            if client.connected { Section { Text(client.pipStatus).font(.footnote).foregroundStyle(.secondary) } }
        }.navigationTitle("Picture in Picture").modifier(SettingsPageChrome(client: client))
    }
}

private struct SettingsPageChrome: ViewModifier {
    @ObservedObject var client: ClientModel
    func body(content: Content) -> some View {
        content.navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) {
                Button("Done") { client.settingsVisible = false }
            } }
    }
}

private struct RemoteGlass: ViewModifier {
    enum Shape { case capsule, circle }
    var shape: Shape
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @ViewBuilder func body(content: Content) -> some View {
        if reduceTransparency {
            if shape == .circle { content.background(Color(uiColor: .secondarySystemBackground), in: Circle()) }
            else { content.background(Color(uiColor: .secondarySystemBackground), in: Capsule()) }
        } else if #available(iOS 26.0, *) {
            if shape == .circle { content.glassEffect(.regular, in: Circle()) }
            else { content.glassEffect(.regular, in: Capsule()) }
        } else {
            if shape == .circle { content.background(.regularMaterial, in: Circle()) }
            else { content.background(.regularMaterial, in: Capsule()) }
        }
    }
}

/// A light tap for the home screen's buttons. iPads without a Taptic Engine ignore it.
/// Minimal JSON value for the small host status replies.
struct AnyCodableValue: Decodable {
    let text: String?
    let flag: Bool?
    init(from decoder: Decoder) throws {
        let value = try decoder.singleValueContainer()
        text = try? value.decode(String.self); flag = try? value.decode(Bool.self)
    }
}

enum Haptics {
    static func tap() { UIImpactFeedbackGenerator(style: .light).impactOccurred() }
    /// A firmer tap for the floating keyboard and voice buttons.
    static func press() { UIImpactFeedbackGenerator(style: .medium).impactOccurred() }
}

private struct HomeGlassCard: ViewModifier {
    var online: Bool
    func body(content: Content) -> some View {
        content
            .modifier(HomeGlassShape(shape: RoundedRectangle(cornerRadius: 38, style: .continuous),
                                     fill: online ? 0.09 : 0.06, border: online ? 0.22 : 0.16, interactive: false))
            .shadow(color: .black.opacity(online ? 0.42 : 0.38), radius: 30, y: 28)
    }
}

private struct HomeGlassShape<S: InsettableShape>: ViewModifier {
    var shape: S, fill: Double, border: Double, interactive: Bool
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @ViewBuilder func body(content: Content) -> some View {
        let edged = content.overlay {
            shape.strokeBorder(LinearGradient(colors: [.white.opacity(border + 0.16), .white.opacity(border * 0.5)],
                                              startPoint: .top, endPoint: .bottom), lineWidth: 1)
                .allowsHitTesting(false)
        }
        if reduceTransparency {
            edged.background(Color(white: 0.11), in: shape)
        } else if #available(iOS 26.0, *) {
            edged.glassEffect(interactive ? .regular.tint(.white.opacity(fill)).interactive() : .regular.tint(.white.opacity(fill)), in: shape)
        } else {
            edged.background(.white.opacity(fill), in: shape).background(.ultraThinMaterial, in: shape)
        }
    }
}

/// The picture at the top of a Mac card. Online Macs get the design's small desktop illustration; it is a
/// placeholder, not a capture of the Mac's screen.
private struct HomeMacPreview: View {
    let availability: MacAvailability
    var body: some View {
        ZStack {
            // While the first check runs, show the usual picture: a spinner here flashed on every launch.
            if availability == .available || availability == .checking {
                LinearGradient(colors: [Color(hex: 0xFF9D6C), Color(hex: 0xC8509E), Color(hex: 0x4A3FB8)],
                               startPoint: .topLeading, endPoint: .bottomTrailing)
                HomeDesktopArt()
            } else {
                LinearGradient(colors: [Color(hex: 0x5A4A6A), Color(hex: 0x3A3350), Color(hex: 0x262A48)],
                               startPoint: .topLeading, endPoint: .bottomTrailing)
                VStack(spacing: 10) {
                    Image(systemName: availability == .pairingRequired ? "key" : "moon").font(.system(size: 34, weight: .regular))
                    Text(Self.previewTitle(availability)).font(.system(size: 15, weight: .semibold))
                }.foregroundStyle(.white.opacity(0.85))
            }
        }
        .frame(height: 188).frame(maxWidth: .infinity)
        .clipShape(RoundedRectangle(cornerRadius: 26, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 26, style: .continuous)
            .strokeBorder(.white.opacity(availability == .available || availability == .checking ? 0.25 : 0.16), lineWidth: 1))
        .accessibilityHidden(true)
    }
    static func symbol(for name: String) -> String {
        let n = name.lowercased()
        if n.contains("macbook") { return "laptopcomputer" }
        if n.contains("mini") { return "macmini.fill" }
        if n.contains("imac") { return "desktopcomputer" }
        if n.contains("mac pro") { return "macpro.gen3.fill" }
        return "macstudio.fill"
    }
    static func dotColor(_ a: MacAvailability) -> Color {
        switch a {
        case .available: Color(hex: 0x34D058)
        case .unreachable: Color(hex: 0xFF6B5E)
        case .checking, .pairingRequired: Color(hex: 0x9A9AA6)
        }
    }
    static func statusLine(_ a: MacAvailability, address: String) -> String {
        switch a {
        case .available: "Available · \(address.hasPrefix("100.") ? "Tailscale" : "Local network")"
        case .unreachable: "Unreachable · Check Tailscale or Wi-Fi"
        case .checking: "Checking…"
        case .pairingRequired: "Pairing required"
        }
    }
    static func previewTitle(_ a: MacAvailability) -> String {
        switch a {
        case .unreachable: "Asleep or offline"
        default: "Pair again"
        }
    }
}

/// Menu bar, two windows and a dock, sized from the design mockup.
private struct HomeDesktopArt: View {
    var body: some View {
        ZStack(alignment: .topLeading) {
            HStack(spacing: 6) {
                Circle().fill(.white.opacity(0.8)).frame(width: 6, height: 6)
                Capsule().fill(.white.opacity(0.55)).frame(width: 22, height: 4)
                Capsule().fill(.white.opacity(0.4)).frame(width: 16, height: 4)
                Spacer()
            }.padding(.horizontal, 10).frame(height: 14).background(.black.opacity(0.28))
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 5) {
                    ForEach([0xFF5F57, 0xFEBC2E, 0x28C840], id: \.self) { Circle().fill(Color(hex: $0)).frame(width: 7, height: 7) }
                }.padding(.bottom, 2)
                bar(0.70, Color(red: 40/255, green: 30/255, blue: 80/255).opacity(0.25))
                bar(0.85, Color(red: 40/255, green: 30/255, blue: 80/255).opacity(0.18))
                bar(0.50, Color(red: 40/255, green: 30/255, blue: 80/255).opacity(0.18))
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 10).padding(.top, 8)
            .frame(width: 150, height: 96)
            .background(.white.opacity(0.88), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            .shadow(color: Color(red: 30/255, green: 10/255, blue: 60/255).opacity(0.35), radius: 12, y: 10)
            .offset(x: 26, y: 34)
            VStack(alignment: .leading, spacing: 8) {
                bar(0.60, .white.opacity(0.4), height: 5)
                bar(0.80, Color(red: 120/255, green: 200/255, blue: 1).opacity(0.7), height: 5)
                bar(0.45, .white.opacity(0.3), height: 5)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 12).padding(.top, 14)
            .frame(width: 110, height: 78)
            .background(Color(red: 20/255, green: 16/255, blue: 40/255).opacity(0.78), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            .shadow(color: Color(red: 30/255, green: 10/255, blue: 60/255).opacity(0.35), radius: 12, y: 10)
            .frame(maxWidth: .infinity, alignment: .trailing).padding(.trailing, 22).offset(y: 52)
            HStack(spacing: 6) {
                ForEach([0x4AA8FF, 0xFFD24A, 0x5FD37A, 0xFF7A6B, 0xC9C9D6], id: \.self) {
                    RoundedRectangle(cornerRadius: 5, style: .continuous).fill(Color(hex: $0)).frame(width: 18, height: 18)
                }
            }
            .padding(.horizontal, 10).padding(.vertical, 6)
            .background(.white.opacity(0.28), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(.white.opacity(0.3), lineWidth: 1))
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom).padding(.bottom, 8)
        }
    }
    private func bar(_ fraction: CGFloat, _ color: Color, height: CGFloat = 6) -> some View {
        GeometryReader { geo in Capsule().fill(color).frame(width: geo.size.width * fraction, height: height) }
            .frame(height: height)
    }
}

private extension Color {
    init(hex: Int) {
        self.init(red: Double((hex >> 16) & 0xFF) / 255, green: Double((hex >> 8) & 0xFF) / 255, blue: Double(hex & 0xFF) / 255)
    }
}

enum MacAvailability {
    case checking, available, unreachable, pairingRequired
    var color: Color { self == .available ? .green : self == .unreachable ? .red : .secondary }
    var label: String {
        switch self {
        case .checking: "Checking…"
        case .available: "Online"
        case .unreachable: "Unreachable"
        case .pairingRequired: "Pairing Required"
        }
    }
}

struct SavedDevice: Codable, Identifiable {
    var address: String
    var name: String
    var customName = false
    /// Optional ways to reach the same Mac on the local network, learned from its pairing QR code.
    var localHost: String?
    var lanAddress: String?
    var id: String { address }
}

@MainActor final class ClientModel: ObservableObject {
    @Published var address = UserDefaults.standard.string(forKey: "MacAddress") ?? ""
    @Published var code = ""
    @AppStorage("useExperimentHost") var useExperimentHost = true
    private var connectionPort: UInt16 { useExperimentHost ? 49734 : 49732 }
    private func pairingAccount(_ host: String) -> String { useExperimentHost ? "\(host):49734" : host }
    @Published var hasSavedPairing = false
    @Published var connected = false
    @Published var connecting = false
    @Published var homeIsActive = false
    @Published var connectingAddress: String?
    @Published var restartingAddress: String?
    private var helperRestartTask: Task<Void, Never>?
    func restartHelper(_ device: SavedDevice) {
        guard !connected, !connecting, restartingAddress == nil else { return }
        guard let secret = PairingKeychain.read(pairingAccount(device.address)) else {
            status = "Pair with this Mac before restarting its helper."; return
        }
        restartingAddress = device.address; status = "Requesting helper restart…"
        let port = connectionPort
        helperRestartTask = Task { [weak self] in
            guard let self else { return }
            defer { self.restartingAddress = nil; self.helperRestartTask = nil }
            guard let accepted = await HelperManagementRequest.run(host: device.address, code: secret, port: port, restart: true) else {
                self.status = "Could not reach the helper’s recovery connection. Check Tailscale/VPN and that the Mac is awake. A fully unresponsive helper may need a restart on the Mac."
                return
            }
            guard accepted.state == "accepted" else {
                self.status = accepted.state == "busy" ? "The helper is already restarting. Wait a moment." : "The helper couldn't schedule a restart. Restart it on the Mac."
                return
            }
            self.status = "Restart accepted. Waiting for the helper…"
            self.macAvailability[device.address] = .checking
            let deadline = ContinuousClock.now + .seconds(40)
            while ContinuousClock.now < deadline && !Task.isCancelled {
                try? await Task.sleep(for: .seconds(2))
                if let reply = await HelperManagementRequest.run(host: device.address, code: secret, port: port, restart: false),
                   reply.state == "online", reply.instance != accepted.instance {
                    self.macAvailability[device.address] = .available
                    self.status = "Helper restarted. Tap your Mac to reconnect."
                    return
                }
            }
            self.status = "Restart was requested, but the helper didn't return in time. Check the Mac; display cleanup may have prevented relaunch."
        }
    }
    @Published var macAvailability: [String: MacAvailability] = [:]
    func watchSavedMacs() async {
        macAvailability = Dictionary(uniqueKeysWithValues: savedDevices.map { ($0.address, .checking) })
        while !Task.isCancelled, homeIsActive, !connected, !connecting {
            let devices = savedDevices.map { ($0.address, PairingKeychain.read(pairingAccount($0.address)), [$0.localHost, $0.lanAddress].compactMap { $0 }) }
            let port = connectionPort
            await withTaskGroup(of: (String, Bool?).self) { group in
                var next = 0
                func enqueue(_ entry: (String, String?, [String])) {
                    group.addTask {
                        guard let code = entry.1 else { return (entry.0, nil) }
                        if entry.2.isEmpty { return (entry.0, await HostAvailabilityProbe.check(host: entry.0, code: code, port: port)) }
                        // Any route that answers makes the Mac available.
                        let up = await withTaskGroup(of: Bool.self) { routes in
                            for host in [entry.0] + entry.2 { routes.addTask { await HostAvailabilityProbe.check(host: host, code: code, port: port) } }
                            for await ok in routes where ok { routes.cancelAll(); return true }
                            return false
                        }
                        return (entry.0, up)
                    }
                }
                for entry in devices.prefix(2) { enqueue(entry); next += 1 }
                while let (address, available) = await group.next() {
                    guard !Task.isCancelled else { group.cancelAll(); break }
                    if savedDevices.contains(where: { $0.address == address }) {
                        macAvailability[address] = available.map { $0 ? .available : .unreachable } ?? .pairingRequired
                    }
                    if next < devices.count { enqueue(devices[next]); next += 1 }
                }
            }
            do { try await Task.sleep(for: .seconds(5)) } catch { return }
        }
    }
    @Published var takeoverOffer: String?
    private func startKeyboardHeartbeat(generation: UUID) {
        keyboardHeartbeat?.cancel()
        keyboardHeartbeat = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(1)) } catch { return }
                guard let self, self.connected, self.token == generation else { return }
                self.sendPacket(30, Data()); self.refreshDiagnostics(generation: generation)
            }
        }
    }
    func cancelTakeover() { disconnect() }
    func confirmTakeover() {
        guard let offer = takeoverOffer, let link else { return }
        takeoverOffer = nil; connecting = true; connectingAddress = address
        connected = true; resetInputMode(); status = "Ending the previous session…"
        startKeyboardHeartbeat(generation: token)
        UIApplication.shared.isIdleTimerDisabled = true
        RemoteLink.queue.async { link.send(96, Data(offer.utf8)) }
    }
    @Published var status = "Ready"
    @Published var hostSupportsLiveText = false
    @Published var hostSupportsDirectScribble = false
    @Published var directPencilWriting = false
    var canWriteOnMacField: Bool {
        hostSupportsLiveText && hostSupportsDirectScribble && textFocus.editable && textFocus.rect?.valid == true
    }
    private var pencilKeyTask: Task<Void, Never>?
    func pencilTextKey(_ code: Int) {
        guard [42,76,79,80,81,82,40].contains(code), pencilKeyTask == nil,
              connected, pencilMode, textFocus.editable, let target = textFocus.token else { return }
        pencilKeyTask = Task { [weak self] in
            guard let self else { return }
            defer { self.pencilKeyTask = nil }
            let deadline = ContinuousClock.now + .seconds(2)
            while self.livePending != nil || !self.liveEdits.isEmpty {
                guard ContinuousClock.now < deadline, self.liveKeyboardError.isEmpty else { return }
                try? await Task.sleep(for: .milliseconds(20))
            }
            guard self.connected, self.pencilMode, self.textFocus.token == target else { return }
            self.send(RemoteInput(kind: "key", code: code, down: true))
            self.send(RemoteInput(kind: "key", code: code, down: false))
            self.resetLiveKeyboard() // A caret edit invalidates local correction context.
        }
    }
    var hardwareKeyHandler: ((Int, Bool, UIKeyModifierFlags) -> Void)?
    func physicalKeyboardKey(_ code: Int, _ down: Bool, _ flags: UIKeyModifierFlags) { hardwareKeyHandler?(code, down, flags) }
    func reportPencilText(_ message: String) { sendPacket(100, Data(message.prefix(200).utf8)) }
    func beginDirectPencilWriting() {
        guard canWriteOnMacField, pencilMode else { return }
        if !directPencilWriting || textEntryTarget != textFocus.token { openTextEntry(.scribble) }
    }
    @Published var liveKeyboardError = ""
    @Published var liveKeyboardEpoch = UUID()
    private var liveDesired = ""
    private var liveAcknowledged = ""
    private var livePending: (request: String, text: String)?
    private var liveEdits: [(edit: RemoteLiveTextEdit, text: String)] = []
    private var hideAfterLiveCommit = false
    @AppStorage("DirectKeyboardAutomatically") var directKeyboardAutomatically = true
    @AppStorage("FloatingSessionKeyboard") private(set) var floatingKeyboardEnabled = true
    @Published private(set) var floatingKeyboardPresented = false
    /// Half-folded Duo, portrait or landscape: the desktop on the top half, the Full Mac Keyboard on the bottom half.
    @AppStorage("HalfFoldLayout") var halfFoldLayoutEnabled = true
    @Published private(set) var hingePartiallyOpen = false
    var halfFoldActive: Bool {
        UIDevice.current.userInterfaceIdiom == .phone && halfFoldLayoutEnabled && hingePartiallyOpen &&
            connected && hostSupportsFullKeyboard && hostSupportsRawKeyboard
    }
    func hingeChanged(partiallyOpen: Bool, angle: Double) {
        let laptopPosture = HalfFoldPosture.isLaptop(partiallyOpen: partiallyOpen, angle: angle, wasLaptop: hingePartiallyOpen)
        guard hingePartiallyOpen != laptopPosture else { return }
        hingePartiallyOpen = laptopPosture
        halfFoldLayoutChanged()
    }
    func halfFoldLayoutChanged() {
        objectWillChange.send()
        // Half folded: portrait, and no on-screen text panel or system keyboard over the split.
        let active = halfFoldActive
        OrientationLock.report = { [weak self] in self?.reportPencilText($0) }
        if active != OrientationLock.halfFoldForcesPortrait {
            OrientationLock.halfFoldForcesPortrait = active
            OrientationLock.apply()
        }
        if active {
            if textEntryMode == .keyboard { closeTextEntry() }
            dismissFloatingKeyboard()
        }
        guard connected, UIDevice.current.userInterfaceIdiom == .phone else {
            laptopTask?.cancel(); laptopTask = nil; viewportHold = false; laptopTransition = nil; laptopNeedsRotation = false; halfFoldLaidOut = false
            return
        }
        if active != halfFoldLaidOut { halfFoldLaidOut = active; beginLaptopTransition(entering: active) }
    }
    enum LaptopTransition { case entering, leaving }
    @Published private(set) var laptopTransition: LaptopTransition?
    /// Folded but still sideways: the cover asks for portrait.
    @Published private(set) var laptopNeedsRotation = false
    /// While true, no viewport is sent: the transition sends one, once the layout has stopped moving.
    private var viewportHold = false
    private var viewportImmediate = false
    private var viewportSendCount = 0
    private var videoFormatEpoch = 0
    private var halfFoldLaidOut = false
    private var laptopTask: Task<Void, Never>?
    private func beginLaptopTransition(entering: Bool) {
        laptopTask?.cancel()
        laptopTransition = entering ? .entering : .leaving
        viewportHold = true
        laptopTask = Task { @MainActor [weak self] in
            guard let self else { return }
            let started = ContinuousClock.now
            @MainActor func windowSize() -> CGSize { self.video?.window?.bounds.size ?? .zero }
            // 1. Wait for rotation and layout to stop moving (and to be portrait when entering), at most 3 s.
            var last = windowSize(), stable = 0
            laptopNeedsRotation = false
            while !Task.isCancelled, started.duration(to: .now) < (laptopNeedsRotation ? .seconds(30) : .seconds(3)) {
                try? await Task.sleep(for: .milliseconds(100))
                let now = windowSize()
                let orientationOK = !entering || now.height >= now.width
                if now == last && orientationOK && now != .zero { stable += 1 } else { stable = 0; last = now }
                // Still sideways after a moment: iOS did not turn it, so ask the person to.
                if entering && !orientationOK && !laptopNeedsRotation && started.duration(to: .now) > .milliseconds(900) { laptopNeedsRotation = true }
                if laptopNeedsRotation && orientationOK { laptopNeedsRotation = false }
                if stable >= 4 { break }
            }
            guard !Task.isCancelled else { return }
            // 2. One viewport report, sent at once.
            viewportHold = false; viewportImmediate = true
            let sentBefore = viewportSendCount, epochBefore = videoFormatEpoch
            reportPhoneViewport()
            try? await Task.sleep(for: .milliseconds(300))
            viewportImmediate = false
            // 3. If the Mac was asked for a new size, wait for its new picture to arrive.
            if viewportSendCount != sentBefore {
                let waitStart = ContinuousClock.now
                while !Task.isCancelled, videoFormatEpoch == epochBefore, waitStart.duration(to: .now) < .seconds(2.5) {
                    try? await Task.sleep(for: .milliseconds(100))
                }
                try? await Task.sleep(for: .milliseconds(450))
            } else { try? await Task.sleep(for: .milliseconds(250)) }
            guard !Task.isCancelled else { return }
            laptopTransition = nil; laptopNeedsRotation = false
        }
    }
    @AppStorage("PhoneMacKeyboardPreferred") private(set) var prefersPhoneMacKeyboard = false
    @Published private var phoneMacKeyboardFrame: CGRect?
    var phoneMacKeyboardPresented: Bool {
        floatingKeyboardAvailable && floatingKeyboardPresented && prefersPhoneMacKeyboard && hostSupportsFullKeyboard
    }
    var fullMacKeyboardActive: Bool {
        connected && homeIsActive && !remoteInputSuspendedByUI &&
            ((portraitWorkspaceActive && portraitInput == "full") || phoneMacKeyboardPresented || halfFoldActive)
    }
    func setPhoneMacKeyboardPreferred(_ preferred: Bool) {
        dismissFloatingKeyboard()
        prefersPhoneMacKeyboard = preferred
    }
    func reportPhoneMacKeyboardFrame(_ frame: CGRect) {
        let stableFrame = frame.integral
        guard phoneMacKeyboardPresented, stableFrame != phoneMacKeyboardFrame else { return }
        phoneMacKeyboardFrame = stableFrame
        refreshPhoneKeyboardAvoidance()
    }
    var floatingKeyboardAvailable: Bool {
        floatingKeyboardEnabled &&
            connected && hostSupportsRawKeyboard && !halfFoldActive
    }
    var rawSoftwareKeyboardActive: Bool {
        portraitKeyboardActive || (floatingKeyboardAvailable && floatingKeyboardPresented && !phoneMacKeyboardPresented &&
            homeIsActive && !remoteInputSuspendedByUI)
    }
    func setFloatingKeyboardEnabled(_ enabled: Bool) {
        floatingKeyboardEnabled = enabled
        if !enabled { dismissFloatingKeyboard() }
        else if textEntryMode == .keyboard { closeTextEntry() }
    }
    func dismissFloatingKeyboard() {
        guard floatingKeyboardPresented else { return }
        floatingKeyboardPresented = false
        phoneMacKeyboardFrame = nil
        refreshPhoneKeyboardAvoidance()
        textEditorFocused = false
    }
    func toggleFloatingKeyboard() {
        guard floatingKeyboardAvailable else { return }
        if floatingKeyboardPresented { dismissFloatingKeyboard(); return }
        closeTextEntry()
        phoneManualKeyboardAnchorY = lastPhoneTargetY ?? (video as? InputVideoView)?.cursorPoint.y
        portraitKeyboardEpoch = UUID()
        floatingKeyboardPresented = true
    }
    @Published var portraitKeyboardEpoch = UUID()
    @Published var portraitKeyboardStatus = ""
    @Published var hostSupportsRawKeyboard = false
    /// Bundle ID of the Mac app in front, reported by the host; nil until it says (older hosts never do).
    @Published var frontAppBundle: String?
    @Published var hostSupportsFullKeyboard = false
    var hostSupportsWindowScreenshot = false
    @Published var screenshotNotice = ""
    @Published var screenshotSucceeded = false
    private var screenshotNoticeTask: Task<Void,Never>?
    private func showScreenshotResult(_ saved: Bool) {
        screenshotNoticeTask?.cancel()
        screenshotSucceeded = saved
        screenshotNotice = saved ? "Screenshot saved to Mac Desktop" : "Couldn’t capture that window"
        UINotificationFeedbackGenerator().notificationOccurred(saved ? .success : .warning)
        UIAccessibility.post(notification:.announcement,argument:screenshotNotice)
        screenshotNoticeTask = Task { @MainActor [weak self] in
            do { try await Task.sleep(for:.seconds(2)) } catch { return }
            self?.screenshotNotice = ""
        }
    }
    var portraitFullModifiers: UInt = 0
    /// A Mac key chord from a shortcut button; works with any of our keyboards, including the iOS one.
    func sendShortcut(modifiers: [Int], key: Int) {
        guard connected, hostSupportsRawKeyboard else { return }
        var flags: UInt = 0
        for code in modifiers { flags |= MacShortcut.modifierBits[code] ?? 0; send(RemoteInput(kind:"key",code:code,down:true,modifiers:flags)) }
        send(RemoteInput(kind:"key",code:key,down:true,modifiers:flags))
        send(RemoteInput(kind:"key",code:key,down:false,modifiers:flags))
        for code in modifiers.reversed() {
            flags &= ~(MacShortcut.modifierBits[code] ?? 0)
            send(RemoteInput(kind:"key",code:code,down:false,modifiers:flags))
        }
    }
    func fullKeyboardKey(_ stroke: FullKeyboardStroke) {
        guard connected, !stroke.down || fullMacKeyboardActive else { return }
        if stroke.code == 256 {
            guard stroke.down else { return }
            // Native macOS Lock Screen shortcut: Control–Command–Q.
            let flags: UInt = (1<<18) | (1<<20)
            for code in [224,227,20] { send(RemoteInput(kind:"key",code:code,down:true,modifiers:flags)) }
            send(RemoteInput(kind:"key",code:20,down:false,modifiers:flags))
            send(RemoteInput(kind:"key",code:227,down:false,modifiers:1<<18))
            send(RemoteInput(kind:"key",code:224,down:false,modifiers:0))
            portraitFullModifiers = 0
            return
        }
        portraitFullModifiers = stroke.modifiers
        send(RemoteInput(kind:"key",code:stroke.code,down:stroke.down,modifiers:stroke.modifiers))
    }
    func screenshotTappedWindow(x: Double, y: Double) {
        guard connected, hostSupportsWindowScreenshot,
              let data = try? JSONEncoder().encode(RemoteInput(kind:"windowScreenshot",x:x,y:y)) else { return }
        sendPacket(114,data)
    }
    func sendPortraitKeyboard(_ edit: RemoteKeyboardEdit) {
        guard rawSoftwareKeyboardActive, hostSupportsRawKeyboard, edit.valid, let data = try? JSONEncoder().encode(edit) else { return }
        sendPacket(112, data)
    }
    func updateLiveKeyboard(_ text: String) {
        guard text.utf8.count <= 8192, liveEdits.count < 128 else {
            pauseLiveKeyboard("Typing paused. Reopen Keyboard to continue."); return
        }
        guard liveKeyboardError.isEmpty, let target = textEntryTarget,
              let edit = RemoteLiveTextEdit.delta(from: liveDesired, to: text, target: target) else { return }
        liveDesired = text; liveEdits.append((edit, text)); flushLiveKeyboard()
    }
    func backspaceFromLiveKeyboard() {
        guard connected, textEntryMode == .keyboard, liveDesired.isEmpty, liveEdits.count < 128,
              liveKeyboardError.isEmpty, textFocus.editable, let target = textEntryTarget, textFocus.token == target else { return }
        let edit = RemoteLiveTextEdit(request: UUID().uuidString, target: target, remove: "", insert: "", backspace: true)
        liveEdits.append((edit, liveDesired)); flushLiveKeyboard()
    }
    func finishLiveKeyboard() {
        hideAfterLiveCommit = true
        if livePending == nil && liveEdits.isEmpty { closeTextEntry() }
    }
    private func flushLiveKeyboard() {
        guard connected, hostSupportsLiveText, (textEntryMode == .keyboard || directPencilWriting), livePending == nil,
              liveKeyboardError.isEmpty, let target = textEntryTarget, textFocus.token == target,
              !liveEdits.isEmpty else { return }
        let next = liveEdits.removeFirst(), edit = next.edit
        guard let data = try? JSONEncoder().encode(edit) else { return }
        livePending = (edit.request, next.text); sendPacket(98, data)
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(4))
            guard let self, self.livePending?.request == edit.request else { return }
            self.pauseLiveKeyboard("Typing paused: no confirmation from Mac. Check the field before reopening Keyboard.")
        }
    }
    private func acknowledgeLiveKeyboard(_ result: RemoteTextResult) {
        guard let pending = livePending, pending.request == result.request else { return }
        livePending = nil
        guard result.success else { pauseLiveKeyboard(result.message); return }
        liveAcknowledged = pending.text; flushLiveKeyboard()
        if hideAfterLiveCommit && livePending == nil && liveEdits.isEmpty { closeTextEntry() }
    }
    private func pauseLiveKeyboard(_ message: String) {
        liveKeyboardError = message; livePending = nil
    }
    private func resetLiveKeyboard() {
        liveEdits.removeAll(); hideAfterLiveCommit = false
        liveDesired = ""; liveAcknowledged = ""; livePending = nil; liveKeyboardError = ""; liveKeyboardEpoch = UUID()
    }
    private func updateRemoteTextFocus(_ focus: RemoteTextFocus) {
        defer { refreshPhoneKeyboardAvoidance() }
        let changed = textFocus.token != focus.token
        textFocus = focus
        reportPencilText("Field editable=\(focus.editable) rect=\(focus.rect != nil) pencil=\(pencilMode) supported=\(hostSupportsDirectScribble)")
        if (textEntryMode == .keyboard || directPencilWriting) && hostSupportsLiveText && (changed || !focus.editable) { closeTextEntry() }
        if changed, connected, homeIsActive, hostSupportsLiveText, !portraitWorkspaceActive, !floatingKeyboardAvailable, !halfFoldActive, directKeyboardAutomatically,
           focus.editable, (!keyboardConnected || portraitKeyboardActive), !pencilMode, textEntryMode == nil {
            openTextEntry(.keyboard)
        }
    }
    @Published var textFocus = RemoteTextFocus(token: nil, editable: false)
    @Published var textEntryMode: TextEntryMode?
    @Published var textEntryTarget: String?
    @Published var textEditorFocused = false
    @Published var textInsertionPending = false
    @Published var textInsertionStatus = ""
    @Published var textInsertionResult: RemoteTextResult?
    private var keepTextPanelOpen = false
    private var textRequest: String?
    func sendKeyboardDictation(_ text: String, target: String?) -> String {
        guard fullMacKeyboardActive, hostSupportsRawKeyboard else { return "" }
        if let target {
            guard textFocus.token == target else { return "Mac text focus changed. Try again." }
            guard !textInsertionPending, RemoteTextInsertion(request: UUID().uuidString, target: target, text: text).valid else {
                return "Dictate a shorter passage."
            }
            insertText(text, target: target, keepOpen: true)
        } else {
            let edit = RemoteKeyboardEdit(backspaces: 0, text: text)
            guard edit.valid, let data = try? JSONEncoder().encode(edit) else { return "Dictate a shorter passage." }
            sendPacket(112, data)
        }
        return ""
    }

    func openTextEntry(_ mode: TextEntryMode) {
        guard connected, !textInsertionPending, textFocus.editable, let token = textFocus.token else { return }
        if mode == .keyboard && halfFoldActive { return } // The Mac keyboard on the lower half is already there.
        directPencilWriting = mode == .scribble && canWriteOnMacField && pencilMode
        if mode == .keyboard || directPencilWriting { resetLiveKeyboard() }
        if mode == .keyboard { phoneManualKeyboardAnchorY = lastPhoneTargetY ?? (video as? InputVideoView)?.cursorPoint.y }
        textInsertionResult = nil; textRequest = nil; textEntryTarget = token; textInsertionStatus = ""; textEntryMode = mode
    }
    func closeTextEntry() {
        directPencilWriting = false
        resetLiveKeyboard()
        textRequest = nil; textInsertionPending = false; textInsertionStatus = ""
        textEditorFocused = portraitKeyboardActive; textEntryMode = nil; textEntryTarget = nil
    }
    func useSelectedTextField() {
        guard !textInsertionPending, textFocus.editable, let token = textFocus.token else { return }
        textEntryTarget = token; textInsertionStatus = ""
    }
    func insertText(_ text: String, target: String, keepOpen: Bool = false, thenReturn: Bool = false) {
        let insertion = RemoteTextInsertion(request: UUID().uuidString, target: target, text: text)
        guard connected, !textInsertionPending, textFocus.token == target, insertion.valid,
              let data = try? JSONEncoder().encode(insertion) else { return }
        keepTextPanelOpen = keepOpen; textInsertionResult = nil
        pendingReturn.sent(insertion.request, pressReturn: thenReturn)
        textRequest = insertion.request; textInsertionPending = true; textInsertionStatus = "Sending…"; sendPacket(91, data)
        Task { [weak self] in
            do { try await Task.sleep(for: .seconds(4)) } catch { return }
            guard let self, self.textRequest == insertion.request, self.textInsertionPending else { return }
            self.textInsertionPending = false; self.textInsertionStatus = "No confirmation received. Check the Mac before sending again."
            self.textInsertionResult = RemoteTextResult(request: insertion.request, success: false, message: self.textInsertionStatus)
            self.textRequest = nil
        }
    }
    /// Press Return on the Mac, the same key path as the on-screen keyboard.
    func pressEnter() {
        guard connected else { return }
        send(RemoteInput(kind: "key", code: 40, down: true))
        send(RemoteInput(kind: "key", code: 40, down: false))
    }
    private var pendingReturn = PendingReturn()
    func insertTextAndEnter(_ text: String, target: String) { insertText(text, target: target, thenReturn: true) }
    func setTextMonitoring(_ active: Bool) { sendPacket(93, Data([active ? 1 : 0])) }
    func suspendAudioForVoice() async { await audio.suspendForVoice() }
    func resumeAudioAfterVoice() { audio.resumeAfterVoice() }
    @Published var technicalDetailsVisible = false
    let localDeviceDiagnostics = DeviceDiagnostics.current()
    @Published var hostConfiguration: StreamConfigurationDiagnostics?
    /// True once the Mac stream has the size this iPad asked for (or a short timeout passes), so the
    /// "Preparing desktop…" cover includes the post-connect resize instead of showing it.
    @Published private(set) var desktopSettled = false
    #if DEBUG
    /// Simulator only, for looking at the first-session cards without a Mac.
    func designPreviewSession() { connected = true; desktopSettled = true }

    /// Screenshot mode, simulator only: a session with a still picture in place of the Mac.
    /// Scenes: desktop, controls, menu, keyboard, dictation, dropbox, settings, guide.
    func showDemo(_ scene: String, desktop: UIImage?) {
        let defaults = UserDefaults.standard
        defaults.set(scene != "guide", forKey: "FirstConnectCoachV1")
        defaults.set(true, forKey: "KeyboardCoachV1")
        defaults.set(true, forKey: "CoachNeverV1")
        connected = true; desktopSettled = true
        uploadsAvailable = true; filesAvailable = true; dropPasteAvailable = true
        hostSupportsRawKeyboard = true; hostSupportsFullKeyboard = true
        // A focused Mac text field brings up the voice and writing buttons, so only the text scenes get one.
        if ["keyboard", "dictation"].contains(scene) || (scene == "desktop" && UIDevice.current.userInterfaceIdiom == .phone) {
            textFocus = RemoteTextFocus(token: UUID().uuidString, editable: true)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { [self] in
            video?.showDemoDesktop(desktop)
            controlsVisible = ["controls", "menu", "dropbox"].contains(scene)
            controlsOpenedByPerson = controlsVisible
            switch scene {
            case "menu": sessionMenuVisible = true
            case "keyboard": openTextEntry(.keyboard)
            case "mackeyboard": toggleFloatingKeyboard()
            case "dictation": openTextEntry(.voice)
            case "dropbox": dropBoxPanelVisible = true
            case "settings": settingsVisible = true
            default: break
            }
        }
    }
    #endif
    private var helloViewport: RemoteDesktopViewport?
    private var settleTimeout: Task<Void, Never>?
    private func evaluateDesktopSettled() {
        guard !desktopSettled, connected, let info = hostConfiguration else { return }
        if customViewportActive || UIDevice.current.userInterfaceIdiom == .phone {
            guard let expected = lastViewport ?? pendingPhoneViewport?.viewport ?? helloViewport else { return finishSettling() }
            guard info.logicalWidth == expected.width, info.logicalHeight == expected.height else { return }
        }
        finishSettling()
    }
    private func finishSettling() {
        settleTimeout?.cancel(); settleTimeout = nil
        desktopSettled = true
    }
    private func beginSettling() {
        desktopSettled = false; helloViewport = nil
        settleTimeout?.cancel()
        let generation = token
        settleTimeout = Task { @MainActor [weak self] in
            do { try await Task.sleep(for: .seconds(6)) } catch { return }
            guard let self, self.token == generation, self.connected else { return }
            self.desktopSettled = true
        }
    }
    @Published var hostPerformance: HostPerformanceDiagnostics?
    @Published var localPerformance: ProcessDiagnostics?
    @Published var trafficInMbps: Double?
    @Published var trafficOutMbps: Double?
    @Published var receivedFPS: Double?
    @Published var submittedFPS: Double?
    @Published var encodedFPS: Double?
    @Published var roundTripMilliseconds: Double?
    @Published var audioRoundTripMilliseconds: Double?
    @Published var totalReceivedBytes: UInt64 = 0
    @Published var totalSentBytes: UInt64 = 0
    @Published var connectionPath = "Measuring"
    @Published var connectionStarted: Date?
    private var localSampler = ProcessDiagnosticsSampler()
    private var lastTraffic: (time: Double, incoming: UInt64, outgoing: UInt64, frames: Int, submitted: Int)?
    private var lastEncoded: (time: Double, frames: Int)?
    private var lastControlPong = -Double.infinity
    private var lastAudioPong = -Double.infinity
    private func receivePing(_ data: Data, audio: Bool = false) {
        guard data.count <= 64, let text = String(data: data, encoding: .utf8), let sent = Double(text) else { return }
        let elapsed = (ProcessInfo.processInfo.systemUptime - sent) * 1000
        guard elapsed.isFinite, elapsed >= 0, elapsed < 60_000 else { return }
        if audio { lastAudioPong = ProcessInfo.processInfo.systemUptime; audioRoundTripMilliseconds = audioRoundTripMilliseconds.map { $0 * 0.8 + elapsed * 0.2 } ?? elapsed }
        else { lastControlPong = ProcessInfo.processInfo.systemUptime; roundTripMilliseconds = roundTripMilliseconds.map { $0 * 0.8 + elapsed * 0.2 } ?? elapsed }
    }
    private func refreshDiagnostics(generation: UUID) {
        guard let link else { return }
        if connected && homeIsActive { updateDisplayOrientation(); reconcilePortraitViewport(); refreshPhoneKeyboardAvoidance() }
        let uptime = ProcessInfo.processInfo.systemUptime
        if uptime - lastControlPong > 5 { roundTripMilliseconds = nil }
        if uptime - lastAudioPong > 5 { audioRoundTripMilliseconds = nil }
        let lane = audioLink
        let retiredIn = retiredAudioIn, retiredOut = retiredAudioOut
        localPerformance = localSampler.sample()
        let submitted = video?.submittedFrames ?? 0
        RemoteLink.queue.async { [weak self] in
            let now = ProcessInfo.processInfo.systemUptime
            let incoming = link.receivedBytes + (lane?.receivedBytes ?? 0) + retiredIn
            let outgoing = link.sentBytes + (lane?.sentBytes ?? 0) + retiredOut
            let frames = link.videoPackets
            let path = link.pathDescription
            let ping = Data(String(now).utf8); link.send(50, ping); lane?.send(50, ping)
            Task { @MainActor in
                guard let self, self.token == generation else { return }
                if let last = self.lastTraffic, now > last.time, incoming >= last.incoming, outgoing >= last.outgoing {
                    let elapsed = now - last.time
                    self.trafficInMbps = Double(incoming - last.incoming) * 8 / elapsed / 1_000_000
                    self.trafficOutMbps = Double(outgoing - last.outgoing) * 8 / elapsed / 1_000_000
                    self.receivedFPS = Double(max(0, frames - last.frames)) / elapsed
                    self.submittedFPS = Double(max(0, submitted - last.submitted)) / elapsed
                }
                self.lastTraffic = (now, incoming, outgoing, frames, submitted)
                self.totalReceivedBytes = incoming; self.totalSentBytes = outgoing; self.connectionPath = path
            }
        }
    }
    @Published var audioEnabled = true {
        didSet { audio.setMuted(!audioEnabled) }
    }
    @Published var audioCaptureStatus = "Waiting for Mac audio capture report"
    @Published var audioPlaybackStatus = "Waiting for audio packets"
    func testIPadAudio() { audio.test() }
    func testMacAudio() { sendPacket(42, Data()) }
    @AppStorage("automaticPiP") var automaticPiP = true
    let pictureInPicture = RemotePictureInPicture()
    @Published var pipPossible = false
    @Published var pipStarting = false
    @Published var pipActive = false
    @Published var pipStatus = "Waiting for desktop video"
    private var backgroundTransition: Task<Void, Never>?
    private var backgroundTask: UIBackgroundTaskIdentifier = .invalid
    private var inBackground = false
    func finishBackgroundTransition() {
        backgroundTransition?.cancel(); backgroundTransition = nil
        if backgroundTask != .invalid { UIApplication.shared.endBackgroundTask(backgroundTask); backgroundTask = .invalid }
    }
    func enterForeground() {
        let wasInBackground = inBackground
        inBackground = false; finishBackgroundTransition()
        if wasInBackground { pictureInPicture.returnedToForeground() }
    }
    func reportPiPState(_ state: String) {
        if let data = state.data(using: .utf8) { sendPacket(87, Data(data.prefix(1024))) }
    }
    private var hostSupportsClientPiPFrameHold = false
    func setPiPRefresh(_ active: Bool) {
        let mode: UInt8 = active ? (hostSupportsClientPiPFrameHold ? 2 : 1) : 0
        sendPacket(88, Data([mode]))
    }
    func setPreviewPlaying(_ playing: Bool) { audio.setPaused(!playing) }
    func enterBackground() {
        inBackground = true; inputActive = false; send(RemoteInput(kind: "release"))
        pictureInPicture.allowAutomaticBackgroundTransition()
        guard pictureInPicture.keepsSessionInBackground else { disconnect(); return }
        if pipActive { return }
        // Only allow a short grace period for the requested PiP animation to finish.
        backgroundTask = UIApplication.shared.beginBackgroundTask(withName: "Finish PiP transition") { [weak self] in
            Task { @MainActor in self?.disconnect() }
        }
        backgroundTransition = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(3)) } catch { return }
            guard let self else { return }
            if !self.pipActive {
                self.disconnect()
            } else { self.finishBackgroundTransition() }
        }
    }
    func pictureInPictureEnded(restoring: Bool) {
        guard inBackground else { return }
        if restoring {
            backgroundTransition?.cancel()
            backgroundTransition = Task { [weak self] in
                do { try await Task.sleep(for: .seconds(3)) } catch { return }
                guard let self else { return }
                if self.inBackground { self.disconnect() }
            }
        } else { disconnect() }
    }
    @AppStorage("pencilControlsSide") var pencilControlsSide = "left"
    @AppStorage("pencilHoverFeedback") var pencilHoverFeedback = true
    @AppStorage("pencilSqueezeScrolling") var pencilSqueezeScrolling = true
    @Published var pencilSqueezeStatus = "Waiting for Pencil Pro squeeze (iPadOS 17.5 or later)."
    @Published var keyboardConnected = false
    private var inputMode = InputModePolicy()
    var explicitlyUnlocked: Bool { inputMode.userUnlocked }
    private func applyInputMode() { pencilMode = inputMode.pencil; lockRequested = inputMode.locked }
    func usePencilInput() {
        guard UIDevice.current.userInterfaceIdiom == .pad else { return }
        if textEntryMode == .keyboard { closeTextEntry() }
        inputMode.usePencil(); applyInputMode()
    }
    func usePointerInput() {
        if !portraitKeyboardActive && (directPencilWriting || textEntryMode == .keyboard) { closeTextEntry() }
        inputMode.usePointer(); applyInputMode()
    }
    func setPointerLockByUser(_ locked: Bool) {
        inputMode.userLock(locked); applyInputMode()
        if !locked { send(RemoteInput(kind: "release")) }
    }
    func setPencilModeByUser(_ pencil: Bool) {
        if pencil { usePencilInput() } else { usePointerInput() }
    }
    private func resetInputMode() { inputMode = InputModePolicy(); applyInputMode() }
    @Published var sessionMenuVisible = false
    @Published var controlsVisible = true
    /// The controls were opened by the person, so they stay until closed.
    var controlsOpenedByPerson = false
    func toggleControlsByPerson() {
        controlsOpenedByPerson = !controlsVisible
        controlsVisible.toggle()
    }
    @Published var lockRequested = false
    @Published var lockGranted = false
    @Published var inputActive = false
    @Published var pencilMode = UIDevice.current.userInterfaceIdiom == .pad && (UserDefaults.standard.object(forKey: "pencilMode") as? Bool ?? true) {
        didSet { UserDefaults.standard.set(pencilMode, forKey: "pencilMode") }
    }
    @Published var filesAvailable = false
    @Published var finderSendAvailable = false
    /// The Mac answers Touch Laptop "touchProbe" inputs with packet 97.
    var hostSupportsTouchProbe = false
    /// The Mac can play three-finger Spaces swipes live ("dockSwipe" inputs).
    var hostSupportsDockSwipe = false
    /// The Mac shows two-step window controls for direct touch and Pencil taps ("directClick").
    var hostSupportsWindowControls = false
    /// The Mac's double-click speed; the macOS default when the host doesn't say.
    var hostDoubleClickInterval = 0.5
    var touchProbeHandler: ((TouchProbeAnswer) -> Void)?
    @Published var fileStatus = ""
    private let inbox = FileInbox(
        destination: FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent("Received", isDirectory: true),
        temporary: FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("BareRemoteTransfers", isDirectory: true))
    @Published var dropBoxPanelVisible = false
    @Published var dropPhotosPickerVisible = false
    @Published var dropCameraVisible = false
    @Published var dropPasteAvailable = false
    var dropPasteSelected = false

    func sendDropCameraPhoto(_ image: UIImage) {
        guard connected, uploadsAvailable, !uploads.busy, !uploads.preparing else { return }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("DropCamera-" + UUID().uuidString)
        let file = directory.appendingPathComponent("Photo-\(UUID().uuidString.prefix(8)).jpg")
        do {
            guard let jpeg = image.jpegData(compressionQuality: 0.92) else {
                throw FileInbox.Failure.invalid("Could not export this camera photo.")
            }
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try jpeg.write(to: file, options: .atomic)
            uploads.sendFiles([file], paste: dropPasteSelected && dropPasteAvailable, removing: directory)
        } catch {
            try? FileManager.default.removeItem(at: directory)
            uploads.message = error.localizedDescription
        }
    }
    /// Every local presentation that owns hardware input must use the same gate.
    var remoteInputSuspendedByUI: Bool {
        textEntryMode == .voice || dropBoxPanelVisible || dropPhotosPickerVisible || dropCameraVisible || sessionMenuVisible
            || settingsVisible || technicalDetailsVisible
    }

    @Published var uploadsAvailable = false
    let uploads = MacFileUpload()
    /// Ask the Mac to send whatever is selected in Finder; it arrives in Files, no further taps.
    func sendMacSelectionToDevice() {
        guard connected, finderSendAvailable else { return }
        fileStatus = "Asking your Mac…"
        sendPacket(26, Data())
    }
    func showMacDropBox() {
        guard filesAvailable else { return }
        sendPacket(20, Data()); fileStatus = ""
    }
    @Published var cursorData: Data?
    @Published var settingsVisible = false
    @Published var clipboardAvailable = false
    @Published var shareMacClipboard = (UserDefaults.standard.object(forKey: "ShareClipboard") as? Bool) ?? true {
        didSet {
            UserDefaults.standard.set(shareMacClipboard, forKey: "ShareClipboard")
            configureClipboard()
        }
    }
    var clipboardTransferEnabled: Bool { connected && clipboardAvailable && shareMacClipboard }
    @Published var clipboardStatus = "Update the Mac host to use clipboard sharing."
    @Published var scrollSource = "Waiting for trackpad or mouse scrolling"
    @AppStorage("scrollDevice") var scrollDevice = "auto"
    @AppStorage("touchMode") var touchMode = "trackpad"
    @AppStorage("LargerTouchMenuBar") var largerTouchMenuBar = false
    var touchInputMode: TouchTrackpad.Mode { touchMode == "laptop" ? .laptop : .trackpad }
    @AppStorage("pinchZoomMode") var pinchZoomMode = "screen"
    @AppStorage("trackpadMomentum") var trackpadMomentum = true
    @AppStorage("reverseTrackpad") var reverseTrackpad = false
    @AppStorage("reverseMouse") var reverseMouse = true
    func scrollingDirection(continuous: Bool) -> Double {
        let trackpad = scrollDevice == "trackpad" || (scrollDevice == "auto" && continuous)
        return (trackpad ? reverseTrackpad : reverseMouse) ? -1 : 1
    }
    weak var video: RemoteVideoView? {
        didSet { video?.onNeedKeyframe = { [weak self] in Task { @MainActor in self?.sendPacket(81, Data()) } } }
    }
    /// Full Resolution is `false`; Adaptive (`true`) adapts bitrate to the connection and avoids periodic keyframe spikes.
    @Published var optimizedVideo = (UserDefaults.standard.object(forKey: "OptimizedVideo") as? Bool) ??
        (UserDefaults.standard.object(forKey: "SavedDevices") == nil && UserDefaults.standard.object(forKey: "MacAddress") == nil) {
        didSet { UserDefaults.standard.set(optimizedVideo, forKey: "OptimizedVideo") }
    }
    @Published var turnDisplayBlack = (UserDefaults.standard.object(forKey: "TurnDisplayBlack") as? Bool) ?? true {
        didSet {
            UserDefaults.standard.set(turnDisplayBlack, forKey: "TurnDisplayBlack")
            if connected { sendPacket(120, Data([turnDisplayBlack ? 1 : 0])) }
        }
    }
    /// Switch the video pipeline in place, keeping the connection and display attached.
    @Published var portraitInput = "keyboard"
    @Published var interfaceIsPortrait = UIScreen.main.bounds.height > UIScreen.main.bounds.width
    @Published var hostSupportsViewport = false
    /// iPad Portrait Mode was removed; the iPad never uses the portrait workspace.
    var portraitWorkspaceActive: Bool { false }
    private var customViewportActive: Bool { hostSupportsViewport && (UIDevice.current.userInterfaceIdiom == .phone || portraitWorkspaceActive) }
    var portraitKeyboardActive: Bool { connected && portraitWorkspaceActive && portraitInput == "keyboard" && homeIsActive && !remoteInputSuspendedByUI }
    var portraitTrackpadHandler: (([TouchTrackpad.Action]) -> Void)?
    private var viewportWork: Task<Void, Never>?
    private var lastViewport: RemoteDesktopViewport?
    private var lastViewportWindow: CGSize?
    private var lastViewportScale: CGFloat?
    private var pendingPhoneViewport: (viewport: RemoteDesktopViewport, window: CGSize, scale: CGFloat)?
    private var latestPortraitCanvasSize: CGSize?
    private var viewportRepair = ViewportRepairPolicy()
    private var lastGeometryMetadata = ""
    private var portraitPreviousLock: Bool?
    func refreshPortraitInput() {
        if UIDevice.current.userInterfaceIdiom == .phone {
            viewportWork?.cancel(); pendingPhoneViewport = nil
            lastViewport = nil; lastViewportWindow = nil; viewportRepair = ViewportRepairPolicy()
            return
        }
        if portraitWorkspaceActive {
            if portraitPreviousLock == nil { portraitPreviousLock = lockRequested }
            if pencilMode { usePointerInput() }
            setPointerLockByUser(false)
            closeTextEntry()
            portraitKeyboardEpoch = UUID()
        } else {
            closeTextEntry(); viewportWork?.cancel(); lastViewport = nil; lastViewportWindow = nil; latestPortraitCanvasSize = nil; viewportRepair = ViewportRepairPolicy()
            if hostSupportsViewport { sendPacket(111, Data()) }
            if let locked = portraitPreviousLock { setPointerLockByUser(locked); portraitPreviousLock = nil }
            updateDisplayOrientation()
        }
    }
    func invalidatePortraitViewport() {
        viewportWork?.cancel(); lastViewport = nil; lastViewportWindow = nil; viewportRepair = ViewportRepairPolicy()
    }
    func reportPhoneViewport() {
        guard UIDevice.current.userInterfaceIdiom == .phone, !viewportHold, let video, let window = video.window else { return }
        // The scene window tracks fold/rotation and retains its size when the software keyboard overlays it.
        // Use its system safe area, independent of the SwiftUI canvas's keyboard layout proposal.
        refreshPhoneKeyboardAvoidance(duration: 0)
        let keyboardPresented = floatingKeyboardPresented || textEntryMode == .keyboard ||
            phoneKeyboardFrameInWindow?.intersects(window.bounds) == true
        if keyboardPresented && lastViewportWindow == window.bounds.size {
            viewportWork?.cancel(); pendingPhoneViewport = nil
            return
        }
        reportPortraitViewport(keyboardPresented ? phoneViewportSize(in: window) : video.desktopViewportSize)
    }
    private func phoneViewportSize(in window: UIWindow) -> CGSize {
        window.bounds.inset(by: window.safeAreaInsets).insetBy(dx: RemoteVideoView.phoneCornerInset, dy: RemoteVideoView.phoneCornerInset).size
    }
    private func initialPhoneViewport() -> RemoteDesktopViewport? {
        guard UIDevice.current.userInterfaceIdiom == .phone,
              let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene })
                .first(where: { $0.activationState == .foregroundActive && $0.keyWindow != nil }),
              let window = scene.keyWindow else { return nil }
        let size = phoneViewportSize(in: window)
        let scale = window.traitCollection.displayScale
        return RemoteDesktopViewport.fitting(width: size.width, height: size.height, scale: scale)
    }
    func reportPortraitViewport(_ size: CGSize) {
        let phone = UIDevice.current.userInterfaceIdiom == .phone
        if phone && (video?.window == nil || viewportHold) { return }
        if portraitWorkspaceActive || phone { latestPortraitCanvasSize = size }
        let scale = phone ? (video?.traitCollection.displayScale ?? 0) : UIScreen.main.scale
        guard customViewportActive, connected, homeIsActive, !remoteInputSuspendedByUI,
              let viewport = RemoteDesktopViewport.fitting(width:size.width,height:size.height,scale:scale) else { return }
        let windowSize = video?.window?.bounds.size ?? UIScreen.main.bounds.size
        // A system-keyboard safe-area change is not a window/display resize.
        // Recalibration explicitly invalidates this cache once on mode entry.
        if !phone && lastViewport != nil && lastViewportWindow == windowSize && lastViewportScale == scale { return }
        if phone, let pendingPhoneViewport, pendingPhoneViewport.viewport == viewport,
           pendingPhoneViewport.window == windowSize, pendingPhoneViewport.scale == scale { return }
        viewportWork?.cancel()
        pendingPhoneViewport = nil
        if viewport == lastViewport {
            lastViewportWindow = windowSize
            lastViewportScale = scale
            return
        }
        let generation = token
        if phone { pendingPhoneViewport = (viewport, windowSize, scale) }
        viewportWork = Task { @MainActor [weak self] in
            // The first report after connecting is part of "Preparing desktop": don't debounce it.
            guard let self0 = self else { return }
            if self0.desktopSettled && !self0.viewportImmediate { do { try await Task.sleep(for: .milliseconds(700)) } catch { return } }
            guard let self, self.token == generation else { return }
            if phone { self.pendingPhoneViewport = nil }
            guard self.connected, self.homeIsActive,
                  self.customViewportActive, !self.remoteInputSuspendedByUI,
                  (self.video?.window?.bounds.size ?? UIScreen.main.bounds.size) == windowSize,
                  !phone || self.video?.traitCollection.displayScale == scale else { return }
            self.lastViewport = viewport; self.lastViewportWindow = windowSize
            self.lastViewportScale = scale
            self.viewportRepair = ViewportRepairPolicy()
            self.sendViewport(viewport)
        }
    }
    private func reconcilePortraitViewport() {
        if UIDevice.current.userInterfaceIdiom == .phone { reportPhoneViewport() }
        let canvasSize = video?.bounds.size ?? .zero
        let metadata = "Viewport mode=\(portraitWorkspaceActive) portrait=\(interfaceIsPortrait) canvas=\(Int(canvasSize.width))x\(Int(canvasSize.height)) source=\(hostConfiguration?.logicalWidth ?? 0)x\(hostConfiguration?.logicalHeight ?? 0) target=\(lastViewport?.width ?? 0)x\(lastViewport?.height ?? 0)"
        if metadata != lastGeometryMetadata { lastGeometryMetadata = metadata; reportPencilText(metadata) }
        guard customViewportActive, connected, homeIsActive, !remoteInputSuspendedByUI else { return }
        if lastViewport == nil, let size = latestPortraitCanvasSize {
            if UIDevice.current.userInterfaceIdiom != .phone { reportPortraitViewport(size) }
            return
        }
        if UIDevice.current.userInterfaceIdiom == .phone,
           floatingKeyboardPresented || textEntryMode == .keyboard || phoneKeyboardFrameInWindow != nil { return }
        guard let expected = lastViewport, let info = hostConfiguration,
              lastViewportWindow == (video?.window?.bounds.size ?? UIScreen.main.bounds.size) else { return }
        if viewportRepair.observe(expected:expected,sourceWidth:info.logicalWidth,sourceHeight:info.logicalHeight,
                                  now:ProcessInfo.processInfo.systemUptime) {
            reportPencilText("Viewport repair: restoring expected \(expected.width)x\(expected.height)")
            sendViewport(expected)
        }
    }
    private func sendViewport(_ viewport: RemoteDesktopViewport) {
        viewportSendCount += 1
        if UIDevice.current.userInterfaceIdiom == .phone {
            let payload = ["width": viewport.width, "height": viewport.height, "keyboardWorkspace": true] as [String: Any]
            if let data = try? JSONSerialization.data(withJSONObject: payload) { sendPacket(111, data) }
        } else if let data = try? JSONEncoder().encode(viewport) {
            sendPacket(111, data)
        }
    }
    private var orientationWork: Task<Void, Never>?
    @Published private(set) var orientationCover = false
    private var orientationCoverTask: Task<Void, Never>?
    /// The device turned. Show the cover at once while the Mac switches its display to match.
    /// iPad asks the Mac to turn its display; iPhone asks for a display the new shape.
    private var coverPortrait: Bool?
    func windowOrientationChanged() {
        guard connected else { return }
        let portrait = currentPortrait, previous = coverPortrait
        coverPortrait = portrait
        if UIDevice.current.userInterfaceIdiom == .phone {
            guard hostSupportsViewport, desktopSettled, let previous, previous != portrait else { return }
            viewportImmediate = true // Don't wait out the resize delay behind the cover.
        } else {
            guard UIDevice.current.userInterfaceIdiom == .pad, hostSupportsOrientation, !customViewportActive,
                  let sent = lastSentPortrait, portrait != sent else { return }
        }
        orientationCoverTask?.cancel()
        orientationCover = true
        let epoch = videoFormatEpoch, generation = token
        updateDisplayOrientation()
        orientationCoverTask = Task { @MainActor [weak self] in
            let started = ContinuousClock.now
            while let self, !Task.isCancelled, self.token == generation, self.videoFormatEpoch == epoch,
                  started.duration(to: .now) < .seconds(3) {
                try? await Task.sleep(for: .milliseconds(100))
            }
            try? await Task.sleep(for: .milliseconds(450))
            guard !Task.isCancelled else { return }
            if UIDevice.current.userInterfaceIdiom == .phone { self?.viewportImmediate = false }
            self?.orientationCover = false
        }
    }
    private var lastSentPortrait: Bool?
    private var hostSupportsOrientation = false
    private var currentPortrait: Bool {
        if let orientation = video?.window?.windowScene?.interfaceOrientation, orientation != .unknown {
            return orientation.isPortrait
        }
        if let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first(where: {
            $0.activationState == .foregroundActive || $0.activationState == .foregroundInactive
        }), scene.interfaceOrientation != .unknown { return scene.interfaceOrientation.isPortrait }
        return interfaceIsPortrait // Keep the last known orientation while backgrounded.
    }
    func updateDisplayOrientation() {
        guard connected, hostSupportsOrientation else { return }
        let portrait = currentPortrait
        if interfaceIsPortrait != portrait {
            interfaceIsPortrait = portrait
            refreshPortraitInput()
        }
        guard !customViewportActive else { return }
        guard portrait != lastSentPortrait else { return }
        orientationWork?.cancel()
        let generation = token
        orientationWork = Task { @MainActor [weak self] in
            do { try await Task.sleep(for: .milliseconds(UIDevice.current.userInterfaceIdiom == .pad ? 150 : 500)) } catch { return }
            guard let self, self.connected, self.token == generation, self.currentPortrait == portrait else { return }
            self.lastSentPortrait = portrait
            self.sendPacket(110, Data([portrait ? 1 : 0]))
        }
    }
    @Published private var phoneKeyboardFrame: CGRect?
    var phoneKeyboardFrameInWindow: CGRect? {
        if phoneMacKeyboardPresented { return phoneMacKeyboardFrame }
        guard let frame = phoneKeyboardFrame, let window = video?.window else { return nil }
        return window.convert(frame, from: window.screen.coordinateSpace)
    }
    private var lastPhoneTargetY: CGFloat?
    private var phoneManualKeyboardAnchorY: CGFloat?

    func notePhoneKeyboardTarget(_ y: CGFloat) {
        guard y.isFinite, (0...1).contains(y) else { return }
        lastPhoneTargetY = y
        if phoneKeyboardFrameInWindow != nil {
            phoneManualKeyboardAnchorY = y
            refreshPhoneKeyboardAvoidance()
        }
    }
    func phoneKeyboardChanged(_ notification: Notification) {
        if notification.name == UIResponder.keyboardWillHideNotification && !phoneMacKeyboardPresented {
            dismissFloatingKeyboard()
            phoneManualKeyboardAnchorY = nil
        }
        phoneKeyboardFrame = notification.name == UIResponder.keyboardWillHideNotification ? nil : notification.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? CGRect
        let duration = notification.userInfo?[UIResponder.keyboardAnimationDurationUserInfoKey] as? Double ?? 0.2
        refreshPhoneKeyboardAvoidance(duration:duration)
    }
    /// The landscape shortcut row floats just above the Mac keyboard (not part of its frame), so the focused field
    /// must clear it too. The iOS keyboard's own frame already includes its shortcut bar.
    private var shortcutRowHeight: CGFloat {
        phoneMacKeyboardPresented && !halfFoldActive && (UserDefaults.standard.object(forKey: "ShortcutRow") as? Bool ?? true) ? 52 : 0
    }
    private func refreshPhoneKeyboardAvoidance(duration: Double = 0.2) {
        guard let video else { return }
        guard connected, (textEntryMode == .keyboard || floatingKeyboardPresented), let frame = phoneKeyboardFrameInWindow, let window = video.window else {
            video.setKeyboardAvoidance(0,duration:duration); return
        }
        let keyboard = video.convert(frame, from: window)
        guard keyboard.intersects(video.bounds), keyboard.width > video.bounds.width * 0.7 else {
            video.setKeyboardAvoidance(0,duration:duration); return
        }
        let base = video.contentRect.offsetBy(dx:0,dy:-video.keyboardAvoidanceOffset)
        let offset = PhoneKeyboardVisibility.offset(content: base,
            field: textFocus.editable || textFocus.secure == true ? textFocus.rect : nil, keyboardTop: keyboard.minY - shortcutRowHeight,
            fallbackY: phoneManualKeyboardAnchorY ?? lastPhoneTargetY ?? (video as? InputVideoView)?.cursorPoint.y)
        video.setKeyboardAvoidance(offset,duration:duration)
    }
    func setVideoMode(optimized: Bool) {
        guard optimizedVideo != optimized else { return }
        optimizedVideo = optimized
        if connected { sendPacket(84, Data([optimized ? 1 : 0])) }
    }
    private func sendPacket(_ type: UInt8, _ data: Data) {
        guard connected, let link else { return }
        RemoteLink.queue.async { link.send(type, data) }
    }
    func configureClipboard() {
        guard clipboardAvailable else { return }
        sendPacket(9, Data([shareMacClipboard ? 1 : 0]))
        clipboardStatus = shareMacClipboard ? "Clipboard sharing is on." : "Clipboard sharing is off."
    }
    func requestClipboard() {
        guard clipboardTransferEnabled else { return }
        sendPacket(11, Data()); clipboardStatus = "Requesting Mac clipboard…"
    }
    func sendClipboard(_ text: String) {
        guard clipboardTransferEnabled else { return }
        guard let data = text.data(using: .utf8), data.count <= 1_048_576 else { clipboardStatus = "Text is larger than 1 MB."; return }
        sendPacket(10, data); clipboardStatus = "Sent text to the Mac clipboard. Use Command-V on the Mac to paste."
    }
    private var link: RemoteLink?
    private var token = UUID()
    private var pendingFormat: Data?
    private var keyboardHeartbeat: Task<Void, Never>?
    private var audioLink: RemoteLink?
    private var audioNonce: String?
    private var audioRetries = 0
    private var retiredAudioIn: UInt64 = 0
    private var retiredAudioOut: UInt64 = 0
    @Published var audioLaneStatus = "Shared TCP (Float32 fallback)"
    @Published var audioPlaybackReport: AudioPlaybackStatus?
    private let audio = RemoteAudioPlayer()
    @Published private(set) var savedDevices: [SavedDevice] = []
    init() {
        // Save the resolved default before the first successful pairing writes MacAddress.
        if UserDefaults.standard.object(forKey: "OptimizedVideo") == nil {
            UserDefaults.standard.set(optimizedVideo, forKey: "OptimizedVideo")
        }

        audio.onStatus = { [weak self] report in
            Task { @MainActor in
                guard let self else { return }
                self.audioPlaybackReport = report
                self.audioPlaybackStatus = "\(report.state) • \(report.route.isEmpty ? "No output route" : report.route) • volume \(Int(report.volume * 100))% • peak \(Int(min(1, report.peak) * 100))% • \(report.packets) packets • \(report.framesPlayed) frames rendered • \(report.source)"
                if let data = try? JSONEncoder().encode(report) { self.sendPacket(41, data) }
            }
        }
        if let data = UserDefaults.standard.data(forKey: "SavedDevices"),
           let devices = try? JSONDecoder().decode([SavedDevice].self, from: data) {
            savedDevices = devices
        }
        loadSavedPairing()
        if hasSavedPairing { remember(address) }
        mirrorShareTargets()
        #if DEBUG && targetEnvironment(simulator)
        if ProcessInfo.processInfo.arguments.contains("--design-home") {
            savedDevices = [SavedDevice(address: "mac-studio.example", name: "Mac Studio · Design Preview")]
        }
        #endif
    }
    private func persistDevices() {
        if let data = try? JSONEncoder().encode(savedDevices) { UserDefaults.standard.set(data, forKey: "SavedDevices") }
        mirrorShareTargets()
    }
    /// Copies the saved Macs and their pairing keys to the App Group so the share sheet can
    /// send without opening this app. The originals are left exactly as they are.
    private func mirrorShareTargets() {
        let port = connectionPort
        let macs = savedDevices.compactMap { device -> SharedMac? in
            guard let secret = PairingKeychain.read(pairingAccount(device.address)) else { return nil }
            return SharedMac(address: device.address, name: device.name, secret: secret, port: port)
        }
        SharedPairings.save(macs)
        ShareSuggestions.donate(macs)
    }
    private func remember(_ address: String, hostName: String? = nil) {
        let address = address.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard PairingKeychain.read(pairingAccount(address)) != nil else { return }
        let routes = pendingRoutes.removeValue(forKey: address)
        if let i = savedDevices.firstIndex(where: { $0.address == address }) {
            if let hostName, !savedDevices[i].customName { savedDevices[i].name = hostName }
            if let routes { savedDevices[i].localHost = routes.local; savedDevices[i].lanAddress = routes.lan }
        } else {
            let fallback = address == "100.64.0.1" || address.hasPrefix("my-mac.") ? "Mac Studio" : address
            savedDevices.append(SavedDevice(address: address, name: hostName ?? fallback, localHost: routes?.local, lanAddress: routes?.lan))
        }
        persistDevices()
    }
    func connect(to device: SavedDevice) {
        address = device.address; loadSavedPairing()
        guard hasSavedPairing else { status = "Pairing missing. Enter the Mac’s code to pair again."; return }
        connect()
    }
    func rename(_ device: SavedDevice, name: String) {
        let name = String(name.trimmingCharacters(in: .whitespacesAndNewlines).prefix(80))
        guard !name.isEmpty, let i = savedDevices.firstIndex(where: { $0.id == device.id }) else { return }
        savedDevices[i].name = name; savedDevices[i].customName = true; persistDevices()
    }
    func forget(_ device: SavedDevice) {
        PairingKeychain.forget(pairingAccount(device.address))
        savedDevices.removeAll { $0.id == device.id }; persistDevices()
        if address.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == device.address { loadSavedPairing() }
    }
    func loadSavedPairing() {
        let host = address.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let saved = PairingKeychain.read(pairingAccount(host))
        hasSavedPairing = saved != nil; code = saved ?? ""
    }
    func forgetPairing() {
        let host = address.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        PairingKeychain.forget(pairingAccount(host)); savedDevices.removeAll { $0.address == host }; persistDevices()
        code = ""; hasSavedPairing = false
    }
    /// Local routes learned from a scanned QR code, kept until the connection has saved the Mac.
    var pendingRoutes: [String: (local: String?, lan: String?)] = [:]
    private var routeToken = UUID()
    private var activeEndpoint: String?

    private func routeCandidates(for host: String) -> [String] {
        let key = host.lowercased()
        let saved = savedDevices.first { $0.address == key }
        let pending = pendingRoutes[key]
        return [pending?.local ?? saved?.localHost, pending?.lan ?? saved?.lanAddress].compactMap { $0 }
    }

    /// The first local route that answers a paired handshake within a moment, if any.
    private static func firstReachable(_ hosts: [String], code: String, port: UInt16) async -> String? {
        await withTaskGroup(of: (host: String?, timer: Bool).self) { group in
            for host in hosts {
                group.addTask { (await HostAvailabilityProbe.check(host: host, code: code, port: port) ? host : nil, false) }
            }
            group.addTask { try? await Task.sleep(for: .milliseconds(1600)); return (nil, true) }
            var failed = 0
            while let result = await group.next() {
                if let host = result.host { group.cancelAll(); return host }
                if result.timer { break }
                failed += 1
                if failed == hosts.count { break } // Every local route said no, so don't wait out the timer.
            }
            group.cancelAll(); return nil
        }
    }

    /// Tries the Mac's local-network routes first, then falls back to its Tailscale address.
    func connect(savePairing: Bool = false) {
        let host = address.trimmingCharacters(in: .whitespacesAndNewlines)
        let candidates = routeCandidates(for: host)
        let pairingCode = String(code.filter { !$0.isWhitespace }).lowercased()
        guard !candidates.isEmpty, pairingCode.count == 32, !host.contains(":"), !host.contains("/") else {
            connectDirect(savePairing: savePairing, endpoint: nil); return
        }
        disconnect()
        let routeID = UUID(); routeToken = routeID
        connecting = true; connectingAddress = host; status = "Connecting…"
        let port = connectionPort
        Task { @MainActor [weak self] in
            let chosen = await Self.firstReachable(candidates, code: pairingCode, port: port)
            guard let self, self.routeToken == routeID else { return }
            self.connectDirect(savePairing: savePairing, endpoint: chosen)
        }
    }

    private func connectDirect(savePairing: Bool, endpoint: String?) {
        disconnect(); let generation = UUID(); token = generation
        activeEndpoint = endpoint
        let host = address.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !host.contains(":"), !host.contains("/"), !host.isEmpty else { status = "Enter the Mac hostname or IPv4 address, without a port or https://."; return }
        do {
            let pairingCode = String(code.filter { !$0.isWhitespace }).lowercased()
            let parameters = try RemoteLink.parameters(code: pairingCode)
            let link = RemoteLink(NWConnection(host: NWEndpoint.Host(endpoint ?? host), port: NWEndpoint.Port(rawValue: connectionPort)!, using: parameters))
            self.link = link; connecting = true; connectingAddress = host; status = "Connecting…"
            let inbox = self.inbox
            let audio = self.audio
            audio.beginSession(generation)
            RemoteLink.queue.async { inbox.start(session: generation) }
            link.onWaiting = { [weak self] message in Task { @MainActor in
                guard let self, self.token == generation else { return }
                self.status = "Waiting for network. Check Tailscale or your Wi-Fi. \(message)"
            } }
            link.onReady = { [weak self] in Task { @MainActor in
                guard let self, self.token == generation else { return }
                self.connecting = false; self.connectingAddress = nil; self.connected = true; self.uploads.bind(link); self.resetInputMode(); self.status = "Connected"
                UserDefaults.standard.set(host, forKey: "MacAddress")
                // A code that connected is valid, so remember it without asking.
                self.hasSavedPairing = PairingKeychain.save(pairingCode, account: self.pairingAccount(host)) || self.hasSavedPairing
                if self.hasSavedPairing { self.remember(host) }
                self.connectionStarted = Date()
                self.dismissFloatingKeyboard(); self.phoneKeyboardFrame = nil; self.lastPhoneTargetY = nil; self.phoneManualKeyboardAnchorY = nil; self.hostSupportsOrientation = false; self.hostSupportsViewport = false; self.hostSupportsRawKeyboard = false; self.hostSupportsFullKeyboard = false; self.hostSupportsWindowScreenshot = false; self.portraitFullModifiers = 0; self.lastViewport = nil; self.lastViewportWindow = nil; self.pendingPhoneViewport = nil; self.latestPortraitCanvasSize = nil; self.viewportRepair = ViewportRepairPolicy(); self.lastGeometryMetadata = ""; self.viewportWork?.cancel(); self.orientationWork?.cancel()
                let viewport = self.initialPhoneViewport()
                self.beginSettling(); self.helloViewport = viewport
                let portrait = viewport.map { $0.height > $0.width } ?? self.currentPortrait
                self.lastSentPortrait = portrait; self.coverPortrait = self.currentPortrait
                var hello = Data([self.optimizedVideo ? 1 : 0, 2, self.turnDisplayBlack ? 1 : 0, 1, portrait ? 1 : 0])
                if let viewport, let geometry = try? JSONEncoder().encode(viewport) {
                    hello.append(geometry)
                }
                self.sendPacket(59, hello)
                self.sendPacket(119, Data(UIDevice.current.name.prefix(64).utf8.prefix(256)))
                self.startBatteryMonitoring()
                self.setTextMonitoring(self.homeIsActive)
                self.sendPacket(30, Data())
                self.startKeyboardHeartbeat(generation: generation)
                UIApplication.shared.isIdleTimerDisabled = true
            } }
            link.onClose = { [weak self] reason in Task { @MainActor in
                guard let self, self.token == generation else { return }
                self.disconnect()
                self.status = reason == "Connection ended" || reason == "Incomplete packet"
                    ? "The connection closed. Check Tailscale or your Wi-Fi and make sure Mac Mirroring is running on the Mac."
                    : reason
            } }
            var videoReceipt = Data() // Transport-queue confined; echoed after consuming its frame.
            link.onPacket = { [weak self, weak link] type, data in
                if type == 7 || type == 70 || type == 71 { audio.receive(data, signed16: type == 70, compressed: type == 71, session: generation); return }
                if type == 83, data.count == 8 { videoReceipt = data; return }
                if type == 2 {
                    let receipt = videoReceipt; videoReceipt = Data()
                    link?.pauseReceiving()
                    DispatchQueue.main.async { [weak self, weak link] in
                        defer { RemoteLink.queue.async { if receipt.count == 8 { link?.send(82, receipt) }; link?.resumeAfterClassification() } }
                        guard let self, self.token == generation, let video = self.video else { return }
                        if video.format == nil, let format = self.pendingFormat { video.configure(format) }
                        if !self.pictureInPicture.paused { video.enqueue(data) }
                    }
                    return
                }
                if type == 27, data.count <= 1024, let result = try? JSONDecoder().decode([String: AnyCodableValue].self, from: data) {
                    let message = result["message"]?.text ?? ""
                    let ok = result["ok"]?.flag ?? false
                    DispatchQueue.main.async { [weak self] in
                        guard let self, self.token == generation else { return }
                        if !ok { self.fileStatus = message } else if self.fileStatus == "Asking your Mac…" { self.fileStatus = message }
                    }
                    return
                }
                if [UInt8(21), 22, 23, 25].contains(type) {
                    if let reply = inbox.receive(type: type, data: data, session: generation) {
                        if let payload = try? JSONEncoder().encode(reply) { link?.send(24, payload) }
                        let message = reply.state == "complete" ? "Saved \(reply.message) in Files → On My \(UIDevice.current.userInterfaceIdiom == .phone ? "iPhone" : "iPad") → Mac Mirroring → Received" : reply.state == "error" ? reply.message : inbox.status
                        DispatchQueue.main.async { [weak self] in
                            guard let self, self.token == generation else { return }; self.fileStatus = message
                        }
                    }
                    return
                }
                // A single ordered main-queue consumer preserves H.264 dependencies.
                DispatchQueue.main.sync {
                    guard let self, self.token == generation else { return }
                    if type == 95, data.count <= 64, let offer = String(data: data, encoding: .utf8), UUID(uuidString: offer) != nil {
                        self.connecting = false; self.connectingAddress = nil; self.connected = false
                        self.keyboardHeartbeat?.cancel(); self.keyboardHeartbeat = nil
                        UIApplication.shared.isIdleTimerDisabled = false
                        self.takeoverOffer = offer; self.status = "Another session is active"
                        return
                    }
                    if type == 94, data.count <= 4096, let reason = String(data: data, encoding: .utf8) {
                        self.disconnect(); self.status = reason; return
                    }
                    if type == 24, data.count <= 4096, let reply = try? JSONDecoder().decode(FileReply.self, from: data) { self.uploads.reply(reply); return }
                    if type == 51 { self.receivePing(data); return }
                    if type == 97, data.count <= 256, let answer = try? JSONDecoder().decode(TouchProbeAnswer.self, from: data) {
                        self.touchProbeHandler?(answer); return
                    }
                    if type == 115, data.count == 1, data.first == 0 || data.first == 1 {
                        self.showScreenshotResult(data.first == 1); return
                    }
                    if type == 113, data.count == 1 {
                        self.portraitKeyboardStatus = data.first == 1 ? "" : "Allow Remote Control on the Mac"
                        return
                    }
                    if type == 44, data.count <= 16384 {
                        self.hostConfiguration = try? JSONDecoder().decode(StreamConfigurationDiagnostics.self, from:data)
                        if let info = self.hostConfiguration {
                            self.video?.setPhoneDesktopSize(width: info.logicalWidth, height: info.logicalHeight)
                        }
                        if self.homeIsActive { self.updateDisplayOrientation(); self.reconcilePortraitViewport() }
                        self.evaluateDesktopSettled()
                        return
                    }
                    if type == 90, data.count <= 1024, let focus = try? JSONDecoder().decode(RemoteTextFocus.self, from: data) {
                        self.updateRemoteTextFocus(focus); return
                    }
                    if type == 99, data.count <= 2048, let result = try? JSONDecoder().decode(RemoteTextResult.self, from: data) {
                        self.acknowledgeLiveKeyboard(result); return
                    }
                    if type == 92, data.count <= 2048, let result = try? JSONDecoder().decode(RemoteTextResult.self, from: data), self.textRequest == result.request {
                        self.textInsertionPending = false; self.textInsertionStatus = result.message
                        if self.pendingReturn.take(result) {
                            Task { @MainActor [weak self] in
                                try? await Task.sleep(for: .milliseconds(150))
                                self?.pressEnter()
                            }
                        }
                        if result.success && !self.keepTextPanelOpen { self.closeTextEntry() }
                        else { self.textRequest = nil; self.textInsertionResult = result }
                        return
                    }
                    if type == 45, data.count <= 4096, let report = try? JSONDecoder().decode(HostPerformanceDiagnostics.self, from: data) {
                        let now = ProcessInfo.processInfo.systemUptime
                        if let last = self.lastEncoded, now > last.time { self.encodedFPS = Double(max(0, report.encodedFrames - last.frames)) / (now - last.time) }
                        self.lastEncoded = (now, report.encodedFrames); self.hostPerformance = report; return
                    }
                    if type == 8 {
                        self.connecting = false; self.connectingAddress = nil
                        if let metadata = try? JSONDecoder().decode([String: String].self, from: data),
                           let name = metadata["name"], !name.isEmpty {
                            self.remember(host, hostName: String(name.prefix(80)))
                            self.filesAvailable = metadata["files"] == "files-v1"
                            self.hostSupportsClientPiPFrameHold = metadata["clientPiPFrameHold"] == "v1"
                            self.uploadsAvailable = metadata["fileUpload"] == "v1"
                            self.finderSendAvailable = metadata["finderSend"] == "v1"
                            self.dropPasteAvailable = metadata["dropPaste"] == "v1"
                            self.hostSupportsViewport = metadata["desktopViewport"] == "v1"
                            self.hostSupportsRawKeyboard = metadata["rawKeyboard"] == "v1"
                            self.hostSupportsFullKeyboard = metadata["fullKeyboard"] == "v1"
                            self.hostSupportsWindowScreenshot = metadata["windowScreenshot"] == "v1"
                            if !self.hostSupportsFullKeyboard && self.portraitInput == "full" { self.portraitInput = "keyboard" }
                            self.hostSupportsOrientation = metadata["displayOrientation"] == "v1"
                            self.refreshPortraitInput()
                            self.updateDisplayOrientation()
                            self.hostSupportsTouchProbe = metadata["touchProbe"] == "v1"
                            self.hostSupportsDockSwipe = metadata["dockSwipe"] == "v1"
                            self.hostSupportsWindowControls = metadata["windowControls"] == "v1"
                            self.hostSupportsLiveText = metadata["liveText"] == "v1"
                            self.hostSupportsDirectScribble = metadata["directScribble"] == "v1"
                            let interval = metadata["doubleClickInterval"].flatMap(Double.init) ?? 0.5
                            self.hostDoubleClickInterval = interval.isFinite ? min(1.0, max(0.2, interval)) : 0.5
                            self.clipboardAvailable = metadata["clipboard"] == "text-v1"
                            self.configureClipboard()
                            if let nonce = metadata["audioLaneNonce"] { self.startAudioLane(host: host, code: pairingCode, nonce: nonce, generation: generation) }
                        }
                        return
                    }
                    if type == 12, data.count <= 262_144 {
                        self.cursorData = data; self.video?.configureCursor(data); return
                    }
                    if type == 10, !self.inBackground, self.clipboardTransferEnabled, data.count <= 1_048_576, let text = String(data: data, encoding: .utf8) {
                        UIPasteboard.general.setItems([["public.utf8-plain-text": text]], options: [.localOnly: true])
                        self.clipboardStatus = "Mac text copied to the iPad clipboard. Paste it in any iPad app."
                        return
                    }
                    if type == 40, data.count <= 4096, let report = try? JSONDecoder().decode(AudioCaptureStatus.self, from: data) {
                        self.audioCaptureStatus = "Mac capture: \(report.packets) packets • peak \(Int(min(1, report.peak) * 100))% • \(report.sent) sent • \(report.dropped) dropped"
                        return
                    }

                    if type == 121, data.count <= 1024, let info = try? JSONDecoder().decode([String: String].self, from: data) {
                        let bundle = info["bundle"].flatMap { $0.isEmpty ? nil : String($0.prefix(200)) }
                        if self.frontAppBundle != bundle { self.frontAppBundle = bundle }
                        return
                    }
                    if type == 1 { self.videoFormatEpoch += 1; self.pendingFormat = data; self.video?.configure(data) }

                }
            }
            link.start()
            DispatchQueue.main.asyncAfter(deadline: .now() + 15) { [weak self] in
                guard let self, self.token == generation, self.connecting, self.takeoverOffer == nil, !self.connected else { return }
                self.disconnect(); self.status = "Cannot reach the Mac. Check Tailscale or your Wi-Fi, make sure the Mac is awake, and check that Mac Mirroring is running."
            }
        } catch { status = "Enter the 32-character pairing code shown on the Mac." }
    }
    private func startAudioLane(host: String, code: String, nonce: String, generation: UUID) {
        guard connected, token == generation, audioLink == nil, UUID(uuidString: nonce) != nil else { return }
        do {
            let lane = RemoteLink(NWConnection(host: NWEndpoint.Host(activeEndpoint ?? host), port: NWEndpoint.Port(rawValue: connectionPort)!, using: try RemoteLink.parameters(code: code)))
            audioLink = lane; audioNonce = nonce; audioLaneStatus = "Opening dedicated encrypted audio connection…"
            let audio = self.audio
            lane.onReady = { [weak lane] in lane?.send(60, Data(nonce.utf8)) }
            lane.onPacket = { [weak self] type, data in
                if type == 70 || type == 71 { audio.receive(data, signed16: type == 70, compressed: type == 71, session: generation) }
                if type == 61 { Task { @MainActor in
                    guard let self, self.token == generation else { return }
                    self.audioLaneStatus = "Dedicated encrypted audio connection"; self.audioRetries = 0
                } }
                if type == 51 { Task { @MainActor in
                    guard let self, self.token == generation else { return }; self.receivePing(data, audio: true)
                } }
            }
            lane.onClose = { [weak self, weak lane] reason in
                let incoming = lane?.receivedBytes ?? 0, outgoing = lane?.sentBytes ?? 0
                Task { @MainActor in
                guard let self, self.token == generation, self.audioLink === lane else { return }
                self.retiredAudioIn += incoming; self.retiredAudioOut += outgoing
                self.audioLink = nil; self.audioLaneStatus = "Shared encrypted audio — retrying dedicated connection"
                self.reportPencilText("Audio lane closed: \(reason.prefix(100))")
                self.audioRetries = min(5, self.audioRetries + 1)
                let delay = min(30, 1 << self.audioRetries)
                try? await Task.sleep(for: .seconds(delay))
                self.startAudioLane(host: host, code: code, nonce: nonce, generation: generation)
                }
            }
            lane.start()
            Task { @MainActor [weak self, weak lane] in
                do { try await Task.sleep(for: .seconds(10)) } catch { return }
                guard let self, let lane, self.token == generation, self.audioLink === lane,
                      self.audioLaneStatus.hasPrefix("Opening") else { return }
                RemoteLink.queue.async { lane.close("Audio handshake timed out") }
            }
        } catch { audioLaneStatus = "Shared TCP fallback" }
    }
    func send(_ original: RemoteInput) {
        var event = original
        if fullMacKeyboardActive { event.modifiers |= portraitFullModifiers }
        if portraitWorkspaceActive && portraitInput != "full" && ((event.kind == "button" && event.down) || event.kind == "countedClick" || event.kind == "directClick" || (event.kind == "key" && event.down)) {
            portraitKeyboardEpoch = UUID()
        }
        // A remote click can move the caret within the SAME field, so the AX
        // focus token alone is insufficient: reset local correction context.
        if event.kind == "button", event.down, textEntryMode == .keyboard, hostSupportsLiveText {
            resetLiveKeyboard()
        }
        guard connected, let link, let data = try? JSONEncoder().encode(event.withMacArrowFlags) else { return }
        RemoteLink.queue.async { link.send(3, data) }
    }
    private var batteryObservers: [NSObjectProtocol] = []
    private var previousBatteryMonitoring = false
    private func startBatteryMonitoring() {
        guard batteryObservers.isEmpty else { sendBatteryStatus(); return }
        previousBatteryMonitoring = UIDevice.current.isBatteryMonitoringEnabled
        UIDevice.current.isBatteryMonitoringEnabled = true
        for name in [UIDevice.batteryLevelDidChangeNotification, UIDevice.batteryStateDidChangeNotification] {
            batteryObservers.append(NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor in self?.sendBatteryStatus() }
            })
        }
        sendBatteryStatus()
    }
    func sendBatteryStatus() {
        guard connected, !batteryObservers.isEmpty else { return }
        let device = UIDevice.current
        let percent: Int? = device.batteryLevel >= 0 ? Int((device.batteryLevel * 100).rounded()) : nil
        let state: RemoteBatteryStatus.State
        switch device.batteryState {
        case .charging: state = .charging
        case .full: state = .full
        case .unplugged: state = .unplugged
        default: state = .unknown
        }
        let status = RemoteBatteryStatus(percent: percent, state: state)
        if status.valid, let data = try? JSONEncoder().encode(status) { sendPacket(104, data) }
    }
    private func stopBatteryMonitoring() {
        guard !batteryObservers.isEmpty else { return }
        batteryObservers.forEach(NotificationCenter.default.removeObserver); batteryObservers.removeAll()
        UIDevice.current.isBatteryMonitoringEnabled = previousBatteryMonitoring
    }
    func disconnect() {
        defer { Task { @MainActor [weak self] in self?.halfFoldLayoutChanged() } } // After `connected` is false: release the portrait lock.
        stopBatteryMonitoring()
        takeoverOffer = nil
        frontAppBundle = nil
        resetLiveKeyboard(); hostSupportsLiveText = false; hostSupportsDirectScribble = false; directPencilWriting = false
        textEditorFocused = false; textEntryMode = nil; textFocus = RemoteTextFocus(token: nil, editable: false)
        textRequest = nil; textInsertionPending = false; textInsertionStatus = ""
        finishBackgroundTransition(); inBackground = false; pictureInPicture.detach()
        keyboardHeartbeat?.cancel(); keyboardHeartbeat = nil
        let lane = audioLink; audioLink = nil; audioNonce = nil; audioRetries = 0; retiredAudioIn = 0; retiredAudioOut = 0
        audioLaneStatus = "Shared TCP (Float32 fallback)"; audioPlaybackReport = nil
        let link = self.link; self.link = nil; token = UUID(); routeToken = UUID(); activeEndpoint = nil
        RemoteLink.queue.async { lane?.close() }
        let inbox = self.inbox
        RemoteLink.queue.async { inbox.abort(); link?.close() }
        hostSupportsClientPiPFrameHold = false
        uploads.stop(); sessionMenuVisible = false; dropBoxPanelVisible = false; dropPhotosPickerVisible = false; dropCameraVisible = false; dropPasteAvailable = false; uploadsAvailable = false
        filesAvailable = false; finderSendAvailable = false; fileStatus = ""
        technicalDetailsVisible = false; hostConfiguration = nil; hostPerformance = nil
        settleTimeout?.cancel(); settleTimeout = nil; desktopSettled = false; helloViewport = nil
        lastTraffic = nil; lastEncoded = nil; lastControlPong = -Double.infinity; lastAudioPong = -Double.infinity; trafficInMbps = nil; trafficOutMbps = nil
        receivedFPS = nil; submittedFPS = nil; encodedFPS = nil; roundTripMilliseconds = nil; audioRoundTripMilliseconds = nil
        totalReceivedBytes = 0; totalSentBytes = 0; connectionStarted = nil
        audioCaptureStatus = "Waiting for Mac audio capture report"; audioPlaybackStatus = "Waiting for audio packets"
        controlsOpenedByPerson = false; connected = false; connecting = false; connectingAddress = nil; lockRequested = false; lockGranted = false; inputActive = false; controlsVisible = true
        video?.display.flushAndRemoveImage(); pendingFormat = nil
        audio.stop(); cursorData = nil; clipboardAvailable = false; settingsVisible = false
        clipboardStatus = "Update the Mac host to use clipboard sharing."
        UIApplication.shared.isIdleTimerDisabled = false
        status = "Ready"
    }
}

private struct MacPairingScanner: UIViewControllerRepresentable {
    var found: (MacPairingQR) -> Void
    func makeUIViewController(context: Context) -> Camera {
        let camera = Camera(); camera.found = found; return camera
    }
    func updateUIViewController(_ controller: Camera, context: Context) {}
    static func dismantleUIViewController(_ controller: Camera, coordinator: ()) { controller.stop() }
    final class Camera: UIViewController, AVCaptureMetadataOutputObjectsDelegate {
        var found: ((MacPairingQR) -> Void)?
        private let session = AVCaptureSession()
        private let queue = DispatchQueue(label:"MacMirroring.pairing-camera")
        private var preview: AVCaptureVideoPreviewLayer!
        private let message = UILabel()
        private var visible = false
        private var delivered = false
        private var rotation: AVCaptureDevice.RotationCoordinator?
        private var rotationWatch: NSKeyValueObservation?
        override func viewDidLoad() {
            super.viewDidLoad(); view.backgroundColor = .black
            preview = AVCaptureVideoPreviewLayer(session:session); preview.videoGravity = .resizeAspectFill
            view.layer.addSublayer(preview)
            message.text = "Point the camera at the QR code in your Mac helper."
            message.textColor = .white; message.textAlignment = .center; message.numberOfLines = 0
            message.backgroundColor = UIColor.black.withAlphaComponent(0.6); message.layer.cornerRadius = 14; message.clipsToBounds = true
            view.addSubview(message); message.translatesAutoresizingMaskIntoConstraints = false
            NSLayoutConstraint.activate([message.leadingAnchor.constraint(equalTo:view.safeAreaLayoutGuide.leadingAnchor,constant:24),
                message.trailingAnchor.constraint(equalTo:view.safeAreaLayoutGuide.trailingAnchor,constant:-24),
                message.bottomAnchor.constraint(equalTo:view.safeAreaLayoutGuide.bottomAnchor,constant:-24),
                message.heightAnchor.constraint(greaterThanOrEqualToConstant:64)])
        }
        override func viewDidLayoutSubviews() {
            super.viewDidLayoutSubviews(); preview.frame = view.bounds
            applyRotation()
        }
        /// Keeps the picture level however the device is held. The system knows where each device's camera sits.
        private func follow(_ camera: AVCaptureDevice) {
            guard rotation == nil else { applyRotation(); return }
            let coordinator = AVCaptureDevice.RotationCoordinator(device: camera, previewLayer: preview)
            rotation = coordinator
            rotationWatch = coordinator.observe(\.videoRotationAngleForHorizonLevelPreview, options: [.new]) { [weak self] _, _ in
                DispatchQueue.main.async { self?.applyRotation() }
            }
            applyRotation()
        }
        private func applyRotation() {
            guard let angle = rotation?.videoRotationAngleForHorizonLevelPreview,
                  let connection = preview.connection, connection.isVideoRotationAngleSupported(angle) else { return }
            connection.videoRotationAngle = angle
        }
        override func viewDidAppear(_ animated: Bool) {
            super.viewDidAppear(animated); visible = true
            switch AVCaptureDevice.authorizationStatus(for:.video) {
            case .authorized: start()
            case .notDetermined:
                AVCaptureDevice.requestAccess(for:.video) { [weak self] allowed in
                    DispatchQueue.main.async {
                        guard let self, self.visible else { return }
                        if allowed { self.start() } else { self.denied() }
                    }
                }
            default: denied()
            }
        }
        private func denied() { message.text = "Camera access is off. Enable it in Settings → Mac Mirroring → Camera, or cancel and enter the code manually." }
        private func start() {
            queue.async { [weak self] in
                guard let self else { return }
                if self.session.inputs.isEmpty {
                    do {
                        guard let camera = AVCaptureDevice.default(.builtInWideAngleCamera,for:.video,position:.back) else {
                            throw NSError(domain:"Camera unavailable",code:1)
                        }
                        let input = try AVCaptureDeviceInput(device:camera)
                        let output = AVCaptureMetadataOutput()
                        self.session.beginConfiguration()
                        guard self.session.canAddInput(input), self.session.canAddOutput(output) else {
                            self.session.commitConfiguration(); throw NSError(domain:"Camera unavailable",code:2)
                        }
                        self.session.addInput(input); self.session.addOutput(output)
                        output.setMetadataObjectsDelegate(self,queue:.main)
                        guard output.availableMetadataObjectTypes.contains(.qr) else {
                            self.session.commitConfiguration(); throw NSError(domain:"QR scanning unavailable",code:3)
                        }
                        output.metadataObjectTypes = [.qr]; self.session.commitConfiguration()
                    } catch {
                        DispatchQueue.main.async { self.message.text = "Camera unavailable. Cancel and enter the Mac address and code manually." }; return
                    }
                }
                if !self.session.isRunning { self.session.startRunning() }
                // The preview's connection exists only now that the camera is attached.
                guard let camera = (self.session.inputs.first as? AVCaptureDeviceInput)?.device else { return }
                DispatchQueue.main.async { self.follow(camera) }
            }
        }
        func stop() {
            visible = false
            queue.async { [session] in if session.isRunning { session.stopRunning() } }
        }
        override func viewWillDisappear(_ animated: Bool) { super.viewWillDisappear(animated); stop() }
        func metadataOutput(_ output: AVCaptureMetadataOutput, didOutput metadataObjects: [AVMetadataObject], from connection: AVCaptureConnection) {
            guard visible, !delivered else { return }
            for object in metadataObjects {
                guard let value = (object as? AVMetadataMachineReadableCodeObject)?.stringValue else { continue }
                guard let payload = MacPairingQR(scanned:value) else {
                    message.text = "This isn’t a Mac Mirroring pairing code. Scan the code in your Mac helper."; continue
                }
                delivered = true; stop(); UIImpactFeedbackGenerator(style:.light).impactOccurred(); found?(payload); return
            }
        }
    }
}

/// One-time style tip card: title, one line, a phone sketch with three touch dots, then OK / Don't Show Again.
/// A small card at the top of the first session. It leaves the rest of the screen free to try things on.
private struct FirstConnectCoach: View {
    enum Phase: Equatable { case mode, tryIt, keyboard, reminder, done }
    let phase: Phase
    let hasKeyboard: Bool
    let choose: (String) -> Void
    let skip: () -> Void
    let neverAgain: () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var tapping = false

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 16) {
                icon.frame(width: 48).accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 3) {
                    Text(title).font(.headline)
                    Text(message).font(.subheadline).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 0)
                if phase != .done { Button(phase == .reminder ? "Got it" : "Skip", action: skip).font(.subheadline) }
            }
            if phase == .mode {
                HStack(spacing: 10) {
                    option("trackpad", "Trackpad", "Your finger moves the pointer.", "rectangle.and.hand.point.up.left")
                    option("laptop", "Touch", "Tap right where you want to click.", "hand.tap")
                }
                .fixedSize(horizontal: false, vertical: true)
            }
            if phase == .done || phase == .reminder {
                Button("Never show again", action: neverAgain)
                    .font(.footnote).foregroundStyle(.secondary).frame(maxWidth: .infinity)
            }
        }
        .padding(16)
        .frame(maxWidth: 460)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 22, style: .continuous))
        .onAppear {
            guard !reduceMotion else { return }
            withAnimation(.easeInOut(duration: 0.22).repeatForever(autoreverses: true).delay(0.6)) { tapping = true }
        }
    }

    @ViewBuilder private var icon: some View {
        switch phase {
        case .done: Image(systemName: "checkmark.circle.fill").font(.system(size: 34)).foregroundStyle(.green)
        case .keyboard: Image(systemName: "keyboard").font(.system(size: 30)).foregroundStyle(Color.accentColor)
        case .mode: Image(systemName: "hand.point.up.left").font(.system(size: 30)).foregroundStyle(Color.accentColor)
        case .tryIt, .reminder:
            HStack(spacing: 5) {
                ForEach(0..<3, id: \.self) { _ in
                    Circle().fill(Color.accentColor).frame(width: 12, height: 12).scaleEffect(tapping ? 0.6 : 1)
                }
            }
        }
    }
    private var title: String {
        switch phase {
        case .mode: "How do you want to control it?"
        case .tryIt: "Try it: open settings"
        case .keyboard: "Keyboard connected"
        case .reminder: "Reminder: open settings"
        case .done: "That’s it"
        }
    }
    private var message: String {
        switch phase {
        case .mode: "You can change this any time in settings."
        case .tryIt: hasKeyboard ? "Double-tap the screen with three fingers, or press ⌘⇧M." : "Double-tap the screen with three fingers."
        case .keyboard: "Press ⌘⇧M to bring the menu back, and again to hide it. Try it."
        case .done: "Settings and controls are in this bar. We’ll remind you a couple more times."
        case .reminder: hasKeyboard ? "Double-tap with three fingers, or press ⌘⇧M." : "Double-tap the screen with three fingers."
        }
    }
    private func option(_ mode: String, _ name: String, _ line: String, _ symbol: String) -> some View {
        Button { choose(mode) } label: {
            VStack(spacing: 6) {
                Image(systemName: symbol).font(.system(size: 24))
                Text(name).font(.subheadline.weight(.semibold))
                Text(line).font(.caption).foregroundStyle(.secondary).multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity).padding(.vertical, 12).padding(.horizontal, 8)
            .background(Color.primary.opacity(0.08), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        }
        .buttonStyle(.plain)
    }
}

