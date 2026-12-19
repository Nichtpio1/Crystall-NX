//
//  CrystallNX.swift
//  Crystall NX
//
//  Crystall NX inside Crystall (2026-12-18): Crystall's build turns this app's executable into
//  CrystallNXEngine.dylib (scripts/nx_engine.sh in Crystall), loads it and finds CrystallNXEntry through the
//  Objective-C runtime. MeloNX's own interface is not used there: Crystall shows one screen per game with the
//  setup (keys, firmware, the game, its update and DLC), the settings that matter for these games, and Play.
//

import SwiftUI
import GameController
import SDL3
import UniformTypeIdentifiers

@objc(CrystallNXEntry) public final class CrystallNXEntry: NSObject {
    /// True once Crystall has opened the engine: the emulator's files then live in Documents/Switch.
    nonisolated(unsafe) static var insideCrystall = false
    @MainActor private static var started = false

    /// The screen has its own way back to Crystall, so Crystall leaves its button out.
    @objc public static var hasOwnBackButton: Bool { true }

    /// Crystall calls this once per opening, with its game id (minecraft-dungeons, minecraft-legends,
    /// minecraft-dungeons-2).
    @MainActor @objc public static func makeViewController(_ game: String?) -> UIViewController {
        if !started {
            started = true
            startUp()
        }
        let screen = CrystallNXViewController(gameID: game)
        screen.modalPresentationStyle = .fullScreen
        return screen
    }

    /// What MeloNX's app delegate and scene delegate do at start-up, minus what would change Crystall itself
    /// (its theme, its crash handler).
    @MainActor private static func startUp() {
        insideCrystall = true
        setenv("CRYSTALLNX_DATA", URL.nxDataDirectory.path, 1)
        // Crystall NX's frameworks are in Crystall.app/NXFrameworks, not in Crystall's own Frameworks folder where
        // iOS looks for a library asked for by name (BreakpointJIT for JIT memory, MoltenVK for graphics)
        setenv("CRYSTALLNX_FRAMEWORKS", Bundle.main.bundleURL.appendingPathComponent("NXFrameworks").path, 1)
        installCrashRecorder()
        crystallStep("5a starting SDL")
        SDL_SetMainReady()
        SDL_SetiOSEventPump(true)
        SDL_Init(SDL_INIT_EVENTS)
        // (the crash recorder also steps over JIT requests no debugger answers, like JIT26BreakpointHandler)
        initEnvironmentVariables()
        crystallStep("5b starting the emulator core")
        Ryujinx.initialize()
        crystallStep("5c core started")
        UIDevice.current.beginGeneratingDeviceOrientationNotifications()
        configureAudioSession()

        let center = NotificationCenter.default
        center.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { _ in
            let controller = RyujinxController.shared
            if controller.isRunning.isRunning() {
                if !controller.wasManuallyPaused { controller.isPaused = false }
            } else {
                _ = controller.attemptToMapDualMapping()
            }
        }
        center.addObserver(forName: UIApplication.willResignActiveNotification, object: nil, queue: .main) { _ in
            pauseIfRunning()
        }
        center.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { _ in
            RyujinxController.shared.flushPendingSettingsSaves()
            pauseIfRunning()
        }
        center.addObserver(forName: UIApplication.didReceiveMemoryWarningNotification, object: nil, queue: .main) { _ in
            report_memory_pressure(0)
        }
    }

    @MainActor private static func pauseIfRunning() {
        let controller = RyujinxController.shared
        if controller.isRunning.isRunning(), !controller.wasManuallyPaused {
            controller.isPaused = true
        }
    }
}

/// Writes how far Crystall NX got to Documents/Switch/.crystallnx-step (Crystall writes steps 1-6 there): if
/// Crystall closes on the way, its next Play names the step. A crash writes where it happened instead.
nonisolated(unsafe) private var crystallStepPath: String?

