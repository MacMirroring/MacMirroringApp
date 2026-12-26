import SwiftUI
import CoreImage.CIFilterBuiltins
import Network
import ApplicationServices
import ScreenCaptureKit
import ImageIO
import Darwin
import ServiceManagement
import LocalAuthentication
import UserNotifications
import IOKit.pwr_mgt
import IOKit.hid

struct HostApp: App {
    @NSApplicationDelegateAdaptor(HostDelegate.self) private var delegate
    @StateObject private var host = HostModel.shared
    var body: some Scene {
        Window("Mac Mirroring", id: "host") {
            HostWindow(host: host)
        }
        .windowResizability(.contentSize)
        // Runs from the menu bar: no window at launch; open it from the menu bar icon.
        .defaultLaunchBehavior(.suppressed)
        MenuBarExtra("Mac Mirroring", systemImage: "display") {
            HostMenu(host: host)
        }

    }
}

private struct HostWindow: View {
    @ObservedObject var host: HostModel
    @State private var showCode = false
    @State private var revealRequest: Task<Void, Never>?
    var body: some View {
        HostWindowContent(
            status: host.status, ready: host.running || host.connected, paired: host.hasPaired,
            connected: host.connected, running: host.running, canStart: !host.testingDisplay,
            canEnd: !host.changingDisplays, blackedOut: host.monitorBlackedOut,
            needsRemoteControl: !host.inputAllowed, canPair: !host.code.isEmpty && revealRequest == nil,
            version: HostRelease.label, showCode: showCode,
            pair: {
                revealRequest = Task {
                    defer { revealRequest = nil }
                    if await host.authenticatePairing(reason: "Reveal the Mac Mirroring pairing code"),
                       !Task.isCancelled, !host.code.isEmpty {
                        showCode = true
                    }
                }
            },
            hideCode: { showCode = false }, settings: { host.showSettings() },
            start: { host.listenAutomatically() }, end: { host.stop() },
            restoreMonitor: { host.restoreMonitorForSession() }, allowRemoteControl: { host.requestInputPermission() }
        ) { HostPairingCodeContent(host: host) }
        .task(id: showCode) {
            guard showCode else { return }
            do { try await Task.sleep(for: .seconds(60)) } catch { return }
            showCode = false
        }
        .onDisappear {
            revealRequest?.cancel()
            showCode = false
        }
        .onChange(of: host.code) { _, _ in showCode = false }
        .onChange(of: host.peerConnectedAt) { _, connectedAt in
            if connectedAt != nil { showCode = false }
        }
    }
}

private struct HostWindowContent<PairingCode: View>: View {
    let status: String
    let ready, paired, connected, running, canStart, canEnd, blackedOut, needsRemoteControl, canPair: Bool
    let version: String
    let showCode: Bool
    let pair, hideCode, settings, start, end, restoreMonitor, allowRemoteControl: () -> Void
    @ViewBuilder let pairingCode: () -> PairingCode

    var body: some View {
        VStack(spacing: 20) {
            if showCode {
                Text("Pair a Device").font(.title2.bold())
                pairingCode()
                Button(action: hideCode) { Text("Done").frame(maxWidth: .infinity) }.controlSize(.large)
            } else {
                header
                pairing
                if needsRemoteControl { remoteControl }
                footer
            }
        }
        .padding(28).frame(width: 340)
    }

    private var header: some View {
        VStack(spacing: 10) {
            Image(nsImage: NSApp.applicationIconImage).resizable().frame(width: 84, height: 84).accessibilityHidden(true)
            Text("Mac Mirroring").font(.title2.bold())
            HStack(spacing: 6) {
                Circle().fill(ready ? Color.green : Color.orange).frame(width: 8, height: 8)
                Text(status).font(.callout).multilineTextAlignment(.center)
            }
            .padding(.horizontal, 12).padding(.vertical, 5)
            .background(.quaternary.opacity(0.6), in: Capsule())
        }
    }

    private var pairing: some View {
        VStack(spacing: 10) {
            Text(paired ? "Open Mac Mirroring on your device and tap your Mac." : "Connect your iPhone, iPad or Android phone.")
                .font(.callout).foregroundStyle(.secondary).multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true)
            // The first pairing is the main thing to do; later ones are not.
            if paired {
                Button(action: pair) { Text("Pair Another Device").frame(maxWidth: .infinity) }
                    .controlSize(.large).disabled(!canPair)
            } else {
                Button(action: pair) { Label("Pair a Device", systemImage: "qrcode").frame(maxWidth: .infinity) }
                    .buttonStyle(.borderedProminent).controlSize(.large).disabled(!canPair)
            }
        }
    }

    private var remoteControl: some View {
        VStack(spacing: 8) {
            Text("To control this Mac from your device, turn on remote control.")
                .font(.callout).foregroundStyle(.secondary).multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true)
            Button("Allow Remote Control…", action: allowRemoteControl)
            Text(PermissionGuide.privacyPromise)
                .font(.caption.weight(.semibold)).foregroundStyle(.green).multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true)
        }
    }

    private var footer: some View {
        VStack(spacing: 10) {
            Divider()
            HStack {
                Button(action: settings) { Label("Settings", systemImage: "gearshape") }.buttonStyle(.borderless)
                Spacer()
                if !running { Button("Start Sharing", action: start).disabled(!canStart) }
                else if connected { Button("End Session", action: end).disabled(!canEnd).help("Disconnect this device and keep listening") }
                if blackedOut { Button("Restore Monitor", action: restoreMonitor) }
                if running && !connected && !blackedOut { Text(version).font(.caption).foregroundStyle(.tertiary) }
            }
        }
    }
}

private struct HostPairingCodeContent: View {
    @ObservedObject var host: HostModel

    var body: some View {
        VStack(spacing: 12) {
            // The QR code has to stay visible while you scan it, so this window stays above other apps meanwhile.
            Color.clear.frame(width: 0, height: 0).background(FloatingWindowHook())
            StopAnytimeCard(keys: EmergencyChord.label)
            if let address = ExperimentNetwork.tailnetIPv4,
               let payload = MacPairingQR(address: address, code: host.code, local: host.localRoute.name, lan: host.localRoute.lan)
                                ?? MacPairingQR(address: address, code: host.code) {
                HostPairingQRView(payload: payload.encoded)
                Text("On your device, open Mac Mirroring, then **Add Mac → Scan to Add Mac**.")
                    .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            } else {
                // Say why, so a missing QR code is never a silent blank.
                let reason = ExperimentNetwork.tailnetIPv4 == nil
                    ? "Connect Tailscale to show the pairing QR code. You can still type the code below."
                    : "The QR code could not be made. You can still type the code below."
                Text(reason).font(.callout).foregroundStyle(.secondary)
                    .task { HostLog.write("Pairing QR unavailable: tailnet address \(ExperimentNetwork.tailnetIPv4 ?? "none"), code length \(host.code.count)") }
            }
            GroupBox {
                VStack(alignment: .leading, spacing: 8) {
                    Text("Can't scan? Type these.").font(.caption).foregroundStyle(.secondary)
                    if let address = ExperimentNetwork.tailnetIPv4 {
                        LabeledContent("Mac address") { Text(address).monospaced().textSelection(.enabled) }
                    }
                    if let lan = host.localRoute.lan {
                        LabeledContent("Local network") { Text(host.localRoute.name ?? lan).monospaced().textSelection(.enabled) }
                    }
                    Divider()
                    HStack(alignment: .top) {
                        // Two even lines, so wrapping never adds a hyphen someone might type.
                        Text(host.code.prefix(16) + "\n" + host.code.dropFirst(16)).font(.callout.monospaced()).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                        Spacer()
                        Button {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(host.code, forType: .string)
                        } label: { Image(systemName: "doc.on.doc") }
                        .help("Copy pairing code").accessibilityLabel("Copy pairing code")
                        .disabled(host.code.isEmpty)
                    }
                }
                .multilineTextAlignment(.leading)
                .padding(6)
            }
        }
        .multilineTextAlignment(.center)
    }
}

private struct HostPairingQRView: View {
    let payload: String
    private var image: CGImage? {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(payload.utf8); filter.correctionLevel = "M"
        guard let output = filter.outputImage else { return nil }
        return CIContext().createCGImage(output.transformed(by:CGAffineTransform(scaleX:5,y:5)), from:output.extent.applying(CGAffineTransform(scaleX:5,y:5)))
    }
    var body: some View {
        if let image {
            Image(decorative:image,scale:1).interpolation(.none).resizable().scaledToFit()
                .frame(width:184,height:184).padding(12).background(.white,in:RoundedRectangle(cornerRadius:14))
                .accessibilityLabel("Mac pairing QR code")
        }
    }
}

private enum HostSettingsPage: String, CaseIterable {
    case general = "General", devices = "Devices", display = "Display", mouse = "Mouse", tools = "Diagnostics"

    var toolbarID: NSToolbarItem.Identifier { .init(rawValue: rawValue) }

    var symbol: String {
        switch self {
        case .general: "gearshape"
        case .devices: "iphone"
        case .display: "display"
        case .mouse: "computermouse"
        case .tools: "stethoscope"
        }
    }
}

@MainActor private final class HostSettingsNavigation: ObservableObject {
    @Published var selected = HostSettingsPage.general
}

@MainActor private final class HostSettingsWindowController: NSWindowController, NSToolbarDelegate {
    private let navigation = HostSettingsNavigation()

    init(host: HostModel) {
        let content = HostSettings(host: host, navigation: navigation)
        let window = NSWindow(contentViewController: NSHostingController(rootView: content))
        window.title = "Mac Mirroring Settings"
        window.styleMask = [.titled, .closable, .miniaturizable]
        window.isReleasedWhenClosed = false
        super.init(window: window)

        let toolbar = NSToolbar(identifier: "MacMirroringPreferences")
        toolbar.delegate = self
        toolbar.displayMode = .iconAndLabel
        toolbar.allowsUserCustomization = false
        window.toolbarStyle = .preference
        window.toolbar = toolbar
        toolbar.selectedItemIdentifier = navigation.selected.toolbarID
        window.center()
    }

    required init?(coder: NSCoder) { fatalError("This window is created programmatically.") }

    func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        HostSettingsPage.allCases.map(\.toolbarID)
    }

    func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        toolbarAllowedItemIdentifiers(toolbar)
    }

    func toolbarSelectableItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        toolbarAllowedItemIdentifiers(toolbar)
    }

    func toolbar(_ toolbar: NSToolbar, itemForItemIdentifier identifier: NSToolbarItem.Identifier,
                 willBeInsertedIntoToolbar flag: Bool) -> NSToolbarItem? {
        guard let page = HostSettingsPage(rawValue: identifier.rawValue) else { return nil }
        let item = NSToolbarItem(itemIdentifier: identifier)
        item.label = page.rawValue
        item.paletteLabel = page.rawValue
        item.image = NSImage(systemSymbolName: page.symbol, accessibilityDescription: page.rawValue)
        item.target = self
        item.action = #selector(selectPage(_:))
        return item
    }

    @objc private func selectPage(_ item: NSToolbarItem) {
        guard let page = HostSettingsPage(rawValue: item.itemIdentifier.rawValue) else { return }
        navigation.selected = page
        window?.toolbar?.selectedItemIdentifier = page.toolbarID
    }
}

private struct HostSettings: View {
    @ObservedObject var host: HostModel
    @ObservedObject var navigation: HostSettingsNavigation
    @State private var confirmReset = false
    @State private var deviceToBlock: HostModel.RecentDevice?
    @ObservedObject private var updater = HostUpdater.shared
    @State private var showingPairing = false
    @State private var pairingRequest: Task<Void, Never>?
    private var locked: Bool { host.connected || host.changingDisplays }