nonisolated func crystallStep(_ step: String) {
    guard let path = crystallStepPath else { return }
    let fd = open(path, O_WRONLY | O_CREAT | O_TRUNC, 0o644)
    guard fd >= 0 else { return }
    _ = step.withCString { write(fd, $0, strlen($0)) }
    fsync(fd)
    close(fd)
}

// MARK: - Crash recorder: which library and function Crystall NX crashed in

nonisolated(unsafe) private let crystallPrevious = UnsafeMutablePointer<sigaction>.allocate(capacity: 32)
nonisolated(unsafe) private var crystallException: String?
nonisolated(unsafe) private var crystallRecorded = false

nonisolated private func crystallSignalName(_ sig: Int32) -> String {
    switch sig {
    case SIGSEGV: return "SIGSEGV"
    case SIGBUS: return "SIGBUS"
    case SIGILL: return "SIGILL"
    case SIGFPE: return "SIGFPE"
    case SIGABRT: return "SIGABRT"
    case SIGTRAP: return "SIGTRAP"
    default: return "signal \(sig)"
    }
}

nonisolated private func crystallWhere(_ address: UInt) -> String {
    var info = Dl_info()
    guard address != 0, dladdr(UnsafeRawPointer(bitPattern: address), &info) != 0 else {
        return "0x" + String(address, radix: 16)
    }
    let image = info.dli_fname.map { (String(cString: $0) as NSString).lastPathComponent } ?? "?"
    if let symbol = info.dli_sname {
        let name = String(cString: symbol)
        let offset = address &- UInt(bitPattern: info.dli_saddr)
        return "\(image) \(name.prefix(90))+\(offset)"
    }
    return "\(image)+0x" + String(address &- UInt(bitPattern: info.dli_fbase), radix: 16)
}

nonisolated private func crystallCrashHandler(sig: Int32, info: UnsafeMutablePointer<siginfo_t>?, context: UnsafeMutableRawPointer?) {
    if let context {
        let uc = context.assumingMemoryBound(to: ucontext_t.self)
        let state = uc.pointee.uc_mcontext.pointee.__ss
        let pc = UInt(state.__pc)
        // A JIT request (brk 0xf00d / 0x69) with no debugger to answer it: step over it with x0 = 0, as MeloNX's
        // JIT26BreakpointHandler does. Any other brk (a Swift runtime trap) is a crash.
        if sig == SIGTRAP, let instruction = UnsafePointer<UInt32>(bitPattern: pc)?.pointee,
           instruction & 0xffe0_001f == 0xd420_0000 {
            let immediate = (instruction >> 5) & 0xffff
            if immediate == 0xf00d || immediate == 0x69 {
                uc.pointee.uc_mcontext.pointee.__ss.__pc += 4
                uc.pointee.uc_mcontext.pointee.__ss.__x.0 = 0
                return
            }
        }
        if !crystallRecorded {
            crystallRecorded = true
            var text = "crash: \(crystallSignalName(sig))"
            if let crystallException { text += " (\(crystallException.prefix(200)))" }
            if (sig == SIGSEGV || sig == SIGBUS), let info {
                text += " address 0x" + String(UInt(bitPattern: info.pointee.si_addr), radix: 16)
            }
            text += " in \(crystallWhere(pc)) | called from \(crystallWhere(UInt(state.__lr)))"
            var fp = UInt(state.__fp)
            var frames = 0
            while frames < 6, fp != 0, fp % 8 == 0, let frame = UnsafePointer<UInt>(bitPattern: fp) {
                let returnAddress = frame[1]
                if returnAddress == 0 { break }
                text += " | \(crystallWhere(returnAddress))"
                let next = frame[0]
                if next <= fp { break }
                fp = next
                frames += 1
            }
            crystallStep(text)
        }
    }
    // The handler before this one (or the default, which ends the app) takes it from here
    let previous = crystallPrevious[Int(sig)]
    if previous.sa_flags & SA_SIGINFO != 0, let handler = previous.__sigaction_u.__sa_sigaction {
        handler(sig, info, context)
        return
    }
    let raw = unsafeBitCast(previous.__sigaction_u.__sa_handler, to: Int.self)
    if raw > 1, let handler = previous.__sigaction_u.__sa_handler {
        handler(sig)
        return
    }
    signal(sig, SIG_DFL)
}

/// Installed before the emulator core starts: .NET and Ryujinx put their own handlers on top and hand on what
/// is not theirs.
@MainActor private func installCrashRecorder() {
    crystallStepPath = URL.nxDataDirectory.appendingPathComponent(".crystallnx-step").path
    for sig in [SIGSEGV, SIGBUS, SIGILL, SIGFPE, SIGABRT, SIGTRAP] {
        var action = sigaction()
        action.sa_flags = SA_SIGINFO
        action.__sigaction_u.__sa_sigaction = crystallCrashHandler
        sigaction(sig, &action, crystallPrevious.advanced(by: Int(sig)))
    }
    NSSetUncaughtExceptionHandler { exception in
        crystallException = "\(exception.name.rawValue): \(exception.reason ?? "")"
    }
}

// MARK: - The view controller Crystall presents

final class CrystallNXViewController: GCEventViewController {
    private let host: UIHostingController<AnyView>

    init(gameID: String?) {
        let close = CloseBox()
        host = UIHostingController(rootView: AnyView(
            CrystallNXRoot(gameID: gameID, close: { close.run?() })
                .environmentObject(RyujinxController.shared)
                .environmentObject(ThemeManager.shared)
                .withAppTheme()
                .preferredColorScheme(.dark)
        ))
        super.init(nibName: nil, bundle: nil)
        close.run = { [weak self] in
            guard let self else { return }
            // Crystall presents a container that holds this screen: close that
            let shown = self.parent ?? self
            shown.presentingViewController?.dismiss(animated: true)
        }
    }

    @MainActor required dynamic init?(coder: NSCoder) { fatalError("Use init(gameID:)") }

    override var childForStatusBarStyle: UIViewController? { host }
    override var childForStatusBarHidden: UIViewController? { host }
    override var childForHomeIndicatorAutoHidden: UIViewController? { host }
    override var childViewControllerForPointerLock: UIViewController? { host }
    override var supportedInterfaceOrientations: UIInterfaceOrientationMask { AppDelegate.orientationLock }

    override func viewDidLoad() {
        super.viewDidLoad()
        controllerUserInteractionEnabled = false
        view.backgroundColor = .black
        addChild(host)
        host.view.frame = view.bounds
        host.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        host.view.backgroundColor = .clear
        view.addSubview(host.view)
        host.didMove(toParent: self)
    }
}

private final class CloseBox { var run: (() -> Void)? }

// MARK: - The games

struct CrystallNXGame {
    let crystallID: String
    let title: String
    /// The Switch title id, as Ryujinx's GameInfo gives it (lower case hex)
    let titleID: String

    static let all: [CrystallNXGame] = [
        .init(crystallID: "minecraft-dungeons", title: "Minecraft Dungeons", titleID: "01006c100ec08000"),
        .init(crystallID: "minecraft-legends", title: "Minecraft Legends", titleID: "01007c6012cc8000"),
        .init(crystallID: "minecraft-dungeons-2", title: "Minecraft Dungeons II", titleID: "0100a7c01b792000"),
    ]

    static func forCrystall(_ id: String?) -> CrystallNXGame {
        all.first { $0.crystallID == id } ?? all[0]
    }

    func installed(in games: [GameInfo]) -> GameInfo? {
        games.first { $0.titleId.lowercased() == titleID }
    }
}

// MARK: - Root: the Switch screen, or the game while it runs

private struct CrystallNXRoot: View {
    let gameID: String?
    let close: () -> Void
    @EnvironmentObject var ryujinxController: RyujinxController