    var body: some View {
        Form {
                switch navigation.selected {
                case .general:
                    Section {
                        Toggle("Also connect on my local network", isOn: Binding(
                            get: { host.allowLocalNetwork },
                            set: { host.allowLocalNetwork = $0; host.refreshLocalListener() }))
                        if let lan = host.localRoute.lan { Text("Listening on \(lan). Scan the pairing code again on each device so it learns this address.").font(.caption) }
                    } header: { Text("Network") } footer: {
                        Text("Lets devices on your Wi-Fi connect at home without Tailscale. Connections still need your pairing code. Tailscale stays on and works anywhere.")
                    }
                    Section("Startup") {
                        Toggle("Open at login", isOn: Binding(get: { host.openAtLogin }, set: { host.setOpenAtLogin($0) }))
                        Toggle("Keep Mac Mirroring Running", isOn: Binding(get: { host.keepRunning }, set: { host.setKeepRunning($0) }))
                        if !host.keepRunningStatus.isEmpty { Text(host.keepRunningStatus).font(.caption) }
                        if host.loginItemNeedsApproval {
                            Text("Allow Mac Mirroring in System Settings › General › Login Items.").font(.caption)
                        }
                    }
                    Section("Permissions") {
                        LabeledContent("Screen Recording", value: host.screenRecordingAllowed ? "Allowed" : "Needs approval")
                        Button("Request Screen Recording…") { host.requestScreenRecordingPermission() }.disabled(locked)
                        LabeledContent("Accessibility", value: host.inputAllowed ? "Allowed" : "Needs approval")
                        if !host.inputAllowed { Button("Allow Remote Control…") { host.requestInputPermission() } }
                    }
                    Section("Updates") {
                        Toggle("Check for updates automatically", isOn: Binding(get: { updater.automaticChecks }, set: { updater.automaticChecks = $0 }))
                        Button("Check Now…") { updater.check() }
                    }
                    Section("Menu Bar") { Toggle("Pin iPad Battery", isOn: $host.pinIPadBattery) }
                case .devices:
                    Section("Pairing") {
                        Button("Add Device…") {
                            pairingRequest = Task {
                                defer { pairingRequest = nil }
                                let authorized = await host.authenticatePairing(reason: "Reveal the Mac Mirroring pairing code")
                                guard !Task.isCancelled, navigation.selected == .devices,
                                      host.restoreSettingsFocus() else { return }
                                guard authorized, !host.code.isEmpty else { return }
                                showingPairing = true
                            }
                        }
                        .disabled(host.code.isEmpty || pairingRequest != nil)
                        Button("Revoke All Access…", role: .destructive) { confirmReset = true }.disabled(locked)
                    }
                    Section("Recent Connections") {
                        if host.recentDevices.isEmpty {
                            Text("Connected devices will appear here.").foregroundStyle(.secondary)
                        }
                        ForEach(host.recentDevices) { device in
                            LabeledContent {
                                Menu {
                                    Button("Remove from Recents") { host.removeRecentDevice(device.id) }
                                    Button("Block This Device…", role: .destructive) { deviceToBlock = device }
                                } label: { Image(systemName: "ellipsis.circle").accessibilityLabel("Options for \(device.name)") }
                                .menuStyle(.borderlessButton)
                            } label: {
                                VStack(alignment: .leading) {
                                    Text(device.name)
                                    Text(device.lastConnected.formatted(date: .abbreviated, time: .shortened))
                                        .font(.caption).foregroundStyle(.secondary)
                                }
                            }
                        }
                        Toggle("Notify Me After a Device Connects", isOn: Binding(
                            get: { host.deviceNotifications }, set: { host.setDeviceNotifications($0) }))
                        if let status = host.deviceNotificationStatus {
                            Text(status).font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    if !host.blockedDevices.isEmpty {
                        Section("Blocked Devices") {
                            ForEach(host.blockedDevices) { device in
                                LabeledContent("\(device.name) · \(device.id)") {
                                    Button("Unblock…") { host.unblockDevice(device) }
                                }
                            }
                            Text("Blocking applies to the device’s current Tailscale address.")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }
                case .display:
                    Section("Display") {
                        Toggle("Mirror External Display", isOn: $host.mirrorExternalDisplay).disabled(locked)
                        if host.mirrorExternalDisplay {
                            Picker("Mirror Display", selection: $host.mirrorTargetUUID) {
                                Text("Choose a display").tag("")
                                ForEach(host.mirrorTargets) { Text($0.name).tag($0.id) }
                            }.disabled(locked)
                        }
                        Toggle("Turn Display Black", isOn: Binding(get: { host.blackOutMonitor }, set: { host.setPrivacyMode($0) }))
                            .disabled(!host.mirrorExternalDisplay)
                        Text("Darkens the physical monitor during mirroring when supported. Restore with Control–Option–Command–B.")
                            .font(.caption).foregroundStyle(.secondary)
                        Toggle("Native Retina Resolution", isOn: $host.nativeResolution).disabled(locked)
                    }
                    Section("Sound") {
                        Toggle("Mute This Mac While Connected", isOn: $host.muteMacAudio).disabled(locked)
                    }
                case .mouse:
                    MouseBindingsView()
                case .tools:
                    Section("Tools") {
                        Button("Test Display") { host.testNativeDisplay() }
                            .disabled(!MMVirtualDisplay.isSupported() || host.running || host.connected || host.testingDisplay
                                      || host.changingDisplays || host.nativeDisplayBlocked)
                        if host.nativeDisplayBlocked {
                            Text("The last virtual display is still being removed.").font(.caption)
                        }
                        Button("Send Test Sound") { host.testRemoteAudio() }.disabled(!host.canShowDropBox)
                        Button("Show Drop Box") { host.showDropBox() }.disabled(!host.canShowDropBox)
                        Button("Show Connection Log") { HostLog.reveal() }
                    }
                    Section("Status") {
                        LabeledContent("Mac sound output", value: host.macAudioOutput)
                        LabeledContent("Audio capture", value: host.audioCaptureStatus)
                        LabeledContent("Device playback", value: host.audioPlaybackStatus)
                        LabeledContent("Port", value: "49734")
                        LabeledContent("Version", value: HostRelease.label)
                    }
                }
            }
        .formStyle(.grouped)
        .toggleStyle(.checkbox)
        .id(navigation.selected)
        .padding(.horizontal, 24)
        .padding(.vertical, 12)
        .frame(width: 560, height: 440)
        .sheet(isPresented: $showingPairing, onDismiss: { _ = host.restoreSettingsFocus() }) {
            VStack(spacing: 16) {
                Text("Add Device").font(.title2.bold())
                HostPairingCodeContent(host: host)
                Button("Done") { showingPairing = false }.keyboardShortcut(.defaultAction)
            }
            .padding(24)
            .frame(width: 420)
            .task {
                do { try await Task.sleep(for: .seconds(60)) } catch { return }
                showingPairing = false
            }
        }
        .onChange(of: host.code) { _, _ in showingPairing = false }
        .onChange(of: host.peerConnectedAt) { _, connectedAt in
            if connectedAt != nil { showingPairing = false }
        }
        .onChange(of: navigation.selected) { _, _ in
            pairingRequest?.cancel()
            showingPairing = false
        }
        .onDisappear { pairingRequest?.cancel(); showingPairing = false }
        .confirmationDialog("Revoke access for all devices?", isPresented: $confirmReset) {
            Button("Revoke All Access", role: .destructive) { host.resetPairing() }
        } message: { Text("Existing pairing codes will stop working. Every device will need the new code.") }
        .alert("Block this device?", isPresented: Binding(
            get: { deviceToBlock != nil }, set: { if !$0 { deviceToBlock = nil } }),
            presenting: deviceToBlock) { device in
            Button("Block Device", role: .destructive) { host.blockDevice(device) }
            Button("Cancel", role: .cancel) {}
        } message: { device in
            Text("\(device.name) will be disconnected and blocked at \(device.id) until you unblock it.")
        }
    }
}

private struct HostMenu: View {
    @ObservedObject var host: HostModel
    @ObservedObject private var updater = HostUpdater.shared
    @Environment(\.openWindow) private var openWindow
    var body: some View {
        Label(host.iPadBatteryDescription, systemImage: host.iPadBatterySymbol)
        Toggle("Pin iPad Battery in Menu Bar", isOn: $host.pinIPadBattery)
        Divider()
        Text(host.connected ? "iPad Connected" : host.changingDisplays ? "Updating Display…" : host.running ? "Ready to Connect" : "Not Running")
        Button("Open Mac Mirroring…") { openWindow(id: "host"); NSApp.activate(ignoringOtherApps: true) }
        Button("Request Screen Recording…") { host.requestScreenRecordingPermission() }
            .disabled(host.connected || host.changingDisplays)
        if !host.running { Button("Start Sharing") { host.listenAutomatically() }.disabled(host.testingDisplay) }
        else { Button("End Session") { host.stop() }.disabled(!host.connected || host.changingDisplays) }
        Button("Show Drop Box") { host.showDropBox() }.disabled(!host.canShowDropBox)
        Toggle("Privacy Mode", isOn: Binding(get: { host.blackOutMonitor }, set: { host.setPrivacyMode($0) }))
            .disabled(!host.mirrorExternalDisplay)
        Button("Settings…") { host.showSettings() }
        Button(updater.waitingForDisconnect ? "Update Installs on Disconnect" : "Check for Updates…") { updater.check() }
            .disabled(updater.waitingForDisconnect)
        Divider()
        Button("Quit Mac Mirroring") { NSApp.terminate(nil) }.keyboardShortcut("q")
        if host.keepRunning {
            Button("Quit and Disable Keep Running") { host.quitAndDisableKeepRunning() }
        }
    }
}

@MainActor final class HostDelegate: NSObject, NSApplicationDelegate {
    private var reopenedWindow: NSWindow?
    private var logoutObserver: NSObjectProtocol?
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag { showHelperWindow(sender) }
        return true
    }
    private func showHelperWindow(_ sender: NSApplication) {
            if reopenedWindow == nil {
                let window = NSWindow(contentViewController: NSHostingController(rootView: HostWindow(host: HostModel.shared)))
                window.title = "Mac Mirroring"; window.isReleasedWhenClosed = false
                window.styleMask = [.titled, .closable, .miniaturizable]
                window.center(); reopenedWindow = window
            }
            reopenedWindow?.makeKeyAndOrderFront(nil); sender.activate(ignoringOtherApps: true)
            HostLog.write("Helper window shown")
    }
    func applicationDidFinishLaunching(_ notification: Notification) {
        logoutObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.willPowerOffNotification, object: nil, queue: .main
        ) { _ in KeepRunning.disarmForCurrentSession() }
        NSApp.servicesProvider = self
        NSUpdateDynamicServices()
        let info = Bundle.main.infoDictionary
        HostLog.write("App started • version \(info?["CFBundleShortVersionString"] as? String ?? "?") (\(info?["CFBundleVersion"] as? String ?? "?")) • macOS \(ProcessInfo.processInfo.operatingSystemVersionString)")
        if CommandLine.arguments.contains("--pin-ipad-battery") { HostModel.shared.pinIPadBattery = true }
        HostModel.shared.refreshBatteryItem()
        HostModel.shared.armKeepRunningForLaunch()
        HostModel.shared.syncLoginItem()
        HostModel.shared.startEmergencyWatch()
        HostModel.shared.listenAutomatically()
        HostUpdater.shared.start()
        // Read now: the launch event is gone once this returns.
        let event = NSAppleEventManager.shared().currentAppleEvent
        let atLogin = event?.eventID == kAEOpenApplication
            && event?.paramDescriptor(forKeyword: keyAEPropData)?.enumCodeValue == keyAELaunchedAsLogInItem
        // Setup if something is missing, otherwise the window. Starting at login stays in the menu bar.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { [weak self] in
            let setup = SetupFlow.shared.showIfNeeded(host: HostModel.shared) { self?.showHelperWindow(NSApp) }
            if !setup && !atLogin { self?.showHelperWindow(NSApp) }
        }
        if CommandLine.arguments.contains("--show-window") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in self?.showHelperWindow(NSApp) }
        }
    }
    @objc(sendFilesToDevice:userData:error:)
    func sendFilesToDevice(_ pasteboard: NSPasteboard, userData: String?,
                           error: AutoreleasingUnsafeMutablePointer<NSString?>) {
        let urls = pasteboard.readObjects(forClasses: [NSURL.self],
                                         options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
        if urls.isEmpty {
            error.pointee = "Select one or more files in Finder."
        } else if let failure = HostModel.shared.sendFinderFiles(urls) {
            error.pointee = failure as NSString
        }
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        Task { await HostModel.shared.shutdown(); sender.reply(toApplicationShouldTerminate: true) }
        return .terminateLater
    }
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }
}

@MainActor final class HostModel: ObservableObject {
    static let shared = HostModel()
    @AppStorage("hasPairedDevice") var hasPaired = false
    @Published var pinIPadBattery = UserDefaults.standard.bool(forKey: "pinIPadBattery") {
        didSet {
            guard oldValue != pinIPadBattery else { return }
            UserDefaults.standard.set(pinIPadBattery, forKey: "pinIPadBattery")
            refreshBatteryItem()
        }
    }
    private lazy var batteryStatusItem = IPadBatteryStatusItem { [weak self] in self?.pinIPadBattery = false }
    func refreshBatteryItem() {
        batteryStatusItem.update(pinned: pinIPadBattery, percent: connected ? iPadBattery?.percent : nil,
                                 description: iPadBatteryDescription)
    }
    @Published var iPadBattery: RemoteBatteryStatus? { didSet { refreshBatteryItem() } }
    var iPadBatteryPercent: String { connected ? iPadBattery?.percent.map { "\($0)%" } ?? "—" : "—" }
    var iPadBatteryDescription: String {
        guard connected else { return "iPad Not Connected" }
        guard let battery = iPadBattery else { return "iPad Battery · Waiting…" }
        return "iPad Battery · \(iPadBatteryPercent)" + (battery.charging ? " · Charging" : "")
    }
    var iPadBatterySymbol: String {
        guard connected, let battery = iPadBattery else { return "ipad" }
        if battery.charging { return "battery.100percent.bolt" }
        switch battery.percent ?? -1 {
        case 76...100: return "battery.100percent"
        case 51...75: return "battery.75percent"
        case 26...50: return "battery.50percent"
        case 0...25: return "battery.25percent"
        default: return "ipad"
        }
    }
    @Published var connected = false { didSet { if !connected { iPadBattery = nil }; refreshBatteryItem() } }
    @Published var inputAllowed = AXIsProcessTrusted()
    @Published private(set) var screenRecordingAllowed = ScreenAccess.allowed
    func refreshPermissions() {
        inputAllowed = AXIsProcessTrusted()
        screenRecordingAllowed = ScreenAccess.allowed
    }
    func requestScreenRecordingPermission() {
        guard link == nil, !changingDisplays else { return }
        let requested = CGRequestScreenCaptureAccess()
        screenRecordingAllowed = requested || ScreenAccess.allowed
        HostLog.write("Screen Recording permission request: \(screenRecordingAllowed ? "allowed" : "approval needed") (system says \(requested), window titles readable \(ScreenAccess.canReadOtherWindowTitles))")
        guard !screenRecordingAllowed else { return }
        PermissionGuide.shared.onChange = { [weak self] in self?.refreshPermissions() }
        PermissionGuide.shared.log = { HostLog.write($0) }
        PermissionGuide.shared.show(.screenRecording)
    }
    func requestInputPermission() {
        let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
        // The prompt also adds this app to the Accessibility list, so the switch exists for the guide to point at.
        guard !AXIsProcessTrustedWithOptions(options) else { return }
        PermissionGuide.shared.onChange = { [weak self] in self?.refreshPermissions() }
        PermissionGuide.shared.log = { HostLog.write($0) }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { PermissionGuide.shared.show(.accessibility) }
    }
    /// Closes the connected iPad but keeps the Mac listening for the next connection.
    func disconnectClient() { let link = self.link; RemoteLink.queue.async { link?.close("Disconnected on this Mac") } }
    @Published var macAudioOutput = LocalAudioMute.defaultOutputName()
    @Published var audioCaptureStatus = "Waiting for Mac audio"
    @Published var audioPlaybackStatus = "Waiting for iPad playback report"
    func testRemoteAudio() {
        guard let link else { return }
        let packets = AudioPacket.testTone(); let route = audioRoute
        RemoteLink.queue.async {
            // Pace the test so it exercises the same bounded audio transport without a burst.
            for (index, packet) in packets.enumerated() {
                RemoteLink.queue.asyncAfter(deadline: .now() + Double(index) * 0.05) { if let route { route.send(packet) } else { link.sendRealtimeAudio(packet) } }
            }
        }
    }
    @Published var status = "Starting…"
    private var settingsController: HostSettingsWindowController?
    func showSettings() {
        if settingsController == nil {
            settingsController = HostSettingsWindowController(host: self)
        }
        guard let window = settingsController?.window else { return }
        if window.isMiniaturized { window.deminiaturize(nil) }
        bringSettingsForward(window)
    }

    @discardableResult
    func restoreSettingsFocus() -> Bool {
        guard let window = settingsController?.window, window.isVisible, !window.isMiniaturized else { return false }
        bringSettingsForward(window)
        // LocalAuthentication can finish just before its system window relinquishes focus.
        DispatchQueue.main.async { [weak self, weak window] in
            guard let self, let window, window.isVisible, !window.isMiniaturized else { return }
            self.bringSettingsForward(window)
        }
        return true
    }

    private func bringSettingsForward(_ window: NSWindow) {
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
        window.orderFrontRegardless()
        if let sheet = window.attachedSheet { sheet.makeKeyAndOrderFront(nil) }
    }

    struct RecentDevice: Codable, Identifiable {
        let id: String
        let name: String
        let lastConnected: Date
    }
    private static let recentDevicesKey = "RecentRemoteDevices"
    @Published private(set) var recentDevices = UserDefaults.standard.data(forKey: HostModel.recentDevicesKey)
        .flatMap { try? JSONDecoder().decode([RecentDevice].self, from: $0) } ?? []
    private static let blockedDevicesKey = "BlockedRemoteAddresses"
    @Published private(set) var blockedDevices = UserDefaults.standard.data(forKey: HostModel.blockedDevicesKey)
        .flatMap { try? JSONDecoder().decode([RecentDevice].self, from: $0) } ?? []
    private var blockedAddresses: Set<String> { Set(blockedDevices.map(\.id)) }

    func removeRecentDevice(_ address: String) {
        recentDevices.removeAll { $0.id == address }
        saveRecentDevices()
    }

    private func saveRecentDevices() {
        if let data = try? JSONEncoder().encode(recentDevices) {
            UserDefaults.standard.set(data, forKey: Self.recentDevicesKey)
        }
    }

    func blockDevice(_ device: RecentDevice) {
        Task {
            guard await authenticatePairing(reason: "Block a Mac Mirroring device"),
                  !blockedAddresses.contains(device.id) else { return }
            blockedDevices.insert(device, at: 0)
            publishDeviceBlocks()
            removeRecentDevice(device.id)
            let takeover = takeoverConnections.filter {
                HostConnectionIngress.peerAddress($0.value.connection.endpoint) == device.id
            }
            for (id, _) in takeover { takeoverConnections[id] = nil }
            let current = link.flatMap {
                HostConnectionIngress.peerAddress($0.connection.endpoint) == device.id ? $0 : nil
            }
            RemoteLink.queue.async {
                for (_, connection) in takeover { connection.reject("This Tailscale address is blocked on the Mac.") }
                current?.close("This Tailscale address is blocked on the Mac.")
            }
        }
    }

    func unblockDevice(_ device: RecentDevice) {
        Task {
            guard await authenticatePairing(reason: "Unblock a Mac Mirroring device") else { return }
            blockedDevices.removeAll { $0.id == device.id }
            publishDeviceBlocks()
        }
    }

    private func publishDeviceBlocks() {
        if let data = try? JSONEncoder().encode(blockedDevices) {
            UserDefaults.standard.set(data, forKey: Self.blockedDevicesKey)
        }
        let ingress = self.ingress
        let addresses = blockedAddresses
        RemoteLink.queue.async { ingress?.updateBlockedAddresses(addresses) }
    }

    @AppStorage("remoteDeviceNotifications") private(set) var deviceNotifications = false
    @Published private(set) var deviceNotificationStatus: String?
    private var peerDeviceName: String?
    @Published private(set) var peerConnectedAt: Date?

    func setDeviceNotifications(_ enabled: Bool) {
        deviceNotifications = enabled
        deviceNotificationStatus = nil
        if !enabled {
            let center = UNUserNotificationCenter.current()
            center.getPendingNotificationRequests { requests in
                center.removePendingNotificationRequests(withIdentifiers: requests.map(\.identifier).filter { $0.hasPrefix("remote-device-") })
            }
            return
        }
        Task {
            let allowed = (try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert])) ?? false
            guard deviceNotifications else { return }
            if !allowed {
                deviceNotifications = false
                deviceNotificationStatus = "Allow Mac Mirroring notifications in System Settings."
            }
        }
    }

    private func recordConnection(_ link: RemoteLink, notify: Bool) {
        guard let started = peerConnectedAt, let id = HostConnectionIngress.peerAddress(link.connection.endpoint),
              !blockedAddresses.contains(id) else { return }
        let name = peerDeviceName ?? recentDevices.first(where: { $0.id == id })?.name ?? id
        recentDevices.removeAll { $0.id == id }
        recentDevices.insert(RecentDevice(id: id, name: name, lastConnected: started), at: 0)
        recentDevices = Array(recentDevices.prefix(20))
        saveRecentDevices()
        guard notify, deviceNotifications else { return }
        let content = UNMutableNotificationContent()
        content.title = "Mac Mirroring connection"
        content.body = "\(name) connected to this Mac."
        let trigger = UNTimeIntervalNotificationTrigger(timeInterval: 10, repeats: false)
        UNUserNotificationCenter.current().add(UNNotificationRequest(
            identifier: "remote-device-\(started.timeIntervalSince1970)", content: content, trigger: trigger))
    }

    @Published var code = ""
    @Published var running = false
    @Published var changingDisplays = false { didSet { publishSessionAvailability() } }
    @Published var selectedDisplayID: UInt32 = CGMainDisplayID()
    @Published var displays: [HostDisplay] = []
    @AppStorage("blackOutMonitor") var blackOutMonitor = true
    @Published private(set) var monitorBlackedOut = false
    private var blackoutAttempt: UUID?
    private var previewBlackoutCheck: Task<Void, Never>?
    private var blackoutWatchdog: Task<Void, Never>?
    private var blackoutRetakes = (session: UUID(), count: 0)
    private var blackoutResetNotes = BlackoutResetNotes()
    private var pipSignalActive = false
    private var restoreGlobalKeys: Any?
    private var restoreLocalKeys: Any?
    private let gammaBlanking = GammaBlanking()
    private let displayWake = SessionDisplayWake()
    func restoreMonitor() {
        blackoutAttempt = nil
        blackoutWatchdog?.cancel(); blackoutWatchdog = nil
        gammaBlanking.stop()
        if let restoreGlobalKeys { NSEvent.removeMonitor(restoreGlobalKeys) }
        if let restoreLocalKeys { NSEvent.removeMonitor(restoreLocalKeys) }
        restoreGlobalKeys = nil
        restoreLocalKeys = nil
        monitorBlackedOut = false
    }

    private func startMonitorBlackout(target: String, source: CGDirectDisplayID) async {
        guard blackoutAttempt == nil else { return }
        let attempt = UUID()
        blackoutAttempt = attempt
        gammaBlanking.onLost = { [weak self] in
            self?.restoreMonitor()
            HostLog.write("Monitor blackout ended: physical monitor restored")
        }
        let active = await gammaBlanking.start(targetUUID: target, source: source, shouldStart: { [weak self] in
            self?.blackoutAttempt == attempt
        })
        guard blackoutAttempt == attempt else { return }
        monitorBlackedOut = active
        HostLog.write(active ? "Monitor blackout: physical monitor only" :
            "Monitor blackout unavailable: physical monitor left visible")
        guard active else { blackoutAttempt = nil; return }
        startBlackoutWatchdog()
        restoreGlobalKeys = NSEvent.addGlobalMonitorForEvents(matching: .keyDown) { [weak self] event in
            if Self.isMonitorRestoreShortcut(event) { Task { @MainActor in self?.restoreMonitorForSession() } }
        }
        restoreLocalKeys = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard Self.isMonitorRestoreShortcut(event) else { return event }
            self?.restoreMonitorForSession()
            return nil
        }
    }

    /// macOS can reset the monitor's table at any point in a session, not only around PiP. Read it four times a
    /// second while the blackout is on and write zeros back in place. Reading changes nothing; this never starts
    /// a blackout itself, and it ends with the blackout, the session or Restore Monitor.
    private func startBlackoutWatchdog() {
        blackoutWatchdog?.cancel()
        let session = generation
        blackoutWatchdog = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .milliseconds(250)) } catch { return }
                guard let self, self.generation == session, self.monitorBlackedOut else { return }
                await self.checkBlackoutHolds(session: session)
            }
        }
    }

    private func checkBlackoutHolds(session: UUID) async {
        guard !rotatingDisplay, blackOutMonitor, sessionBlackoutRequested ?? true, capture != nil,
              let target = nativeDisplay.activeMirrorTargetUUID,
              let current = MonitorGamma.resolve(target).flatMap(MonitorGamma.read) else { return }
        if blackoutRetakes.session != session { blackoutRetakes = (session, 0) }
        let action = BlackoutWatch.action(blank: current.blank,
            rewroteInPlace: !current.blank && gammaBlanking.reassert(), retakes: blackoutRetakes.count)
        switch action {
        case .none: return
        case .rewritten:
            if let skipped = blackoutResetNotes.note(at: ProcessInfo.processInfo.systemUptime) {
                let pip = pipSignalActive ? "during PiP" : "outside PiP"
                HostLog.write("Monitor blackout: physical gamma table reset; zero gamma rewritten in place by session watchdog (\(pip)" +
                    (skipped > 0 ? ", \(skipped) more since the last line)" : ")"))
            }
        case .retake:
            blackoutRetakes.count += 1
            HostLog.write("Monitor blackout: gamma table changed to something other than the saved original; re-taking (\(blackoutRetakes.count)/\(BlackoutWatch.retakeLimit))")
            await reconcileMonitorBlackout(afterGeometryChange: true)
        case .giveUp:
            blackoutRetakes.count += 1
            if blackoutRetakes.count == BlackoutWatch.retakeLimit + 1 {
                HostLog.write("Monitor blackout: another color change keeps replacing the table; watchdog stopped re-taking for this session")
            }
        }
    }

    nonisolated private static func isMonitorRestoreShortcut(_ event: NSEvent) -> Bool {
        event.keyCode == 11 && event.modifierFlags.intersection(.deviceIndependentFlagsMask) == [.control, .option, .command]
    }

    func restoreMonitorForSession() {
        previewBlackoutCheck?.cancel()
        sessionBlackoutRequested = false
        restoreMonitor()
    }

    func setPrivacyMode(_ on: Bool) {
        blackOutMonitor = on
        HostLog.write("Privacy Mode: \(on ? "on" : "off")")
        if !on { previewBlackoutCheck?.cancel(); restoreMonitor(); return }
        Task { await reconcileMonitorBlackout() }
    }

    private func reconcileMonitorBlackout(afterGeometryChange: Bool = false) async {
        guard blackOutMonitor, sessionBlackoutRequested ?? true,
              let target = nativeDisplay.activeMirrorTargetUUID, capture != nil else { return }
        if monitorBlackedOut, afterGeometryChange {
            let stillBlack = MonitorGamma.resolve(target).flatMap(MonitorGamma.read)?.blank == true
            if !stillBlack {
                if gammaBlanking.reassert() {
                    HostLog.write("Monitor blackout: physical gamma table reset; zero gamma rewritten in place")
                    return
                }
                HostLog.write("Monitor blackout: physical gamma table reset; reapplying")
                restoreMonitor()
            }
        }
        guard !rotatingDisplay || afterGeometryChange else { return }
        await startMonitorBlackout(target: target, source: selectedDisplayID)
    }
    @AppStorage("mirrorExternalDisplay") var mirrorExternalDisplay = true
    @AppStorage("mirrorTargetUUID") var mirrorTargetUUID = ""
    @Published var mirrorTargets: [MirrorTarget] = []
    struct MirrorTarget: Identifiable { let id: String; let name: String }
    @Published var nativeResolution = true
    @Published var muteMacAudio = true
    @Published var testingDisplay = false
    /// One controller for the app's lifetime, so a blocked native display stays blocked until it is seen gone or the app relaunches.
    private let incomingFiles = FileInbox(
        destination: FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask)[0].appendingPathComponent("Mac Mirroring", isDirectory: true),
        temporary: FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("MacMirroringIncoming", isDirectory: true))
    let nativeDisplay = NativeDisplayController()
    /// Mirrors `nativeDisplay.isBlocked` so Settings redraws when it changes. It never goes back to false.
    @Published private(set) var nativeDisplayBlocked = false
    private var blockedSuffix: String { nativeDisplay.isBlocked ? " • Display blocked until the last one is gone" : "" }
    /// True only once the display was created for the current session; cleared by `releaseSessionDisplay()`.
    private var sessionDisplay = false
    private var releasingDisplay: Task<Void, Never>?
    private var displayTest: Task<Void, Never>?
    private var displayTestFailure: String?
    private var screenObserver: NSObjectProtocol?
    private var listener: NWListener?
    private var localListener: NWListener?
    private var localWatch: Task<Void, Never>?
    /// Off by default. When on, the Mac also listens on its private Wi-Fi address, still only for paired devices.
    @AppStorage("AllowLocalNetwork") var allowLocalNetwork = false
    struct LocalRoute: Equatable { var name: String?; var lan: String? }
    @Published private(set) var localRoute = LocalRoute()
    private var link: RemoteLink? { didSet { publishSessionAvailability() } }
    private func publishSessionAvailability() {
        guard let ingress else { return }
        let busy = link != nil || changingDisplays
        RemoteLink.queue.async { ingress.setSessionActive(busy) }
    }
    private var audioRoute: SessionAudioRoute?
    private var optimizedRequested = false
    private var clientSupportsAAC = false
    private var requestedViewport: RemoteDesktopViewport?
    private var requestedKeyboardWorkspace = false
    private var macViewerGeometry: MacViewerGeometry?
    private var appliedViewport: RemoteDesktopViewport?
    private var requestedPortrait = false
    private var appliedPortrait = false
    private var rotatingDisplay = false
    private var sessionBlackoutRequested: Bool?
    private var lastAudioLog = -Double.infinity
    private var takeoverConnections: [ObjectIdentifier: RemoteLink] = [:]
    private var ingress: HostConnectionIngress?
    private var pendingConnections: [ObjectIdentifier: RemoteLink] = [:]
    private var takeoverTask: Task<Void, Never>?
    private var capture: ScreenStream?
    private let input = MacInput()
    private let textBridge = FocusedTextBridge()
    private var audioMute: LocalAudioMute?
    private let dropBox = DropBoxController()
    private let dragOut = DragOutWatcher()
    /// Set once this session's client says it can carry dragged files out (the Mac viewer).
    private var dragOutEnabled = false
    var canShowDropBox: Bool { link != nil && capture != nil }
    func showDropBox() { if let link { dropBox.show(link: link, displayID: selectedDisplayID) } }
    private struct FinderSendResult: Codable { var ok: Bool; var message: String }
    private func replyFinderSend(_ link: RemoteLink, ok: Bool, _ message: String) {
        guard let data = try? JSONEncoder().encode(FinderSendResult(ok: ok, message: message)) else { return }
        RemoteLink.queue.async { link.send(27, data) }
    }
    /// The device asked for whatever is selected in Finder right now.
    func sendFinderSelection(to link: RemoteLink) {
        guard self.link === link, capture != nil else { return }
        guard !dropBox.transferring else { replyFinderSend(link, ok: false, "Wait for the current transfer to finish."); return }
        Task.detached(priority: .userInitiated) { [weak self] in
            let selection = Self.finderSelection()
            await MainActor.run {
                guard let self, self.link === link else { return }
                if let failure = selection.error { self.replyFinderSend(link, ok: false, failure); return }
                var files = [URL](), skipped = 0
                for url in selection.urls {
                    let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
                    if values?.isRegularFile == true, values?.isSymbolicLink != true { files.append(url) } else { skipped += 1 }
                }
                guard !files.isEmpty else {
                    self.replyFinderSend(link, ok: false, selection.urls.isEmpty
                        ? "Select one or more files in Finder on your Mac first."
                        : "Folders can’t be sent. Select files, or zip the folder first.")
                    return
                }
                guard files.count <= 50 else { self.replyFinderSend(link, ok: false, "Select 50 files or fewer."); return }
                self.dropBox.attach(link: link)
                if self.dropBox.drop(files) {
                    HostLog.write("Finder selection: sending \(files.count) file(s) to the device, skipped \(skipped)")
                    self.replyFinderSend(link, ok: true, files.count == 1 ? "Sending 1 file…" : "Sending \(files.count) files…")
                } else { self.replyFinderSend(link, ok: false, "Could not start the transfer.") }
            }
        }
    }
    /// Finder's current selection through Automation. The first use shows a one-time system prompt on the Mac.
    nonisolated private static func finderSelection() -> (urls: [URL], error: String?) {
        let source = """
        tell application "Finder"
            set sel to selection as alias list
        end tell
        set out to ""
        repeat with f in sel
            set out to out & POSIX path of f & linefeed
        end repeat
        return out
        """
        guard let script = NSAppleScript(source: source) else { return ([], "Couldn’t read the Finder selection.") }
        var failure: NSDictionary?
        let result = script.executeAndReturnError(&failure)
        if let failure {
            let code = failure[NSAppleScript.errorNumber] as? Int ?? 0
            HostLog.write("Finder selection failed: \(code)")
            if code == -1743 {
                return ([], "Allow Mac Mirroring to control Finder in System Settings → Privacy & Security → Automation.")
            }
            return ([], "Couldn’t read the Finder selection.")
        }
        let paths = (result.stringValue ?? "").split(separator: "\n").map(String.init)
        return (paths.map { URL(fileURLWithPath: $0) }, nil)
    }
    func sendFinderFiles(_ urls: [URL]) -> String? {
        guard canShowDropBox, let link else {
            return "Connect a Mac Mirroring device before sending files."
        }
        guard !dropBox.transferring else {
            return "Wait for the current Drop Box transfer to finish."
        }
        dropBox.show(link: link, displayID: selectedDisplayID)
        return dropBox.drop(urls) ? nil : "Could not start the Drop Box transfer."
    }

    private var generation = UUID()
    private var startup: Task<Void, Never>?
    private var session: Task<Void, Never>?
    private var stopping: Task<Void, Never>?
    private var performanceTask: Task<Void, Never>?
    private var clipboardTask: Task<Void, Never>?
    private var cursorTask: Task<Void, Never>?
    private var frontAppTask: Task<Void, Never>?
    /// Tells the paired client which Mac app is in front (packet 121), so its shortcut bar can follow it.
    private func startFrontAppUpdates(_ link: RemoteLink, token: UUID) {
        frontAppTask?.cancel()
        frontAppTask = Task { [weak self, weak link] in
            var previous: String?
            while !Task.isCancelled {
                guard let self, let link, self.generation == token, self.link === link else { return }
                if let app = NSWorkspace.shared.frontmostApplication, let bundle = app.bundleIdentifier,
                   bundle != Bundle.main.bundleIdentifier, bundle != previous {
                    previous = bundle
                    let payload = try? JSONEncoder().encode(["bundle": String(bundle.prefix(200)), "name": String((app.localizedName ?? "").prefix(80))])
                    if let payload { RemoteLink.queue.async { link.send(121, payload) } }
                }
                try? await Task.sleep(for: .milliseconds(400))
            }
        }
    }

    private func watchDrag(_ event: RemoteInput, link: RemoteLink) {
        guard dragOutEnabled else { return }
        if event.kind == "release" || (event.kind == "button" && event.code == 1 && !event.down) {
            dragOut.buttonUp()
        } else if event.kind == "button", event.code == 1 {
            dragOut.buttonDown { [weak self, weak link] drag in
                guard let self, let link, self.link === link, let data = try? JSONEncoder().encode(drag) else { return }
                RemoteLink.queue.async { link.send(123, data) }
            }
        }
    }

    /// Sends one dragged item through the Drop Box transfer; packet 126 says why if it cannot.
    private func sendDragged(_ fetch: RemoteDragFetch, to link: RemoteLink) {
        let token = generation
        Task { [weak self, weak link] in
            guard let self, let link else { return }
            let found = await self.dragOut.file(for: fetch)
            guard self.generation == token, self.link === link else { return }
            let fail: (String) -> Void = { message in
                HostLog.write("Drag out: failed: \(message)")
                RemoteLink.queue.async { link.send(126, Data(message.utf8)) }
            }
            guard let found else { fail("That item is no longer available."); return }
            let cleanUp = { if let folder = found.temporary { try? FileManager.default.removeItem(at: folder) } }
            self.dropBox.attach(link: link)
            guard self.dropBox.drop([found.url], finished: { error in cleanUp(); if let error { fail(error) } }) else {
                cleanUp(); fail("Wait for the current transfer to finish."); return
            }
        }
    }

    private func startCursorUpdates(_ link: RemoteLink, token: UUID) {
        cursorTask?.cancel()
        cursorTask = Task { [weak self, weak link] in
            var previousImage: NSImage?
            var previousHotspot = CGPoint.zero
            var previousPayload: Data?
            while !Task.isCancelled {
                guard let self, let link, self.generation == token, self.link === link else { return }
                // ScreenCaptureKit can composite the cursor into video. AppKit also exposes
                // its artwork and hotspot so clients can keep drawing it at input speed.
                let cursor = self.capture == nil ? NSCursor.arrow : (NSCursor.currentSystem ?? .arrow)
                let image = cursor.image
                let hotspot = cursor.hotSpot
                if previousImage !== image || previousHotspot != hotspot {
                    previousImage = image
                    previousHotspot = hotspot
                    let size = image.size
                    if size.width > 0, size.height > 0, size.width <= 128, size.height <= 128,
                       let tiff = image.tiffRepresentation,
                       let bitmap = NSBitmapImageRep(data: tiff),
                       let png = bitmap.representation(using: .png, properties: [:]),
                       let payload = try? JSONEncoder().encode(NativeCursor(png: png, width: size.width,
                           height: size.height, hotX: hotspot.x, hotY: hotspot.y)),
                       payload.count <= 262_144, payload != previousPayload {
                        previousPayload = payload
                        RemoteLink.queue.async { link.send(12, payload) }
                    }
                }
                do { try await Task.sleep(for: .milliseconds(33)) } catch { return }
            }
        }
    }

    private func stopCursorUpdates() {
        cursorTask?.cancel()
        cursorTask = nil
        frontAppTask?.cancel()
        frontAppTask = nil
    }
    private var clipboardChange = -1
    private func stopClipboard() { clipboardTask?.cancel(); clipboardTask = nil }
    private func sendClipboard(_ link: RemoteLink, force: Bool = false) {
        let pasteboard = NSPasteboard.general
        guard force || pasteboard.changeCount != clipboardChange else { return }
        clipboardChange = pasteboard.changeCount
        guard let text = pasteboard.string(forType: .string), let data = text.data(using: .utf8), data.count <= 1_048_576 else { return }
        RemoteLink.queue.async { link.send(10, data) }
    }
    nonisolated private static func clipboardPNG(_ data: Data) -> Data? {
        guard !data.isEmpty, data.count <= 12 * 1024 * 1024,
              let source = CGImageSourceCreateWithData(data as CFData, nil),
              CGImageSourceGetCount(source) == 1,
              let info = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = info[kCGImagePropertyPixelWidth] as? Int,
              let height = info[kCGImagePropertyPixelHeight] as? Int,
              (1...8192).contains(width), (1...8192).contains(height), width * height <= 24_000_000 else { return nil }
        if CGImageSourceGetType(source) as String? == "public.png",
           CGImageSourceGetStatus(source) == .statusComplete { return data }
        let result = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(result, "public.png" as CFString, 1, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else { return nil }
        CGImageDestinationAddImage(destination, image, nil)
        return CGImageDestinationFinalize(destination) ? result as Data : nil
    }

    private func clipboardPacket(_ type: UInt8, data: Data, link: RemoteLink) {
        switch type {
        case 9:
            stopClipboard()
            if data == Data([1]) {
                clipboardChange = NSPasteboard.general.changeCount
                clipboardTask = Task { [weak self, weak link] in
                    while !Task.isCancelled {
                        do { try await Task.sleep(for: .milliseconds(400)) } catch { return }
                        guard let self, let link, self.link === link else { return }
                        self.sendClipboard(link)
                    }
                }
            }
        case 10:
            guard data.count <= 1_048_576, let text = String(data: data, encoding: .utf8) else { return }
            NSPasteboard.general.clearContents(); NSPasteboard.general.setString(text, forType: .string)
            clipboardChange = NSPasteboard.general.changeCount
        case 11: sendClipboard(link, force: true)
        default: break
        }
    }
    init() {
        refreshDisplays()
        nativeDisplay.onLost = { [weak self] message in self?.nativeDisplayLost(message) }
        nativeDisplay.onBlocked = { [weak self] in self?.nativeDisplayBlocked = true }
        nativeDisplay.onUnblocked = { [weak self] in self?.nativeDisplayBlocked = false }
        NotificationCenter.default.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.refreshPermissions(); self?.refreshKeepRunning() }
        }
        screenObserver = NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.refreshDisplays() }
        }
    }
    /// Mirroring needs a physical display to mirror. Until one is chosen, that is the Mac's main display.
    private func chooseDefaultMirrorTarget() {
        guard mirrorExternalDisplay, mirrorTargetUUID.isEmpty else { return }
        let main = NativeDisplayController.displayUUID(CGMainDisplayID())
        guard let target = mirrorTargets.first(where: { $0.id == main }) ?? mirrorTargets.first else { return }
        mirrorTargetUUID = target.id
        UserDefaults.standard.set(target.name, forKey: "mirrorTargetName")
        HostLog.write("Display: mirroring \(target.name) by default")
    }
    private func refreshDisplays() {
        var count: UInt32 = 0
        if CGGetOnlineDisplayList(0, nil, &count) == .success {
            var ids = [CGDirectDisplayID](repeating: 0, count: Int(count) + 4)
            if CGGetOnlineDisplayList(UInt32(ids.count), &ids, &count) == .success {
                mirrorTargets = ids.prefix(Int(count)).compactMap { id in
                    guard CGDisplayVendorNumber(id) != DisplaySpec.iPadRetina(serial: 1).vendorID,
                          let uuid = NativeDisplayController.displayUUID(id) else { return nil }
                    let screen = NSScreen.screens.first { ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value == id }
                    let name = screen?.localizedName ?? (uuid == mirrorTargetUUID ? UserDefaults.standard.string(forKey: "mirrorTargetName") : nil) ?? "Display \(id)"
                    return MirrorTarget(id: uuid, name: name)
                }
            }
        }
        chooseDefaultMirrorTarget()
        displays = NSScreen.screens.compactMap { screen in
            guard let number = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else { return nil }
            let id = number.uint32Value; let mode = CGDisplayCopyDisplayMode(id)
            return HostDisplay(id: id, name: "\(screen.localizedName) • \(mode?.pixelWidth ?? 0) × \(mode?.pixelHeight ?? 0)")
        }
        if !displays.contains(where: { $0.id == selectedDisplayID }) { selectedDisplayID = displays.first?.id ?? CGMainDisplayID() }
    }
    /// The native display died on its own and the controller already tore it down.
    /// Ends whatever was using it; the session's own cleanup releases nothing twice.
    private func nativeDisplayLost(_ message: String) {
        if testingDisplay {
            HostLog.write("Test Display: \(message)")
            if displayTestFailure == nil { displayTestFailure = message }
            displayTest?.cancel()
            return
        }
        guard sessionDisplay, let link = self.link else {
            HostLog.write("Native display lost with no session using it: \(message)")
            return
        }
        HostLog.write("Session: \(message)")
        RemoteLink.queue.async { link.close(message) }
    }
    /// Releases the display this session acquired, at most once. Concurrent callers wait for the same release.
    private func releaseSessionDisplay() async {
        restoreMonitor()
        if let releasingDisplay { await releasingDisplay.value; return }
        guard sessionDisplay else { return }
        sessionDisplay = false
        let task = Task { @MainActor in
            let confirmed = await self.nativeDisplay.remove()
            HostLog.write("Session: Mac Mirroring Display removed, confirmed=\(confirmed)")
        }
        releasingDisplay = task; await task.value; releasingDisplay = nil
    }
    /// Mac-only check of the native display: create, capture about 5 s, remove. Never makes it main.
    func testNativeDisplay() {
        guard !running, !connected, !testingDisplay, !changingDisplays, link == nil,
              !nativeDisplay.isBlocked, MMVirtualDisplay.isSupported() else { return }
        testingDisplay = true; displayTestFailure = nil
        status = "Testing Mac Mirroring Display…"
        HostLog.write("Test Display: starting")
        displayTest = Task { await self.runDisplayTest() }
    }
    private func runDisplayTest() async {
        var capture: ScreenStream?
        var frames: Int?
        var setupError: String?
        do {
            let id = try await nativeDisplay.create(extendTargetUUID: mirrorTargetUUID.isEmpty ? nil : mirrorTargetUUID)
            nativeDisplay.keepPreviousMain()
            HostLog.write("Test Display: display \(id) ready, capturing for 5 s")
            let stream = ScreenStream(); capture = stream
            stream.onPacket = { _, _, done in done() }
            stream.onError = { [weak self] message in Task { @MainActor in
                guard let self, self.testingDisplay else { return }
                HostLog.write("Test Display: capture error: \(message)")
                if self.displayTestFailure == nil { self.displayTestFailure = message }
                self.displayTest?.cancel()
            } }
            try await stream.start(displayID: id, nativeResolution: nativeResolution, optimized: false)
            try await Task.sleep(for: .seconds(5))
            frames = await withCheckedContinuation { continuation in
                RemoteLink.queue.async { continuation.resume(returning: stream.encodedFrames) }
            }
        } catch {
            setupError = error is CancellationError ? "Test Display was cancelled." : error.localizedDescription
        }
        await capture?.stop()
        let confirmed = await nativeDisplay.remove()
        var failure = displayTestFailure ?? (frames == nil ? setupError : nil)
        if failure == nil, frames == 0 {
            // The display came up but capture produced nothing, so it isn't usable.
            failure = "no frames were encoded in 5 s"
        }
        if let failure {
            HostLog.write("Test Display: failed: \(failure), removal confirmed=\(confirmed)")
            status = "Test Display failed: \(failure)\(blockedSuffix)"
        } else {
            let count = frames ?? 0
            HostLog.write("Test Display: mode ok, \(count) frames in 5 s, removal confirmed=\(confirmed)")
            status = confirmed ? "Test Display passed • \(count) frames in 5 s • display removed"
                : "Test Display: \(count) frames in 5 s, but removal could not be confirmed\(blockedSuffix)"
        }
        displayTest = nil; displayTestFailure = nil; testingDisplay = false
    }
    func authenticatePairing(reason: String) async -> Bool {
        let context = LAContext()
        context.touchIDAuthenticationAllowableReuseDuration = 0
        defer { context.invalidate() }
        do {
            return try await context.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: reason)
        } catch {
            HostLog.write("Pairing authorization did not complete")
            return false
        }
    }

    func resetPairing() {
        Task {
            guard !connected, !changingDisplays,
                  await authenticatePairing(reason: "Reset Mac Mirroring pairing and revoke access for previously paired devices"),
                  !connected, !changingDisplays else { return }
            await shutdown()
            guard HostPairingStore.forget() else {
                // Starting again would reload the old code, so stay off.
                HostLog.write("Pairing reset failed: the old pairing code is still stored")
                status = "Couldn't remove the old pairing, so devices keep their access. Sharing is off."
                return
            }
            hasPaired = false; code = ""
            start()
        }
    }
    /// Starts listening right away. The iPad display is only set up once an iPad actually connects.
    func start() {
        guard !running, !changingDisplays, !testingDisplay else { return }
        guard let saved = HostPairingStore.loadOrCreate() else { status = "Pairing could not be saved to the Mac Keychain."; return }
        code = saved
        let token = UUID(); generation = token
        do {
            let parameters = try RemoteLink.parameters(code: saved)
            parameters.allowLocalEndpointReuse = true
            #if DEBUG
            // Simulator testing only: a Mac can't reach its own tailnet address, so a Debug build
            // started with this variable listens on loopback instead. Compiled out of Release.
            let loopbackTest = ProcessInfo.processInfo.environment["MAC_MIRRORING_LOOPBACK_TEST"] == "1"
            let tailnet = loopbackTest ? "127.0.0.1" : ExperimentNetwork.tailnetIPv4
            #else
            let tailnet = ExperimentNetwork.tailnetIPv4
            #endif
            guard let address = tailnet else {
                status = "Connect Tailscale, then click Start Sharing."; return
            }
            parameters.requiredLocalEndpoint = .hostPort(host: NWEndpoint.Host(address), port: 49734)
            let listener = try NWListener(using: parameters)
            self.listener = listener; running = true; status = "Ready"
            HostLog.write("Listening on tailnet address, port 49734 (\(HostRelease.label)); stable route unchanged")
            let ingress = HostConnectionIngress(blockedAddresses: blockedAddresses) { [weak self] probe, type, data in
                Task { @MainActor [weak self, weak probe] in
                    guard let self, let probe, self.running, self.generation == token else { return }
                    self.acceptAuthenticated(probe, type: type, data: data, token: token)
                }
            }
            self.ingress = ingress
            listener.newConnectionHandler = { connection in ingress.accept(connection) }
            listener.stateUpdateHandler = { [weak self] state in
                if case .failed(let error) = state { Task { @MainActor in
                    guard let self, self.generation == token else { return }
                    HostLog.write("Listener failed: \(error.localizedDescription)")
                    await self.shutdown(); self.status = "\(error.localizedDescription) • click Start Sharing to retry"
                } }
            }
            listener.start(queue: RemoteLink.queue)
            refreshLocalListener()
            startLocalWatch()
        } catch {
            HostLog.write("Could not start listener: \(error.localizedDescription)")
            status = "\(error.localizedDescription) • click Start Sharing to retry"
        }
    }
    /// A second listener on the Mac's private Wi-Fi address, only while the setting is on. It shares the
    /// same pairing key, connection handling and block list as the Tailscale listener.
    func refreshLocalListener() {
        localListener?.stateUpdateHandler = nil; localListener?.cancel(); localListener = nil
        guard running, allowLocalNetwork, let ingress, !code.isEmpty, let lan = ExperimentNetwork.lanIPv4,
              let parameters = try? RemoteLink.parameters(code: code) else {
            if localRoute != LocalRoute() { localRoute = LocalRoute() }
            return
        }
        parameters.allowLocalEndpointReuse = true
        parameters.requiredLocalEndpoint = .hostPort(host: NWEndpoint.Host(lan), port: 49734)
        guard let listener = try? NWListener(using: parameters) else {
            HostLog.write("Could not listen on the local network address")
            localRoute = LocalRoute(); return
        }
        listener.newConnectionHandler = { connection in ingress.accept(connection) }
        listener.stateUpdateHandler = { state in
            if case .failed(let error) = state { HostLog.write("Local network listener failed: \(error.localizedDescription)") }
        }
        listener.start(queue: RemoteLink.queue)
        localListener = listener
        localRoute = LocalRoute(name: ExperimentNetwork.localHostName, lan: lan)
        HostLog.write("Also listening on the local network address, port 49734")
    }
    /// The Wi-Fi address can change (new network, lease renewal), so rebind when it does.
    private func startLocalWatch() {
        localWatch?.cancel()
        localWatch = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(15))
                guard let self, !Task.isCancelled, self.running, self.allowLocalNetwork else { continue }
                if ExperimentNetwork.lanIPv4 != self.localRoute.lan { self.refreshLocalListener() }
            }
        }
    }
    private static func initialViewport(_ hello: Data) -> RemoteDesktopViewport? {
        guard (6...133).contains(hello.count),
              let viewport = try? JSONDecoder().decode(RemoteDesktopViewport.self, from: Data(hello.dropFirst(5))),
              viewport.valid else { return nil }
        return viewport
    }
    private func acceptAuthenticated(_ probe: RemoteLink, type: UInt8, data: Data, token: UUID) {
        if let address = HostConnectionIngress.peerAddress(probe.connection.endpoint), blockedAddresses.contains(address) {
            RemoteLink.queue.async { probe.reject("This Tailscale address is blocked on the Mac.") }
            return
        }
        guard pendingConnections.count + takeoverConnections.count < 4 else { RemoteLink.queue.async { probe.close() }; return }
        let ingress = self.ingress
        RemoteLink.queue.async { ingress?.handedOff(probe) }
            if type == 60 {
                guard data.count <= 128, let nonce = String(data: data, encoding: .utf8),
                      let route = self.audioRoute, self.link != nil, nonce == route.nonce else {
                    HostLog.write("Audio connection rejected: no active session or wrong session token")
                    RemoteLink.queue.async { probe.close("Audio session is no longer active") }; return
                }
                HostLog.write("Audio connection attached to the session")
                RemoteLink.queue.async {
                    route.bind(probe)
                    probe.onClose = { [weak route, weak probe] _ in if let probe { route?.unbind(probe) } }
                    probe.onPacket = { [weak probe] type, data in
                        if type == 50 && data.count <= 64 { probe?.send(51, data) }
                    }
                    probe.send(61, Data()); probe.resumeAfterClassification()
                }
            } else {
                guard type == 59 else {
                    RemoteLink.queue.async { probe.reject("Update the iPad app to connect.") }; return
                }
                guard self.link == nil, !self.changingDisplays else {
                    self.offerTakeover(probe, mode: data, token: token); return
                }
                // The first packet of a control connection carries the iPad's chosen video mode (1 = Optimized).
                // Older iPad builds send it empty, which means Standard.
                self.sessionBlackoutRequested = data.count >= 3 ? data[2] == 1 : nil
                self.clientSupportsAAC = data.count >= 4 && data[3] == 1
                self.requestedPortrait = data.count >= 5 && data[4] == 1
                self.requestedKeyboardWorkspace = false; self.macViewerGeometry = MacViewerGeometry.decodeHello(data); self.requestedViewport = Self.initialViewport(data); self.appliedViewport = nil
                self.optimizedRequested = type == 59 && data.first == 1 && data.dropFirst().first == 2
                HostLog.write("Control connection from an iPad • first packet type \(type) • video mode \(self.optimizedRequested ? "Optimized" : "Standard")")
                self.acceptControl(probe, token: token)
                RemoteLink.queue.async {
                    probe.onReady?()
                    if type != 59 { probe.onPacket?(type, data) }
                    probe.resumeAfterClassification()
                }
            }
    }
    /// The socket is already PSK-authenticated. A busy notice never ends a session;
    /// only confirmation of its short-lived, socket-bound offer can do that.
    private func offerTakeover(_ probe: RemoteLink, mode: Data, token: UUID) {
        let id = ObjectIdentifier(probe)
        var consent = SessionTakeoverConsent(now: ProcessInfo.processInfo.systemUptime)
        let offer = consent.nonce
        let expected = self.link
        takeoverConnections[id] = probe
        HostLog.write("Offering confirmed session takeover")
        RemoteLink.queue.async {
            probe.onPacket = { [weak self, weak probe, weak expected] type, data in
                guard type == 96, data == Data(offer.utf8) else { return }
                Task { @MainActor in
                    guard let self, let probe, self.generation == token,
                          self.takeoverConnections[id] === probe else { return }
                    guard consent.consume(data, now: ProcessInfo.processInfo.systemUptime) else { return }
                    guard self.takeoverTask == nil, self.link === expected else {
                        self.takeoverConnections[id] = nil
                        RemoteLink.queue.async { probe.reject("The active session changed. Connect again.") }; return
                    }
                    self.takeoverTask = Task { [weak self, weak probe] in
                        guard let self, let probe else { return }
                        defer { self.takeoverTask = nil }
                        // Reject includes a reason on the old client's control socket,
                        // whose close handler performs input/audio/display cleanup.
                        RemoteLink.queue.async {
                            expected?.reject("This session ended because another connection took over.")
                            RemoteLink.queue.asyncAfter(deadline: .now() + 1) { expected?.close("Session replaced by a confirmed connection") }
                        }
                        for _ in 0..<150 {
                            guard !Task.isCancelled, self.generation == token,
                                  self.takeoverConnections[id] === probe else { return }
                            if self.link == nil && !self.changingDisplays {
                                self.takeoverConnections[id] = nil
                                self.sessionBlackoutRequested = mode.count >= 3 ? mode[2] == 1 : nil
                                self.clientSupportsAAC = mode.count >= 4 && mode[3] == 1
                                self.requestedPortrait = mode.count >= 5 && mode[4] == 1
                                self.requestedKeyboardWorkspace = false; self.macViewerGeometry = MacViewerGeometry.decodeHello(mode); self.requestedViewport = Self.initialViewport(mode); self.appliedViewport = nil
                                self.optimizedRequested = mode.first == 1 && mode.dropFirst().first == 2
                                self.acceptControl(probe, token: token)
                                RemoteLink.queue.async { probe.onReady?() }
                                HostLog.write("Confirmed session takeover completed")
                                return
                            }
                            do { try await Task.sleep(for: .milliseconds(100)) } catch { return }
                        }
                        self.takeoverConnections[id] = nil
                        RemoteLink.queue.async { probe.reject("The previous session is still stopping. Try connecting again.") }
                    }
                }
            }
            probe.send(95, Data(offer.utf8)); probe.resumeAfterClassification()
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 30) { [weak self, weak probe] in
            guard let self, let probe, self.takeoverConnections[id] === probe else { return }
            self.takeoverConnections[id] = nil
            RemoteLink.queue.async { probe.reject("Session takeover offer expired. Connect again.") }
        }
    }
    private func acceptControl(_ link: RemoteLink, token: UUID) {
        let incomingFiles = self.incomingFiles
        let fileSession = UUID()
        RemoteLink.queue.async { incomingFiles.start(session: fileSession) }
        self.link = link; peerDeviceName = nil; peerConnectedAt = nil; status = "Pairing…"
        let route = SessionAudioRoute(control: link); audioRoute = route
        route.onDiagnostic = { HostLog.write("Audio: " + $0) }
        let compressedAudio = clientSupportsAAC && optimizedRequested
        RemoteLink.queue.async { route.setCompressed(compressedAudio) }
        HostLog.write("Session audio target: \(compressedAudio ? "AAC-LC 128 kb/s" : "PCM compatibility")")
        DispatchQueue.main.asyncAfter(deadline: .now() + 15) { [weak self, weak link] in
            guard let self, let link, self.link === link, self.capture == nil else { return }
            HostLog.write("Session closed: setup did not finish within 15 s")
            RemoteLink.queue.async { link.close("Pairing timed out") }
        }
        RemoteLink.queue.sync {
        link.onReady = { [weak self, weak link] in Task { @MainActor in
            guard let self, let link, self.generation == token, self.link === link else { return }
            var hello = ["windowScreenshot": "v1", "fullKeyboard": "v1", "rawKeyboard": "v1", "desktopViewport": "v1", "displayOrientation": "v1", "audioAAC": "v1", "name": Host.current().localizedName ?? ProcessInfo.processInfo.hostName, "clipboard": "text-v1", "files": "files-v1", "fileUpload": "v1", "audioLaneNonce": route.nonce, "touchProbe": "v1", "edgeResize": "v1",
                         "doubleClickInterval": String(format: "%.3f", NSEvent.doubleClickInterval)]
            hello["backgroundPause"] = "v1"
            hello["dropPaste"] = "v1"
            hello["finderSend"] = "v1"
            hello["clientPiPFrameHold"] = "v1"
            hello["clipboardImage"] = "v1"
            hello["liveText"] = "v1"
            hello["directScribble"] = "v1"
            if DockSwipe.isAvailable { hello["dockSwipe"] = "v1" }
            hello["windowControls"] = "v1"
            hello["frontApp"] = "v1"
            if let metadata = try? JSONEncoder().encode(hello) {
                RemoteLink.queue.async { link.send(8, metadata) }
            }
            self.startCursorUpdates(link, token: token)
            self.startFrontAppUpdates(link, token: token)
            self.session = Task { await self.beginSession(link, token: token) }
        } }
        var backgroundExpiry: DispatchWorkItem? // Transport-queue confined.
        link.onPacket = { [weak self, weak link] type, data in
            if [UInt8(21), 22, 23, 25].contains(type) {
                var pasteURL: URL?
                guard let reply = incomingFiles.receive(type: type, data: data, session: fileSession,
                                                        onPaste: { pasteURL = $0 }) else { return }
                if let pasteURL {
                    Task { @MainActor [weak self, weak link] in
                        guard let self, let link, self.link === link, self.generation == token else { return }
                        let png = await Task.detached(priority: .utility) {
                            guard let size = try? pasteURL.resourceValues(forKeys: [.fileSizeKey]).fileSize,
                                  size <= 12 * 1024 * 1024,
                                  let data = try? Data(contentsOf: pasteURL, options: .mappedIfSafe) else { return nil as Data? }
                            return Self.clipboardPNG(data)
                        }.value
                        guard self.link === link, self.generation == token else { return }
                        var result = reply
                        let clipboard = NSPasteboard.general
                        let item = NSPasteboardItem()
                        item.setString(pasteURL.absoluteString, forType: .fileURL)
                        if let png { item.setData(png, forType: .png) }
                        clipboard.clearContents()
                        if clipboard.writeObjects([item]), self.input.pasteClipboard() {
                            result.state = "pasteSent"
                        } else {
                            result.state = "savedWithoutPaste"
                        }
                        if let payload = try? JSONEncoder().encode(result) {
                            RemoteLink.queue.async { link.send(24, payload) }
                        }
                    }
                } else if let payload = try? JSONEncoder().encode(reply) {
                    link?.send(24, payload)
                }
                return
            }
            if type == 50, data.count <= 64 { link?.send(51, data); return }
            if type == 41, data.count <= 4096, let report = try? JSONDecoder().decode(AudioPlaybackStatus.self, from: data) {
                Task { @MainActor in
                    guard let self, let link, self.link === link, self.generation == token else { return }
                    self.audioPlaybackStatus = "\(report.state) • \(report.route) • volume \(Int(report.volume * 100))% • \(report.framesPlayed) frames rendered"
                    let now = ProcessInfo.processInfo.systemUptime
                    if now - self.lastAudioLog >= 5 {
                        self.lastAudioLog = now
                        HostLog.write("Audio playback: \(report.state), queue=\(Int(report.queuedMilliseconds))ms, output=\(Int(report.outputMilliseconds))ms, underruns=\(report.underruns), resets=\(report.resets), packets=\(report.packets), codec=\(report.codec)")
                    }
                }
                return
            }
            if type == 42 {
                Task { @MainActor in
                    guard let self, let link, self.link === link, self.generation == token else { return }
                    self.testRemoteAudio()
                }
                return
            }
            if type == 93, data.count == 1 {
                Task { @MainActor in
                    guard let self, let link, self.link === link, self.generation == token else { return }
                    self.textBridge.setMonitoring(data.first == 1)
                }
                return
            }
            if type == 104, data.count <= 256, let battery = try? JSONDecoder().decode(RemoteBatteryStatus.self, from: data), battery.valid {
                Task { @MainActor in
                    guard let self, let link, self.generation == token, self.link === link else { return }
                    self.iPadBattery = battery
                }
                return
            }
            if type == 100, data.count <= 200, let message = String(data: data, encoding: .utf8) {
                HostLog.write("Pencil text: \(message)"); return
            }
            if type == 98, data.count <= 24_000, let edit = try? JSONDecoder().decode(RemoteLiveTextEdit.self, from: data), edit.valid {
                Task { @MainActor in
                    guard let self, let link, self.generation == token, self.link === link else { return }
                    self.textBridge.editLive(edit)
                }
                return
            }
            if type == 91, data.count <= 12_000, let insertion = try? JSONDecoder().decode(RemoteTextInsertion.self, from: data), insertion.valid {
                Task { @MainActor in
                    guard let self, let link, self.link === link, self.generation == token else { return }
                    self.textBridge.insert(insertion)
                }
                return
            }
            if type == 88, data.count == 1, let mode = data.first, mode <= 2 {
                let active = mode != 0
                let repeatCachedFrames = mode == 1
                Task { @MainActor in
                    guard let self, let link, self.generation == token, self.link === link,
                          let capture = self.capture else { return }
                    HostLog.write("PiP preview refresh: \(active ? "on" : "off"), replay cached frames=\(repeatCachedFrames)")
                    self.pipSignalActive = active
                    RemoteLink.queue.async { capture.setPreviewActive(active, repeatCachedFrames: repeatCachedFrames) }
                    self.previewBlackoutCheck?.cancel()
                    self.previewBlackoutCheck = Task { [weak self] in
                        var check = 0
                        while active || check < 3 {
                            // Poll fast while PiP is up: each reset shows the desktop until rewritten.
                            do { try await Task.sleep(for: .milliseconds(active ? 100 : check == 0 ? 250 : 750)) } catch { return }
                            guard let self, self.generation == token, self.capture != nil else { return }
                            if !self.rotatingDisplay {
                                await self.reconcileMonitorBlackout(afterGeometryChange: true)
                            }
                            check += 1
                        }
                    }
                }
                return
            }
            if type == 87, data.count <= 1024, let state = String(data: data, encoding: .utf8) {
                HostLog.write("iPad PiP: \(state)"); return
            }
            if type == 82, data.count == 8 {
                Task { @MainActor in
                    guard let self, let link, self.generation == token, self.link === link,
                          let capture = self.capture else { return }
                    RemoteLink.queue.async { capture.acknowledgeVideo(data) }
                }
                return
            }
            if type == 112, data.count <= 32_768,
               let edit = try? JSONDecoder().decode(RemoteKeyboardEdit.self, from: data), edit.valid {
                Task { @MainActor in
                    guard let self, let link, self.generation == token, self.link === link else { return }
                    let accepted = self.input.receiveKeyboard(edit)
                    RemoteLink.queue.async { link.send(113, Data([accepted ? 1 : 0])) }
                }
                return
            }
            if type == 111, data.count <= 128 {
                let keyboardWorkspace = (try? JSONSerialization.jsonObject(with: data) as? [String: Any])?["keyboardWorkspace"] as? Bool == true
                let viewport = data.isEmpty ? nil : try? JSONDecoder().decode(RemoteDesktopViewport.self, from: data)
                guard data.isEmpty || viewport?.valid == true else { return }
                Task { @MainActor in
                    guard let self, let link, self.generation == token, self.link === link else { return }
                    self.requestedViewport = viewport
                    self.requestedKeyboardWorkspace = keyboardWorkspace
                    self.changeDisplayOrientation(link, token: token)
                }
                return
            }
            if type == 110, data.count == 1, let orientation = data.first, orientation <= 1 {
                Task { @MainActor in
                    guard let self, let link, self.generation == token, self.link === link else { return }
                    self.requestedPortrait = orientation == 1
                    self.changeDisplayOrientation(link, token: token)
                }
                return
            }
            if type == 84, data.count == 1, let mode = data.first, mode <= 1 {
                Task { @MainActor in
                    guard let self, let link, self.generation == token, self.link === link else { return }
                    self.changeVideoMode(mode == 1, link: link, token: token)
                }
                return
            }
            if type == 116, data.count == 1, let value = data.first, value <= 1 {
                backgroundExpiry?.cancel()
                backgroundExpiry = nil
                if value == 1 {
                    let expiry = DispatchWorkItem { [weak link] in link?.reject("Background session expired after 5 minutes.") }
                    backgroundExpiry = expiry
                    RemoteLink.queue.asyncAfter(deadline: .now() + .seconds(300), execute: expiry)
                }
                Task { @MainActor in
                    guard let self, let link, self.link === link, self.generation == token,
                          let capture = self.capture else { return }
                    RemoteLink.queue.async { capture.setClientPaused(value == 1) }
                }
                return
            }
            if type == 81 {
                Task { @MainActor in
                    guard let self, let link, self.generation == token, self.link === link else { return }
                    self.capture?.requestKeyframe()
                }
                return
            }
            if type == 30 {
                Task { @MainActor in
                    guard let self, let link, self.generation == token, self.link === link else { return }
                    self.input.keyboardHeartbeat()
                }
                return
            }
            if type == 20 || type == 24 {
                Task { @MainActor in
                    guard let self, let link, self.generation == token, self.link === link else { return }
                    if type == 20 { self.dropBox.show(link: link, displayID: self.selectedDisplayID) }
                    else if data.count <= 4096, let reply = try? JSONDecoder().decode(FileReply.self, from: data) { self.dropBox.reply(reply) }
                }
                return
            }
            if type == 26 {
                Task { @MainActor in
                    guard let self, let link, self.generation == token, self.link === link else { return }
                    self.sendFinderSelection(to: link)
                }
                return
            }
            if type == 120, data.count == 1, let value = data.first, value <= 1 {
                Task { @MainActor in
                    guard let self, let link, self.link === link, self.generation == token else { return }
                    self.sessionBlackoutRequested = value == 1
                    HostLog.write("Monitor blackout: remote requested \(value == 1 ? "on" : "off")")
                    if value == 0 { self.restoreMonitor() }
                    else if self.connected { await self.reconcileMonitorBlackout() }
                }
                return
            }
            if type == 119, data.count <= 256, let name = String(data: data, encoding: .utf8) {
                let clean = String(name.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) }).trimmingCharacters(in: .whitespacesAndNewlines)
                Task { @MainActor in
                    guard let self, let link, self.link === link, self.generation == token,
                          !clean.isEmpty, self.peerDeviceName == nil else { return }
                    self.peerDeviceName = String(clean.prefix(64))
                    if self.peerConnectedAt != nil { self.recordConnection(link, notify: true) }
                }
                return
            }
            if type == 117 {
                let png = Self.clipboardPNG(data)
                Task { @MainActor in
                    guard let self, let link, self.generation == token, self.link === link else { return }
                    var copied = false
                    if let png {
                        let board = NSPasteboard.general
                        board.clearContents()
                        copied = board.setData(png, forType: .png)
                        self.clipboardChange = board.changeCount
                    }
                    let result = Data([copied ? 1 : 0])
                    RemoteLink.queue.async { link.send(118, result) }
                }
                return
            }
            if [UInt8(9), 10, 11].contains(type), data.count <= 1_048_576 {
                Task { @MainActor in
                    guard let self, let link, self.generation == token, self.link === link else { return }
                    self.clipboardPacket(type, data: data, link: link)
                }
                return
            }
            if type == 114, data.count <= 2048, let point = try? JSONDecoder().decode(RemoteInput.self, from: data),
               point.x.isFinite, point.y.isFinite, (0...1).contains(point.x), (0...1).contains(point.y) {
                Task { @MainActor in
                    guard let self, let link, self.generation == token, self.link === link,
                          self.capture != nil, !self.rotatingDisplay else { return }
                    self.captureTappedWindow(x: point.x, y: point.y)
                }
                return
            }
            if type == 122, data == Data([1]) {
                Task { @MainActor in
                    guard let self, let link, self.generation == token, self.link === link else { return }
                    self.dragOutEnabled = true
                }
                return
            }
            if type == 124, data.count <= 64 {
                Task { @MainActor in
                    guard let self, let link, self.generation == token, self.link === link, self.dragOutEnabled else { return }
                    self.dragOut.buttonUp(); self.input.cancelDrag()
                }
                return
            }
            if type == 125, data.count <= 256, let fetch = try? JSONDecoder().decode(RemoteDragFetch.self, from: data) {
                Task { @MainActor in
                    guard let self, let link, self.generation == token, self.link === link, self.dragOutEnabled else { return }
                    self.sendDragged(fetch, to: link)
                }
                return
            }
            guard type == 3, data.count <= 2048, let event = try? JSONDecoder().decode(RemoteInput.self, from: data),
                  event.x.isFinite, event.y.isFinite else { return }
            Task { @MainActor in guard let self, let link, self.generation == token, self.link === link, !self.rotatingDisplay else { return }; if let capture = self.capture { RemoteLink.queue.async { capture.noteInteraction() } }; if event.kind == "touchProbe" { self.answerTouchProbe(event, link: link); return }; if event.kind == "release" { MouseBindings.shared.resetHeld() }; if event.kind == "button", event.down { self.input.cancelMomentum() }; if !MouseBindings.shared.receive(event) { self.input.receive(event) }; self.watchDrag(event, link: link) }
        }
        link.onClose = { [weak self, weak link] reason in
            backgroundExpiry?.cancel()
            Task { @MainActor in
            HostLog.write("Session ended: \(reason)")
            guard let self, self.generation == token, self.link === link else { return }
            self.dragOutEnabled = false; self.dragOut.reset()
            self.changingDisplays = true; self.stopClipboard(); self.stopCursorUpdates(); self.dropBox.stop()
            RemoteLink.queue.async { incomingFiles.abort() }
            self.performanceTask?.cancel(); self.performanceTask = nil
            let route = self.audioRoute; self.audioRoute = nil
            RemoteLink.queue.async { route?.close() }
            self.session?.cancel(); await self.session?.value; self.session = nil
            let capture = self.capture; self.capture = nil
            self.textBridge.stop(); MouseBindings.shared.endSession(); self.input.release(); self.audioMute?.restore(); self.audioMute = nil
            await capture?.stop()
            await self.releaseSessionDisplay()
            self.displayWake.end()
            self.connected = false
            guard self.generation == token else { return }
            self.link = nil; self.changingDisplays = false
            self.status = "\(reason) • ready for your iPad\(self.blockedSuffix)"
        } }
        }

    }
    private let touchProbeQueue = DispatchQueue(label: "com.macmirroring.touch-probe", qos: .userInteractive)
    /// Touch Laptop: tells the iPad whether a touch landed on a window's top bar or toolbar,
    /// so a one-finger drag there moves the window instead of scrolling.
    private var windowScreenshotBusy = false
    private func captureTappedWindow(x: Double, y: Double) {
        guard !windowScreenshotBusy else { return }
        windowScreenshotBusy = true
        let token = generation
        let bounds = input.bounds
        let point = CGPoint(x: bounds.minX + x * bounds.width, y: bounds.minY + y * bounds.height)
        Task { @MainActor [weak self] in
            guard let self else { return }
            var saved = false
            defer {
                self.windowScreenshotBusy = false
                if self.generation == token, let link = self.link {
                    let result = Data([saved ? 1 : 0])
                    RemoteLink.queue.async { link.send(115,result) }
                }
            }
            do {
                let content = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true)
                guard self.generation == token, self.capture != nil, !self.rotatingDisplay,
                      self.input.bounds == bounds else { return }
                // CG window order is front-to-back. Ignore our privacy cover and
                // non-application overlays; capture the chosen window independently.
                let ordered = CGWindowListCopyWindowInfo(.optionOnScreenOnly, kCGNullWindowID) as? [[String:Any]] ?? []
                let ownPID = ProcessInfo.processInfo.processIdentifier
                let candidates = content.windows.filter { $0.windowLayer == 0 && $0.owningApplication?.processID != ownPID && $0.frame.contains(point) }
                let window = ordered.compactMap { entry -> SCWindow? in
                    guard let id = entry[kCGWindowNumber as String] as? NSNumber else { return nil }
                    return candidates.first { $0.windowID == id.uint32Value }
                }.first
                guard let window else { HostLog.write("Window screenshot: no application window under tap"); return }
                let filter = SCContentFilter(desktopIndependentWindow: window)
                let config = SCStreamConfiguration()
                let scale = CGFloat(filter.pointPixelScale)
                config.width = min(8192, max(1, Int(filter.contentRect.width * scale)))
                config.height = min(8192, max(1, Int(filter.contentRect.height * scale)))
                config.showsCursor = false
                let image = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
                guard self.generation == token, self.capture != nil else { return }
                let bitmap = NSBitmapImageRep(cgImage:image)
                guard let png = bitmap.representation(using:.png,properties:[:]) else { return }
                let desktop = FileManager.default.urls(for:.desktopDirectory,in:.userDomainMask)[0]
                let date = DateFormatter(); date.dateFormat = "yyyy-MM-dd 'at' HH.mm.ss"
                let destination = desktop.appendingPathComponent("Screenshot \(date.string(from:Date()))-\(UUID().uuidString.prefix(6)).png")
                try png.write(to:destination,options:.atomic)
                saved = true
                HostLog.write("Window screenshot: saved tapped application window to Desktop (privacy cover excluded)")
            } catch { HostLog.write("Window screenshot failed: \(error.localizedDescription)") }
        }
    }

    private func answerTouchProbe(_ event: RemoteInput, link: RemoteLink) {
        let bounds = input.bounds, id = event.code
        let point = CGPoint(x: bounds.minX + min(1, max(0, event.x)) * bounds.width,
                            y: bounds.minY + min(1, max(0, event.y)) * bounds.height)
        let allowed = bounds.width > 0 && bounds.height > 0 && AXIsProcessTrusted()
        touchProbeQueue.async { [weak link] in
            var grab = allowed && WindowGrabProbe.isWindowGrabRegion(at: point)
            var answer = TouchProbeAnswer(id: id, grab: grab)
            if !grab, bounds.width > 0, bounds.height > 0,
               let edge = WindowGrabProbe.edgeSnap(at: point, frames: WindowGrabProbe.visibleWindowFrames()) {
                grab = true
                answer = TouchProbeAnswer(id: id, grab: true,
                                          snapX: Double((edge.x - bounds.minX) / bounds.width),
                                          snapY: Double((edge.y - bounds.minY) / bounds.height))
            }
            guard let data = try? JSONEncoder().encode(answer) else { return }
            RemoteLink.queue.async { link?.send(97, data) }
        }
    }
    private func changeVideoMode(_ optimized: Bool, link: RemoteLink, token: UUID) {
        optimizedRequested = optimized
        let route = audioRoute, compressedAudio = clientSupportsAAC && optimized
        RemoteLink.queue.async { route?.setCompressed(compressedAudio) }
        let previous = session
        session = Task { [weak self, weak link] in
            await previous?.value
            guard let self, let link, !Task.isCancelled, self.link === link,
                  self.generation == token, let capture = self.capture else { return }
            do {
                while capture.optimized != self.optimizedRequested {
                    let mode = self.optimizedRequested
                    HostLog.write("Video profile: switching to \(mode ? "Optimized" : "Standard") without detaching the display")
                    try await capture.reconfigure(optimized: mode)
                    guard !Task.isCancelled, self.link === link else { return }
                }
                self.status = "Connected • \(capture.optimized ? "Adaptive" : "Full Resolution") video"
            } catch {
                HostLog.write("Video profile switch failed: \(error.localizedDescription)")
                RemoteLink.queue.async { link.reject(error.localizedDescription) }
            }
        }
    }
    private func geometryValidator(protectDock: Bool) -> (CGDirectDisplayID) async throws -> Void {
        { source in
            guard let target = self.nativeDisplay.activeMirrorTargetUUID.flatMap(NativeDisplayController.id(for:)) else { return }
            if !protectDock {
                try self.nativeDisplay.restoreKeyboardMirror(source: source, target: target)
                return
            }
            do {
                try await self.verifyMirroredDock(source: source, target: target)
            } catch {
                try Task.checkCancellation()
                try self.nativeDisplay.fitKeyboardMirror(source: source, target: target)
                try await self.verifyMirroredDock(source: source, target: target)
            }
        }
    }
    private func changeDisplayOrientation(_ link: RemoteLink, token: UUID) {
        let previous = session
        session = Task { [weak self, weak link] in
            await previous?.value
            guard let self, let link, !Task.isCancelled, self.generation == token,
                  self.link === link, let capture = self.capture else { return }
            self.rotatingDisplay = true
            defer { self.rotatingDisplay = false }
            while self.appliedPortrait != self.requestedPortrait || self.appliedViewport != self.requestedViewport {
                let requested = self.requestedPortrait, viewport = self.requestedViewport
                let protectDock = self.requestedKeyboardWorkspace
                self.input.release()
                self.textBridge.stop()
                await capture.stop()
                guard !Task.isCancelled, self.link === link else { return }
                do {
                    try await self.nativeDisplay.setGeometry(portrait: requested, viewport: viewport, validate: self.geometryValidator(protectDock: protectDock))
                    guard !Task.isCancelled, self.link === link else { return }
                    try await capture.reconfigure(optimized: self.optimizedRequested)
                    self.appliedPortrait = requested; self.appliedViewport = viewport
                    self.input.bounds = capture.displayBounds
                    self.textBridge.start(link, displayBounds: capture.displayBounds)
                    HostLog.write("Display orientation: \(requested ? "portrait" : "landscape")")
                } catch {
                    HostLog.write("Display rotation failed: \(error.localizedDescription)")
                    // Controller already restores the previous mode on failure.
                    do {
                        try await capture.reconfigure(optimized: self.optimizedRequested)
                        self.input.bounds = capture.displayBounds
                        self.textBridge.start(link, displayBounds: capture.displayBounds)
                    } catch { RemoteLink.queue.async { link.close("Display rotation failed; reconnect to restore the desktop") } }
                    break
                }
            }
            guard !Task.isCancelled, self.link === link else { return }
            await self.reconcileMonitorBlackout(afterGeometryChange: true)
        }
    }
    /// A mirror may retain a larger coordinate space for the Dock than the
    /// virtual source has. Let the Dock settle and reject a clipped layout.
    private func verifyMirroredDock(source: CGDirectDisplayID, target: CGDirectDisplayID) async throws {
        for attempt in 0..<7 {
            try await Task.sleep(for: .milliseconds(200))
            let stream = CGDisplayBounds(source)
            let mirror = CGDisplayBounds(target)
            if let dock = visibleDockBounds() {
                if stream.insetBy(dx: -1, dy: -1).contains(dock) {
                    HostLog.write("Dock fits requested mirror geometry")
                    return
                }
            } else if attempt == 6, stream.insetBy(dx: -1, dy: -1).contains(mirror) {
                // An autohidden Dock or unavailable AX can leave no visible
                // rectangle to check. Accept equal/contained mirror bounds.
                HostLog.write("Mirrored bounds fit requested geometry")
                return
            }
        }
        throw NSError(domain: "MacMirroring.Display", code: 1,
                      userInfo: [NSLocalizedDescriptionKey: "The Dock does not fit the requested mirrored display"])
    }

    private func visibleDockBounds() -> CGRect? {
        guard AXIsProcessTrusted(),
              let app = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.dock").first else { return nil }
        let dock = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetMessagingTimeout(dock, 0.15)
        var children: CFTypeRef?
        guard AXUIElementCopyAttributeValue(dock, kAXChildrenAttribute as CFString, &children) == .success,
              let list = children as? [AXUIElement] else { return nil }
        for child in list {
            var role: CFTypeRef?, position: CFTypeRef?, size: CFTypeRef?
            guard AXUIElementCopyAttributeValue(child, kAXRoleAttribute as CFString, &role) == .success,
                  role as? String == kAXListRole,
                  AXUIElementCopyAttributeValue(child, kAXPositionAttribute as CFString, &position) == .success,
                  AXUIElementCopyAttributeValue(child, kAXSizeAttribute as CFString, &size) == .success,
                  let position, let size, CFGetTypeID(position) == AXValueGetTypeID(),
                  CFGetTypeID(size) == AXValueGetTypeID() else { continue }
            var point = CGPoint.zero, extent = CGSize.zero
            guard AXValueGetValue(position as! AXValue, .cgPoint, &point),
                  AXValueGetValue(size as! AXValue, .cgSize, &extent), extent.width > 0, extent.height > 0 else { continue }
            return CGRect(origin: point, size: extent)
        }
        return nil
    }

    private func beginSession(_ link: RemoteLink, token: UUID) async {
        let capture = ScreenStream(); self.capture = capture
        let route = audioRoute
        capture.onPacket = { [weak link, route] type, data, done in
            guard let link else { done(); return }
            if type == 7 { route?.send(data); done(); return }
            link.send(type, data, completion: done)
        }
        audioCaptureStatus = "Waiting for Mac audio"; audioPlaybackStatus = "Waiting for iPad playback report"
        capture.onAudioStatus = { [weak self, weak link] packets, peak in
            guard let link else { return }
            let report = AudioCaptureStatus(packets: packets, peak: peak, sent: route?.sent ?? link.audioSentPackets, dropped: route?.dropped ?? link.audioDroppedPackets)
            if let data = try? JSONEncoder().encode(report) { link.send(40, data) }
            Task { @MainActor in
                guard let self, self.generation == token, self.link === link else { return }
                self.macAudioOutput = LocalAudioMute.defaultOutputName()
                self.audioCaptureStatus = "\(packets) packets • peak \(Int(min(1, peak) * 100))% • \(report.sent) sent • \(report.dropped) dropped"
            }
        }
        capture.onConfiguration = { [weak link] info in
            if let data = try? JSONEncoder().encode(info) { RemoteLink.queue.async { link?.send(44, data) } }
        }
        capture.onError = { [weak link] error in RemoteLink.queue.async { link?.close(error) } }
        do {
            // The display is created only here, after pairing, for this session. It never turns a
            // physical monitor on or off.
            guard !Task.isCancelled, generation == token else { return }
            HostLog.write("Session: creating Mac Mirroring Display")
            status = "Preparing Mac Mirroring Display…"
            // A sleeping display streams black, so wake it before creating ours.
            await displayWake.begin()
            guard !Task.isCancelled, generation == token else { return }
            chooseDefaultMirrorTarget()
            let mirrorTarget = mirrorExternalDisplay && !mirrorTargetUUID.isEmpty ? mirrorTargetUUID : nil
            let extendTarget = !mirrorExternalDisplay && !mirrorTargetUUID.isEmpty ? mirrorTargetUUID : nil
            let initialPortrait = requestedPortrait
            let desktopGeometry = macViewerGeometry
            var initialGeometry = desktopGeometry?.macViewer ?? requestedViewport
            if let desktopGeometry {
                HostLog.write("Mac viewer: requested \(desktopGeometry.macViewer.width) × \(desktopGeometry.macViewer.height) logical points")
            }
            func createMainDisplay() async throws -> CGDirectDisplayID {
                let id = try await nativeDisplay.create(mirrorTargetUUID: mirrorTarget, extendTargetUUID: extendTarget,
                                                        portrait: initialPortrait, viewport: initialGeometry)
                sessionDisplay = true
                try await nativeDisplay.makeMain()
                if desktopGeometry != nil, initialGeometry != nil,
                   let target = nativeDisplay.activeMirrorTargetUUID.flatMap(NativeDisplayController.id(for:)) {
                    try await verifyMirroredDock(source: id, target: target)
                }
                return id
            }
            let displayID: CGDirectDisplayID
            do {
                displayID = try await createMainDisplay()
            } catch {
                guard desktopGeometry != nil, initialGeometry != nil, !nativeDisplayBlocked, !Task.isCancelled,
                      generation == token, self.link === link else { throw error }
                HostLog.write("Mac viewer: requested mode rejected (\(error.localizedDescription)); restoring the default geometry")
                await releaseSessionDisplay()
                guard !nativeDisplay.isBlocked, !Task.isCancelled, generation == token, self.link === link else { throw error }
                initialGeometry = nil
                displayID = try await createMainDisplay()
            }
            if desktopGeometry != nil { requestedViewport = initialGeometry }
            appliedPortrait = initialPortrait
            appliedViewport = initialGeometry
            guard !Task.isCancelled, generation == token else { return }
            selectedDisplayID = displayID
            let activeMirrorTarget = nativeDisplay.activeMirrorTargetUUID
            HostLog.write(activeMirrorTarget == nil ? "Session: standalone virtual desktop (no external monitor required)" : "Session: selected external display mirrored")
            let displayStatus = " • display \(displayID) (Mac Mirroring Display)"
            // The iPad's real viewport often arrives while the display is still being created. Apply it now,
            // before streaming, so the picture never starts at a default size and then resizes.
            if desktopGeometry == nil, requestedViewport != nil,
               appliedViewport != requestedViewport || appliedPortrait != requestedPortrait {
                let portrait = requestedPortrait, viewport = requestedViewport
                do {
                    try await nativeDisplay.setGeometry(portrait: portrait, viewport: viewport,
                                                        validate: geometryValidator(protectDock: requestedKeyboardWorkspace))
                    appliedPortrait = portrait; appliedViewport = viewport
                    HostLog.write("Session: applied the iPad viewport before streaming")
                } catch {
                    HostLog.write("Session: early viewport apply failed (\(error.localizedDescription)); will retry after start")
                }
                guard !Task.isCancelled, generation == token else { return }
            }
            HostLog.write("Session: starting capture of display \(displayID)")
            try await capture.start(displayID: displayID, nativeResolution: nativeResolution, optimized: optimizedRequested)
            guard !Task.isCancelled, generation == token else { return }
            await reconcileMonitorBlackout()
            HostLog.write("Session: streaming started (\(optimizedRequested ? "Optimized" : "Standard") video)")
            guard !Task.isCancelled, generation == token else { return }
            input.bounds = capture.displayBounds
            performanceTask?.cancel()
            performanceTask = Task { [weak self, weak link] in
                var sampler = ProcessDiagnosticsSampler()
                while !Task.isCancelled {
                    do { try await Task.sleep(for: .seconds(1)) } catch { return }
                    guard let self, let link, self.generation == token, self.link === link else { return }
                    let process = sampler.sample()
                    RemoteLink.queue.async {
                        let report = HostPerformanceDiagnostics(process: process, encodedFrames: capture.encodedFrames,
                            skippedFrames: capture.skippedFrames, encodeMilliseconds: capture.encodeMilliseconds,
                            currentBitrate: capture.currentBitrate, frameRateTier: capture.frameRateTier, forcedKeyframes: capture.forcedKeyframes,
                            deliveryPressure: capture.deliveryPressure, unacknowledgedVideoBytes: capture.unacknowledgedVideoBytes,
                            videoDeliveryBaseline: capture.videoDeliveryBaseline)
                        if let data = try? JSONEncoder().encode(report) { link.send(45, data) }
                    }
                }
            }
            var audioStatus = "audio capture enabled"
            if muteMacAudio {
                let mute = LocalAudioMute(); audioMute = mute
                audioStatus += mute.begin() ? " • Mac muted" : " • Mac mute unavailable"
            }
            guard !Task.isCancelled, generation == token else { return }
            connected = true; hasPaired = true; refreshPermissions(); textBridge.start(link, displayBounds: input.bounds)
            peerConnectedAt = Date()
            recordConnection(link, notify: true)
            HostLog.write("Session details: \(audioStatus)\(displayStatus)")
            status = AXIsProcessTrusted() ? "Connected to iPad" : "Connected · View Only"
        } catch {
            HostLog.write("Session failed during setup: \(error.localizedDescription)")
            let reason: String
            if let captureError = error as? SCStreamError, captureError.code == .userDeclined {
                reason = "macOS denied Screen Recording. On the Mac, open System Settings → Privacy & Security → Screen & System Audio Recording, re-add Mac Mirroring from Applications, then reopen the helper."
            } else {
                reason = error.localizedDescription
            }
            await releaseSessionDisplay()
            RemoteLink.queue.async { link.reject(reason) }
        }
    }
    /// End only the current session. The existing close handler performs complete
    /// session/display cleanup without cancelling the listener or changing its generation.
    func stop() { disconnectClient() }
    /// Open at login, on by default (user request). Uses the public SMAppService login item for this app.
    @AppStorage("openAtLogin") private var openAtLoginWanted = true
    @Published private(set) var openAtLogin = false
    @Published private(set) var loginItemNeedsApproval = false
    func setOpenAtLogin(_ on: Bool) { openAtLoginWanted = on; syncLoginItem() }
    @Published private(set) var keepRunning = false
    @Published private(set) var keepRunningStatus = ""

    func armKeepRunningForLaunch() {
        do {
            try KeepRunning.prepareForLaunch()
            refreshKeepRunning()
        } catch {
            refreshKeepRunning()
            keepRunningStatus = error.localizedDescription
            HostLog.write("Keep Running: \(error.localizedDescription)")
        }
    }

    func refreshKeepRunning() {
        keepRunning = KeepRunning.requested
        switch KeepRunning.service.status {
        case .requiresApproval where keepRunning:
            keepRunningStatus = "Allow Mac Mirroring in System Settings › General › Login Items & Extensions."
        case .enabled where keepRunning && KeepRunning.armedForCurrentSession:
            keepRunningStatus = "Reopens after about 5 seconds if you quit or the app stops unexpectedly."
        default:
            keepRunningStatus = keepRunning ? "Automatic recovery is unavailable." : ""
        }
    }

    func setKeepRunning(_ on: Bool) {
        do {
            if on { try KeepRunning.enable() } else { try KeepRunning.disable() }
            refreshKeepRunning()
        } catch {
            refreshKeepRunning()
            keepRunningStatus = error.localizedDescription
            HostLog.write("Keep Running: \(error.localizedDescription)")
        }
    }

    func quitAndDisableKeepRunning() {
        do {
            try KeepRunning.disable()
            refreshKeepRunning()
            NSApp.terminate(nil)
        } catch {
            refreshKeepRunning()
            keepRunningStatus = error.localizedDescription
            status = "Could not disable crash recovery. Check Login Items & Extensions."
            HostLog.write("Keep Running quit: \(error.localizedDescription)")
        }
    }

    func syncLoginItem() {
        let service = SMAppService.mainApp
        do {
            let wantsLoginItem = openAtLoginWanted
            if wantsLoginItem, service.status != .enabled, service.status != .requiresApproval { try service.register(); HostLog.write("Login item: registered") }
            if !wantsLoginItem, service.status == .enabled || service.status == .requiresApproval { try service.unregister(); HostLog.write("Login item: removed") }
        } catch {
            HostLog.write("Login item: \(openAtLoginWanted ? "register" : "remove") failed: \(error.localizedDescription)")
        }
        openAtLogin = service.status == .enabled
        loginItemNeedsApproval = service.status == .requiresApproval
    }
    /// Listen as soon as the app opens. If Tailscale isn't up yet, try again every 10 s
    /// while the helper remains open. No display exists until an iPad pairs.
    private var autoListen = false
    private var autoListenTask: Task<Void, Never>?
    func listenAutomatically() {
        autoListen = true
        guard autoListenTask == nil else { return }
        status = "Starting…"
        autoListenTask = Task { [weak self] in
            while let self, self.autoListen, !Task.isCancelled {
                if !self.running, !self.changingDisplays, !self.testingDisplay { self.start() }
                do { try await Task.sleep(for: .seconds(10)) } catch { break }
            }
            self?.autoListenTask = nil
        }
    }
    private var emergencyWatch: DispatchSourceTimer?
    /// Hold ⌘⇧M on this Mac's keyboard for 3 s: the way back when the monitor is dark or the session is stuck.
    /// The display and gamma helpers watch the same keys on their own, so it works even if this process hangs.
    func startEmergencyWatch() {
        guard emergencyWatch == nil else { return }
        emergencyWatch = EmergencyChord.watch { [weak self] in MainActor.assumeIsolated { self?.emergencyStop() } }
        let keyboard = IOHIDCheckAccess(kIOHIDRequestTypeListenEvent) == kIOHIDAccessTypeGranted
        HostLog.write("Emergency stop ready: hold \(EmergencyChord.label) for 3 s on this Mac's keyboard (Accessibility \(AXIsProcessTrusted() ? "on" : "off"), Input Monitoring \(keyboard ? "on" : "off"))")
    }
    /// Monitor back first, synchronously; then disconnect the device, remove the display and stop listening, so
    /// the device can't reconnect until Start Sharing is clicked.
    func emergencyStop() {
        HostLog.write("Emergency stop: \(EmergencyChord.label) held for 3 s on this Mac; restoring the monitor, disconnecting, removing the display and stopping sharing")
        previewBlackoutCheck?.cancel()
        restoreMonitor()
        let message = "Stopped with \(EmergencyChord.label). Click Start Sharing to share again."
        status = message
        Task { await shutdown(); status = message; HostLog.write("Emergency stop: finished; sharing is off until Start Sharing") }
    }
    func shutdown() async {
        if let stopping { await stopping.value; return }
        let task = Task { await performShutdown() }
        stopping = task; await task.value; stopping = nil
    }
    private func performShutdown() async {
        // Monitor first: a later step that never returns must not leave the monitor dark.
        restoreMonitor()
        autoListen = false; autoListenTask?.cancel(); autoListenTask = nil
        takeoverTask?.cancel(); takeoverTask = nil
        changingDisplays = true; running = false; generation = UUID(); stopClipboard(); stopCursorUpdates(); dropBox.stop()
        let incomingFiles = self.incomingFiles; RemoteLink.queue.async { incomingFiles.abort() }
        performanceTask?.cancel(); performanceTask = nil
        let route = audioRoute; audioRoute = nil
        let pending = Array(pendingConnections.values) + Array(takeoverConnections.values); pendingConnections.removeAll(); takeoverConnections.removeAll()
        RemoteLink.queue.async { route?.close(); for connection in pending { connection.close() } }
        let ingress = self.ingress; self.ingress = nil
        RemoteLink.queue.async { ingress?.stop() }
        listener?.stateUpdateHandler = nil; listener?.cancel(); listener = nil
        localWatch?.cancel(); localWatch = nil
        localListener?.stateUpdateHandler = nil; localListener?.cancel(); localListener = nil; localRoute = LocalRoute()
        let link = self.link; self.link = nil; RemoteLink.queue.async { link?.close() }
        startup?.cancel(); await startup?.value; startup = nil
        session?.cancel(); await session?.value; session = nil
        textBridge.stop(); MouseBindings.shared.endSession(); input.release(); audioMute?.restore(); audioMute = nil
        let capture = self.capture; self.capture = nil; await capture?.stop()
        if sessionDisplay || releasingDisplay != nil { status = "Releasing display…" }
        await releaseSessionDisplay()
        // The link's own close handler skips this once we've stopped, so end the session here.
        displayWake.end(); connected = false
        // Quit can arrive during Test Display; end it so its display is removed before we exit.
        if let displayTest { displayTest.cancel(); await displayTest.value }
        changingDisplays = false; status = "Stopped\(blockedSuffix)"
    }
}