    var body: some View {
        switch ryujinxController.isRunning {
        case .stopped:
            CrystallSwitchScreen(game: .forCrystall(gameID), close: close)
        case .crashed(result: let result):
            CrystallSwitchScreen(game: .forCrystall(gameID), close: close)
                .alert(isPresented: .constant(ryujinxController.isRunning.hasCrashed())) {
                    Alert(title: Text("The game stopped"),
                          message: Text(result == "Code: -2"
                            ? "Crystall ran out of memory address space while loading the game. In Crystall, open Settings > More RAM and run it again: it now also turns on Extended Virtual Addressing. Then refresh Crystall in SideStore and play again."
                            : "Crystall NX stopped with \(result)."),
                          dismissButton: .cancel(Text("OK")) { ryujinxController.isRunning = .stopped })
                }
        case .started(game: let game, state: let state):
            switch state {
            case .none:
                EmulationView(game: game)
            case .noJIT:
                NoJITView(game: game)
            case .entitlement, .extendedEntitlement:
                CrystallSwitchScreen(game: .forCrystall(gameID), close: close)
                    .alert(isPresented: .constant(true)) {
                        Alert(title: Text("Not enough memory"),
                              message: Text(state == .entitlement
                                ? "Switch games need Crystall to be signed with the Increased Memory Limit entitlement."
                                : "This device needs the Extended Virtual Addressing entitlement for Switch games, and Crystall is not signed with it."),
                              dismissButton: .cancel(Text("OK")) { ryujinxController.isRunning = .stopped })
                    }
            case .usersList:
                EmptyView()
            }
        }
    }
}

// MARK: - Look

private enum NXLook {
    static let accent = Color(red: 0x8b / 255.0, green: 0x46 / 255.0, blue: 0xc8 / 255.0)
    static let good = Color(red: 0x5d / 255.0, green: 0xca / 255.0, blue: 0xa5 / 255.0)
    static let card = Color.white.opacity(0.07)
    static let line = Color.white.opacity(0.08)
}

private struct NXCard<Content: View>: View {
    let title: String
    @ViewBuilder var content: Content
    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(title).font(.headline)
            content
        }
        .padding(18)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(NXLook.card, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 20, style: .continuous).stroke(NXLook.line))
    }
}

/// One line of the setup list: what it is, where it stands, and its button
private struct NXSetupRow: View {
    let symbol: String
    let title: String
    let detail: String
    let done: Bool
    var busy = false
    let button: String
    let action: () -> Void

    var body: some View {
        HStack(spacing: 14) {
            Image(systemName: done ? "checkmark.circle.fill" : symbol)
                .font(.title2)
                .foregroundColor(done ? NXLook.good : NXLook.accent)
                .frame(width: 30)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.body.weight(.semibold))
                Text(detail).font(.footnote).foregroundColor(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 8)
            if busy {
                ProgressView()
            } else {
                Button(button, action: action)
                    .buttonStyle(.bordered)
                    .tint(done ? .secondary : NXLook.accent)
            }
        }
    }
}

// MARK: - The Switch screen for one game

private struct CrystallSwitchScreen: View {
    let game: CrystallNXGame
    let close: () -> Void
    @EnvironmentObject var ryujinxController: RyujinxController
    @ObservedObject private var controllerManager = ControllerManager.shared

    @State private var prodKeys = false
    @State private var titleKeys = false
    @State private var sheet: NXSheet?
    @State private var message: NXMessage?

    private static var preparedOnce = false

    private var installed: GameInfo? { game.installed(in: ryujinxController.games) }
    private var firmwareReady: Bool { ryujinxController.firmwareInstalled }
    private var ready: Bool { prodKeys && firmwareReady && installed != nil }