struct HostDisplay: Identifiable { let id: UInt32; let name: String }

enum HostRelease {
    /// User-facing release label; the bundle version stays numeric.
    static let label = "v0.1"
}

/// The pairing code is created once and then kept. The Keychain is the primary store; a private
/// copy in Application Support means a Keychain hiccup can never silently produce a new code.
enum HostPairingStore {
    private static var file: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return base.appendingPathComponent("Mac Mirroring Experiment Host", isDirectory: true).appendingPathComponent("pairing-code")
    }
    private static func readFile() -> String? {
        guard let text = try? String(contentsOf: file, encoding: .utf8) else { return nil }
        let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return value.count >= 16 ? value : nil
    }
    @discardableResult private static func writeFile(_ code: String) -> Bool {
        let directory = file.deletingLastPathComponent()
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            try Data(code.utf8).write(to: file, options: .atomic)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
            return true
        } catch { return false }
    }
    static func loadOrCreate() -> String? {
        let existing = PairingKeychain.read("host") ?? readFile()
        let code = existing ?? RemoteLink.newCode()
        // Keep both copies in step; succeed if either one holds the code.
        let keychain = PairingKeychain.save(code, account: "host")
        let backup = writeFile(code)
        return keychain || backup ? code : nil
    }
    /// True only when neither copy of the code can be read back.
    static func forget() -> Bool {
        PairingKeychain.forget("host"); try? FileManager.default.removeItem(at: file)
        return PairingKeychain.read("host") == nil && !FileManager.default.fileExists(atPath: file.path)
    }
}

/// A plain-text connection log, so a failed connection always leaves a reason behind.
/// Lives at ~/Library/Logs/Mac Mirroring/connection.log. It never contains the pairing code.
enum HostLog {
    private static let queue = DispatchQueue(label: "MacMirroring.log")
    static let url: URL = {
        let directory = FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Logs/Mac Mirroring Experiment Host", isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory.appendingPathComponent("connection.log")
    }()
    static func write(_ message: String) {
        queue.async {
            let formatter = ISO8601DateFormatter()
            formatter.timeZone = .current
            formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            let line = "\(formatter.string(from: Date())) \(message)\n"
            let manager = FileManager.default
            if let size = (try? manager.attributesOfItem(atPath: url.path))?[.size] as? Int, size > 512_000 {
                let old = url.deletingLastPathComponent().appendingPathComponent("connection.previous.log")
                try? manager.removeItem(at: old); try? manager.moveItem(at: url, to: old)
            }
            if !manager.fileExists(atPath: url.path) { manager.createFile(atPath: url.path, contents: nil) }
            guard let handle = try? FileHandle(forWritingTo: url) else { return }
            defer { try? handle.close() }
            _ = try? handle.seekToEnd(); try? handle.write(contentsOf: Data(line.utf8))
        }
    }
    static func reveal() { NSWorkspace.shared.activateFileViewerSelecting([url]) }
}