    var body: some View {
        ZStack(alignment: .top) {
            LinearGradient(colors: [NXLook.accent.opacity(0.35), .black], startPoint: .top, endPoint: .center)
                .ignoresSafeArea()
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    header
                    playButton
                    setupCard
                    CrystallNXSettingsCard(openAll: { sheet = .allSettings })
                    footer
                }
                .padding(.horizontal, 20)
                .padding(.top, 8)
                .padding(.bottom, 28)
                .frame(maxWidth: 760)
                .frame(maxWidth: .infinity)
            }
        }
        .sheet(item: $sheet) { which in
            // These bring their own navigation (and Update/DLC their own way out)
            Group {
                switch which {
                case .update: UpdateManagerSheet(game: installed)
                case .dlc: DLCManagerSheet(game: installed)
                case .allSettings:
                    SettingsView()
                        .safeAreaInset(edge: .top) {
                            HStack {
                                Spacer()
                                Button("Done") { sheet = nil }.font(.body.weight(.semibold)).padding(.horizontal, 20)
                            }
                            .padding(.vertical, 8)
                        }
                }
            }
            .environmentObject(ryujinxController)
            .environmentObject(ThemeManager.shared)
            .withAppTheme()
            .preferredColorScheme(.dark)
        }
        .alert(item: $message) { m in
            Alert(title: Text(m.title), message: Text(m.text), dismissButton: .cancel(Text("OK")))
        }
        .task { prepare() }
    }

    // MARK: Parts

    private var header: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Button(action: close) {
                    Image(systemName: "xmark")
                        .font(.body.weight(.bold))
                        .frame(width: 40, height: 40)
                        .background(Color.white.opacity(0.12), in: Circle())
                }
                .foregroundColor(.white)
                .accessibilityLabel("Back to Crystall")
                Spacer()
                Label("Switch", systemImage: "gamecontroller.fill")
                    .font(.subheadline.weight(.semibold))
                    .padding(.horizontal, 12).padding(.vertical, 7)
                    .background(NXLook.accent.opacity(0.35), in: Capsule())
            }
            HStack(spacing: 16) {
                Group {
                    if let icon = installed?.icon {
                        Image(uiImage: icon).resizable().scaledToFill()
                    } else {
                        ZStack {
                            NXLook.card
                            Image(systemName: "gamecontroller").font(.largeTitle).foregroundColor(NXLook.accent)
                        }
                    }
                }
                .frame(width: 84, height: 84)
                .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
                VStack(alignment: .leading, spacing: 4) {
                    Text(game.title.uppercased()).font(.title2.weight(.heavy))
                    Text("Your own Switch copy, played inside Crystall.")
                        .font(.subheadline).foregroundColor(.secondary)
                    Text(statusLine).font(.footnote.weight(.medium)).foregroundColor(ready ? NXLook.good : .secondary)
                }
            }
        }
    }

    private var statusLine: String {
        guard ready, let installed else { return "Add your keys, firmware and the game below." }
        return "Ready · \(installed.titleName) \(installed.version) · firmware \(ryujinxController.firmwareVersion)"
    }

    private var playButton: some View {
        Button {
            guard let installed else { return }
            ryujinxController.startGame(installed)
        } label: {
            Label(ready ? "Play" : "Set up first", systemImage: ready ? "play.fill" : "lock.fill")
                .font(.title3.weight(.bold))
                .frame(maxWidth: .infinity, minHeight: 56)
        }
        .buttonStyle(.borderedProminent)
        .tint(NXLook.accent)
        .disabled(!ready)
    }

    private var setupCard: some View {
        NXCard(title: "Setup") {
            NXSetupRow(symbol: "key.fill", title: "Keys",
                       detail: prodKeys ? (titleKeys ? "prod.keys and title.keys added" : "prod.keys added")
                                        : "prod.keys (and title.keys) from your Switch",
                       done: prodKeys, button: prodKeys ? "Replace" : "Add", action: importKeys)
            Divider()
            NXSetupRow(symbol: "cpu", title: "Firmware",
                       detail: firmwareDetail, done: firmwareReady,
                       busy: ryujinxController.firmwareInstallState.isInstalling,
                       button: firmwareReady ? "Replace" : "Add", action: importFirmware)
            Divider()
            NXSetupRow(symbol: "square.stack.3d.up.fill", title: "Game",
                       detail: installed.map { "\($0.titleName) \($0.version)" } ?? "\(game.title) from your Switch (.nsp or .xci)",
                       done: installed != nil, button: installed != nil ? "Add again" : "Add", action: importGame)
            Divider()
            HStack(spacing: 14) {
                Image(systemName: "arrow.down.circle.fill").font(.title2).foregroundColor(NXLook.accent).frame(width: 30)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Update and DLC").font(.body.weight(.semibold))
                    Text(installed == nil ? "Add the game first" : "Optional, from your Switch")
                        .font(.footnote).foregroundColor(.secondary)
                }
                Spacer(minLength: 8)
                Button("Update") { sheet = .update }.buttonStyle(.bordered).tint(NXLook.accent).disabled(installed == nil)
                Button("DLC") { sheet = .dlc }.buttonStyle(.bordered).tint(NXLook.accent).disabled(installed == nil)
            }
            Text("Everything comes from your own Switch and stays on this device (Files › Crystall › Switch).")
                .font(.caption).foregroundColor(.secondary)
        }
    }

    private var firmwareDetail: String {
        switch ryujinxController.firmwareInstallState {
        case .installing: return "Installing…"
        case .failed(let why): return "Could not install: \(why)"
        default:
            return firmwareReady ? "Version \(ryujinxController.firmwareVersion)" : "Firmware from your Switch (.zip or folder)"
        }
    }

    private var footer: some View {
        VStack(alignment: .leading, spacing: 6) {
            if !controllerManager.hasVirtualController() {
                Label("A controller is connected: the touch controls stay hidden.", systemImage: "gamecontroller")
                    .font(.footnote).foregroundColor(.secondary)
            }
            Text("Crystall NX is based on MeloNX and Ryujinx (MIT). No games, keys or firmware come with Crystall.")
                .font(.caption2).foregroundColor(.secondary)
        }
    }

    // MARK: Actions

    private func prepare() {
        crystallStep("7 loading the settings")
        ryujinxController.loadConfig()
        crystallStep("8 setting up JIT memory")
        _ = ryujinxController.attemptToMapDualMapping()
        crystallStep("9 looking for the games")
        ryujinxController.loadGames()
        crystallStep("10 checking the keys")
        checkKeys()
        if !Self.preparedOnce {
            Self.preparedOnce = true
            crystallStep("11 setting up controllers")
            controllerManager.initAll()
            crystallStep("12 setting up the video")
            MetalViewRepresentable.createView()
            AlertHandlers.register()
        }
        crystallStep("ok")
    }

    private func checkKeys() {
        prodKeys = ryujinxController.verifyKeysFile(path: .keysFolderURL, keys: .prod)
        titleKeys = ryujinxController.verifyKeysFile(path: .keysFolderURL, keys: .title)
    }

    private func importKeys() {
        FileImporterManager.shared.importFiles(types: [.item], allowMultiple: true) { result in
            switch result {
            case .success(let urls):
                var problems: [String] = []
                let fileManager = FileManager.default
                try? fileManager.createDirectory(at: .keysFolderURL, withIntermediateDirectories: true)
                for url in urls {
                    let name = url.lastPathComponent
                    guard Keys.keyForFile(url) != nil else {
                        problems.append("\(name): only prod.keys and title.keys go here")
                        continue
                    }
                    guard ryujinxController.verifyKeysFile(path: url) else {
                        problems.append("\(name): not a keys file")
                        continue
                    }
                    let destination = URL.keysFolderURL.appendingPathComponent(name)
                    do {
                        if fileManager.fileExists(atPath: destination.path) { try fileManager.removeItem(at: destination) }
                        try fileManager.copyItem(at: url, to: destination)
                    } catch {
                        problems.append("\(name): \(error.localizedDescription)")
                    }
                }
                Ryujinx.reloadKeySet()
                checkKeys()
                ryujinxController.loadGames()
                if !problems.isEmpty {
                    message = NXMessage(title: "Keys", text: problems.joined(separator: "\n"))
                }
            case .failure(let error):
                message = NXMessage(title: "Keys", text: error.localizedDescription)
            }
        }
    }

    private func importFirmware() {
        guard !ryujinxController.firmwareInstallState.isInstalling else { return }
        FileImporterManager.shared.importFiles(types: [.folder, .zip, .xci], securityScoped: false) { result in
            ryujinxController.handleFirmwareImport(result: result)
        }
    }

    private func importGame() {
        FileImporterManager.shared.importFiles(types: [.nsp, .xci, .item]) { result in
            ryujinxController.handleAddingGame(result: result)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                if case .success(let urls) = result, !urls.isEmpty, installed == nil {
                    message = NXMessage(title: game.title,
                                        text: "That file was added, but it is not \(game.title). Check that it is the Switch version from your own Switch, and that your keys are added.")
                }
            }
        }
    }
}

private enum NXSheet: String, Identifiable {
    case update, dlc, allSettings
    var id: String { rawValue }
}

private struct NXMessage: Identifiable {
    let id = UUID()
    let title: String
    let text: String
}

// MARK: - Settings: the ones that matter for these games

private struct CrystallNXSettingsCard: View {
    let openAll: () -> Void
    @EnvironmentObject var ryujinxController: RyujinxController

    private var config: Binding<Options> {
        Binding(
            get: { ryujinxController.settings },
            set: {
                ryujinxController.settings = $0
                ryujinxController.scheduleConfigSave()
            }
        )
    }

    private static let scales: [Float] = [0.75, 1.0, 1.5, 2.0]

    private var docked: Binding<Bool> {
        Binding(get: { !config.wrappedValue.disableDockedMode }, set: { config.wrappedValue.disableDockedMode = !$0 })
    }

    private var metalFX: Binding<Bool> {
        Binding(get: { config.wrappedValue.scalingFilter == .metalFx },
                set: { config.wrappedValue.scalingFilter = $0 ? .metalFx : .bilinear })
    }

    private var unlocked: Binding<Bool> {
        Binding(get: { config.wrappedValue.vSyncMode == .unbounded },
                set: { config.wrappedValue.vSyncMode = $0 ? .unbounded : .switchMode })
    }