// Button numbers are learned from app-delivered events, never inferred from hardware labels.
@MainActor final class MouseBindings: ObservableObject {
    static let shared = MouseBindings()
    static let actions = ["Native button", "Mission Control", "Show Desktop", "Screenshot window"]
    @Published var learning: Int?
    @Published var status = "No button observed yet" { didSet { HostLog.write("Mouse action: \(status)") } }
    @Published var codes: [Int] { didSet { UserDefaults.standard.set(codes, forKey: "mouseBindingCodes") } }
    @Published var actions: [String] { didSet { UserDefaults.standard.set(actions, forKey: "mouseBindingActions") } }
    private var swallowed = Set<Int>()
    private var screenshotProcess: Process?
    private var actionNotice: NSPanel?
    private var noticeDismissal: DispatchWorkItem?
    init() {
        let saved = UserDefaults.standard.array(forKey: "mouseBindingCodes") as? [Int]
        codes = saved?.count == 3 ? saved! : [6, 4, 5]
        let savedActions = UserDefaults.standard.stringArray(forKey: "mouseBindingActions")
        actions = savedActions?.count == 3 ? savedActions! : ["Mission Control", "Show Desktop", "Screenshot window"]
    }
    func receive(_ input: RemoteInput) -> Bool {
        guard input.kind == "button" else { return false }
        if !input.down { return swallowed.remove(input.code) != nil }
        status = "Observed button \(input.code)"
        if let slot = learning {
            guard input.code >= 4 else { status += " — use an auxiliary button"; return false }
            for index in codes.indices where codes[index] == input.code { codes[index] = 0 }
            codes[slot] = input.code; learning = nil; swallowed.insert(input.code); return true
        }
        guard let slot = codes.firstIndex(of: input.code), actions[slot] != "Native button" else { return false }
        guard swallowed.insert(input.code).inserted else { return true }
        status = "Button \(input.code) → \(actions[slot])"
        switch actions[slot] {
        case "Mission Control":
            NSWorkspace.shared.openApplication(at: URL(fileURLWithPath: "/System/Applications/Mission Control.app"), configuration: NSWorkspace.OpenConfiguration()) { _, error in
                Task { @MainActor in self.status = error.map { "Mission Control failed: \($0.localizedDescription)" } ?? "Opened Mission Control" }
            }
        case "Show Desktop": toggleDesktop()
        case "Screenshot window": screenshot()
        default: break
        }
        return true
    }
    func resetHeld() { swallowed.removeAll(); learning = nil }
    func endSession() {
        resetHeld()
        if let process = screenshotProcess, process.isRunning { process.terminate() }
        screenshotProcess = nil
        noticeDismissal?.cancel(); actionNotice?.orderOut(nil); actionNotice = nil
    }
    private func toggleDesktop() {
        guard AXIsProcessTrusted() else {
            status = "Enable Accessibility for the native Show Desktop shortcut"
            showNotice(status); return
        }
        // Apple's documented Fn–F11 shortcut. Plain F11 did not work on this Mac.
        for down in [true, false] {
            let event = CGEvent(keyboardEventSource: nil, virtualKey: 103, keyDown: down)
            event?.flags = .maskSecondaryFn
            event?.post(tap: .cghidEventTap)
        }
        status = "Sent native Show Desktop shortcut (Fn–F11)"
    }
    private func showNotice(_ text: String) {
        noticeDismissal?.cancel(); actionNotice?.orderOut(nil)
        guard let screen = NSScreen.screens.first(where: { $0.frame.origin == .zero }) ?? NSScreen.main else { return }
        let frame = NSRect(x: screen.visibleFrame.maxX - 400, y: screen.visibleFrame.maxY - 70, width: 380, height: 52)
        let panel = NSPanel(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.level = .floating; panel.isOpaque = false; panel.backgroundColor = .clear
        panel.ignoresMouseEvents = true; panel.hasShadow = true
        panel.contentView = NSHostingView(rootView: Text(text).font(.callout).padding(12)
            .frame(maxWidth: .infinity, maxHeight: .infinity).background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12)))
        panel.orderFrontRegardless(); actionNotice = panel
        let task = DispatchWorkItem { [weak self] in self?.actionNotice?.orderOut(nil); self?.actionNotice = nil }
        noticeDismissal = task; DispatchQueue.main.asyncAfter(deadline: .now() + 3, execute: task)
    }
    private func screenshot() {
        guard screenshotProcess == nil else { status = "Window screenshot selection already active"; return }
        let directory = FileManager.default.urls(for: .desktopDirectory, in: .userDomainMask)[0]
        let date = DateFormatter(); date.dateFormat = "yyyy-MM-dd 'at' HH.mm.ss"
        let url = directory.appendingPathComponent("Screenshot \(date.string(from: Date()))-\(UUID().uuidString.prefix(6)).png")
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
        // Apple's own interactive window picker: blue window highlight, click to
        // save, Escape to cancel. Explicit output keeps this action on Desktop.
        process.arguments = ["-i", "-W", url.path]
        process.standardOutput = FileHandle.nullDevice; process.standardError = FileHandle.nullDevice
        process.terminationHandler = { [weak self] completed in
            let result = completed.terminationStatus
            Task { @MainActor in
                guard let self, self.screenshotProcess === completed else { return }
                self.screenshotProcess = nil
                if FileManager.default.fileExists(atPath: url.path) {
                    self.status = "Screenshot saved to Desktop"; self.showNotice(self.status)
                } else {
                    self.status = result == 0 || result == 1 ? "Window screenshot cancelled or unavailable" : "Window screenshot exited: \(result)"
                }
            }
        }
        do {
            screenshotProcess = process; try process.run()
            status = "Native window screenshot: click a highlighted window; Escape cancels"
        } catch {
            screenshotProcess = nil; status = "Could not start Screenshot: \(error.localizedDescription)"; showNotice(status)
        }
    }

}

private struct MouseBindingsView: View {
    @ObservedObject private var bindings = MouseBindings.shared
    private let labels = ["Thumb rest", "Upper side", "Lower side"]
    var body: some View {
        Section("Remote mouse buttons") {
            ForEach(0..<3, id: \.self) { index in
                VStack(alignment: .leading) {
                    HStack {
                        Text("\(labels[index]) · button \(bindings.codes[index])")
                        Spacer()
                        Button(bindings.learning == index ? "Cancel" : "Identify") {
                            bindings.learning = bindings.learning == index ? nil : index
                        }
                    }
                    Picker("Action", selection: $bindings.actions[index]) {
                        ForEach(MouseBindings.actions, id: \.self) { Text($0) }
                    }
                }
            }
            Text(bindings.status).font(.caption)
            Text("Choose Identify, then press the button while using the remote desktop.")
                .font(.caption).foregroundStyle(.secondary)
        }
    }
}

/// The Tailscale listener binds only to the current Tailscale IPv4. The optional local-network listener binds only
/// to one private Wi-Fi or Ethernet address. Nothing listens on a wildcard or public address.
private enum ExperimentNetwork {
    /// This Mac's private IPv4 on Wi-Fi or Ethernet, if it has one.
    static var lanIPv4: String? {
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0, let first = list else { return nil }
        defer { freeifaddrs(list) }
        var current: UnsafeMutablePointer<ifaddrs>? = first
        while let entry = current {
            defer { current = entry.pointee.ifa_next }
            guard let address = entry.pointee.ifa_addr, address.pointee.sa_family == AF_INET,
                  (entry.pointee.ifa_flags & UInt32(IFF_UP)) != 0, (entry.pointee.ifa_flags & UInt32(IFF_LOOPBACK)) == 0 else { continue }
            let name = String(cString: entry.pointee.ifa_name)
            guard name.hasPrefix("en") else { continue }
            var buffer = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            guard getnameinfo(address, socklen_t(address.pointee.sa_len), &buffer, socklen_t(buffer.count), nil, 0, NI_NUMERICHOST) == 0 else { continue }
            let ip = String(cString: buffer)
            if MacPairingQR.isPrivateIPv4(ip) { return ip }
        }
        return nil
    }
    /// The Mac's Bonjour name, such as `studio.local`, when it is a plain valid name.
    static var localHostName: String? {
        let name = ProcessInfo.processInfo.hostName.lowercased()
        return MacPairingQR.isLocalName(name) ? name : nil
    }
    static var tailnetIPv4: String? {
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0, let first = list else { return nil }
        defer { freeifaddrs(list) }
        var current: UnsafeMutablePointer<ifaddrs>? = first
        while let entry = current {
            defer { current = entry.pointee.ifa_next }
            guard let address = entry.pointee.ifa_addr, address.pointee.sa_family == AF_INET else { continue }
            let name = String(cString: entry.pointee.ifa_name)
            guard name.hasPrefix("utun") || name.hasPrefix("tailscale") else { continue }
            var buffer = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            guard getnameinfo(address, socklen_t(address.pointee.sa_len), &buffer, socklen_t(buffer.count), nil, 0, NI_NUMERICHOST) == 0 else { continue }
            let ip = String(cString: buffer), octets = ip.split(separator: ".").compactMap { Int($0) }
            if octets.count == 4, octets[0] == 100, (64...127).contains(octets[1]) { return ip }
        }
        return nil
    }
}