    private var resolutionText: String {
        let base: Float = config.wrappedValue.disableDockedMode ? 720 : 1080
        return "\(Int(base * config.wrappedValue.resScale))p"
    }

    var body: some View {
        NXCard(title: "Settings") {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text("Resolution")
                    Spacer()
                    Text(resolutionText).foregroundColor(.secondary)
                }
                Picker("Resolution", selection: config.resScale) {
                    ForEach(Self.scales, id: \.self) { scale in
                        Text(scale == 0.75 ? "0.75×" : String(format: "%g×", scale)).tag(scale)
                    }
                }
                .pickerStyle(.segmented)
                Text("Higher looks sharper but needs a faster device and more memory.")
                    .font(.caption).foregroundColor(.secondary)
            }
            Divider()
            Toggle("Docked mode (TV picture)", isOn: docked).tint(NXLook.accent)
            if config.wrappedValue.graphicsBackend == .vulkan {
                Toggle("Sharper picture (MetalFX)", isOn: metalFX).tint(NXLook.accent)
            }
            Toggle("Unlocked frame rate", isOn: unlocked).tint(NXLook.accent)
            Toggle("Extra memory (6 GB)", isOn: config.expandRAM).tint(NXLook.accent)
            Toggle("Skip file checks", isOn: config.disableFsIntegrityChecks).tint(NXLook.accent)
            VStack(alignment: .leading, spacing: 6) {
                Text("Volume")
                Slider(value: config.audioVolume, in: 0...1).tint(NXLook.accent)
            }
            Divider()
            Button(action: openAll) {
                Label("All settings (controls, graphics, system)", systemImage: "slider.horizontal.3")
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .foregroundColor(NXLook.accent)
        }
    }
}