/// Separate battery icon uses AppKit, avoiding a second dynamic SwiftUI Scene.
@MainActor private final class IPadBatteryStatusItem: NSObject {
    private var item: NSStatusItem?
    private var appearanceObservation: NSKeyValueObservation?
    private var displayedPercent: Int?
    private let unpin: () -> Void
    init(unpin: @escaping () -> Void) { self.unpin = unpin }
    func update(pinned: Bool, percent: Int?, description: String) {
        guard pinned else {
            if let item { NSStatusBar.system.removeStatusItem(item) }
            appearanceObservation = nil; item = nil; return
        }
        if item == nil {
            let status = NSStatusBar.system.statusItem(withLength: 44)
            status.autosaveName = "MacMirroringIPadBattery"
            item = status
            appearanceObservation = status.button?.observe(\.effectiveAppearance, options: [.new]) { [weak self] _, _ in
                Task { @MainActor in
                    guard let self else { return }
                    self.item?.button?.image = Self.icon(percent: self.displayedPercent)
                }
            }
            HostLog.write("iPad battery menu item created")
        }
        displayedPercent = percent
        item?.isVisible = true
        item?.length = 44
        item?.button?.title = ""
        item?.button?.image = Self.icon(percent: percent)
        item?.button?.imagePosition = .imageOnly
        item?.button?.toolTip = description
        item?.button?.setAccessibilityLabel(description)
        let menu = NSMenu()
        let status = NSMenuItem(title: description, action: nil, keyEquivalent: "")
        status.isEnabled = false; menu.addItem(status); menu.addItem(.separator())
        let action = NSMenuItem(title: "Unpin iPad Battery", action: #selector(removePin), keyEquivalent: "")
        action.target = self; menu.addItem(action); item?.menu = menu
    }
    static func icon(percent: Int?) -> NSImage {
        let size = NSSize(width: 40, height: 20)
        let image = NSImage(size: size, flipped: false) { _ in
            let foreground = NSColor.labelColor
            let dark = NSAppearance.currentDrawing().bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            // A subtle track replaces the heavy SF Symbol outline.
            let track = NSRect(x: 2, y: 3, width: 34, height: 14)
            foreground.withAlphaComponent(0.10).setFill()
            NSBezierPath(roundedRect: track, xRadius: 4, yRadius: 4).fill()
            foreground.withAlphaComponent(0.35).setFill()
            NSBezierPath(roundedRect: NSRect(x: 37, y: 7, width: 2, height: 6), xRadius: 1, yRadius: 1).fill()
            if let percent {
                let interior = NSRect(x: 2, y: 3, width: 34, height: 14)
                let fill = NSRect(x: interior.minX, y: interior.minY,
                                  width: interior.width * CGFloat(min(100, max(0, percent))) / 100, height: interior.height)
                let color: NSColor = percent <= 20 ? .systemRed : .systemGreen
                color.withAlphaComponent(dark ? 0.55 : 0.3).setFill()
                NSBezierPath(roundedRect: fill, xRadius: min(2, fill.width / 2), yRadius: 3).fill()
            }
            let text = percent.map { "\($0)%" } ?? "—"
            let font = NSFont.monospacedDigitSystemFont(ofSize: 9, weight: .bold)
            let ink: NSColor = percent == nil ? .secondaryLabelColor : foreground
            let attributes: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: ink]
            let string = NSAttributedString(string: text, attributes: attributes)
            let measured = string.size()
            string.draw(at: NSPoint(x: 18.5 - measured.width / 2, y: 10 - measured.height / 2))
            return true
        }
        image.isTemplate = false
        image.accessibilityDescription = "iPad battery " + (percent.map { "\($0) percent" } ?? "unavailable")
        return image
    }
    @objc private func removePin() { unpin() }
}

/// Wakes the Mac's displays for one authenticated session and keeps them from idling
/// to sleep until it ends. Without this, a session that starts after display sleep
/// captures a sleeping display and the iPad shows black. Power assertions only:
/// they end with the session or the process, and nothing persists.
@MainActor final class SessionDisplayWake {
    private var activity: IOPMAssertionID = 0
    private var keepAwake: IOPMAssertionID = 0

    func begin() async {
        end()
        let reason = "Mac Mirroring remote session" as CFString
        let woke = IOPMAssertionDeclareUserActivity(reason, kIOPMUserActiveLocal, &activity)
        let kept = IOPMAssertionCreateWithName("PreventUserIdleDisplaySleep" as CFString,
                                               IOPMAssertionLevel(kIOPMAssertionLevelOn), reason, &keepAwake)
        let wasAsleep = CGDisplayIsAsleep(CGMainDisplayID()) != 0
        var asleep = wasAsleep
        let deadline = ContinuousClock.now + .seconds(3)
        while asleep && ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(50))
            asleep = CGDisplayIsAsleep(CGMainDisplayID()) != 0
        }
        HostLog.write("Display wake: user activity \(woke), keep awake \(kept), was asleep \(wasAsleep), awake now \(!asleep)")
    }

    func end() {
        if activity != 0 { IOPMAssertionRelease(activity); activity = 0 }
        if keepAwake != 0 { IOPMAssertionRelease(keepAwake); keepAwake = 0 }
    }
}
