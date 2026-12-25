import SwiftUI
import Combine
import UniformTypeIdentifiers
import GameController
import AVFoundation
import Network
import Darwin

// One process-wide gate: scenes and desktop File Sharing own separate managers.
// Each native viewer owns a token, including while its external transport is
// retained after dismissal. Releasing one viewer cannot unpause another one.
@MainActor @objc(LRGraphicalActivity) final class GraphicalActivity: NSObject {
    @objc static let shared = GraphicalActivity()
    @Published private(set) var active = false
    private var sources = Set<UUID>()

    @objc(setActive:forSource:) func setActive(_ active: Bool, forSource source: UUID) {
        if active { sources.insert(source) } else { sources.remove(source) }
        let next = !sources.isEmpty
        if next != self.active { self.active = next }
    }
}


@MainActor final class EnvironmentManager: ObservableObject {
    @Published var environments: [LinuxEnvironment] = []
    @Published var storage: [UUID: Int64] = [:]
    @Published var error: String?
    // Environment create/import/remove/install in progress (also keeps the screen awake).
    @Published var busy = false { didSet { if busy != oldValue { busy ? LRRuntimeBridge.beginAwake("environment-operation") : LRRuntimeBridge.endAwake("environment-operation") } } }
    @Published var detected: [LinuxApplication] = []
    @Published var graphical: [LinuxApplication] = []
    @Published var discovering = false
    @Published var applicationIcons: [String: UIImage] = [:]
    @Published var logs: [String] = []
    private var lastStorageMeasurement = Date.distantPast
    private var measuringStorage = false
    private var storageMeasurement: Task<Void, Never>?
    private var storageGeneration = UUID()
    private var graphicalForeground = false
    private var graphicalActivityObserver: AnyCancellable?
    private var catalogWritable = true
    private var observers: [NSObjectProtocol] = []

    init() {
        do {
            let url = LRRuntimeBridge.catalogURL()
            if FileManager.default.fileExists(atPath: url.path) {
                environments = try EnvironmentCatalog.read(url).environments
            }
            for root in LRRuntimeBridge.rootNames() where !environments.contains(where: { $0.rootfsName == root }) {
                var recovered = LinuxEnvironment(name: root == "default" ? "Alpine Linux" : "Alpine Linux · \(root.prefix(8))", rootfsName: root)
                if let data = try? Data(contentsOf: LRRuntimeBridge.rootURL(root).appendingPathComponent("environment-install.json")),
                   let metadata = try? JSONSerialization.jsonObject(with: data) as? [String: String] {
                    recovered.distributionID = metadata["distributionID"]; recovered.distribution = metadata["distribution"] ?? recovered.distribution
                    recovered.name = recovered.distribution; recovered.rootfsVersion = metadata["version"] ?? recovered.rootfsVersion
                    recovered.packageManager = metadata["packageManager"]; recovered.defaultShell = metadata["defaultShell"]
                    recovered.installationState = "Imported"
                }
                environments.append(recovered)
            }
            if let index = environments.firstIndex(where: { $0.rootfsName == LRRuntimeBridge.activeRootName() }), LRRuntimeBridge.isRunning() {
                environments[index].lastBootedAt = Date()
            }
            storage = Dictionary(uniqueKeysWithValues: environments.compactMap { environment in
                environment.storageBytes.map { (environment.id, $0) }
            })
            try persist()
        } catch { catalogWritable = false; self.error = error.localizedDescription }
        observers.append(NotificationCenter.default.addObserver(forName: NSNotification.Name("ProcessExitedNotification"), object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.refresh() }
        })
        graphicalActivityObserver = GraphicalActivity.shared.$active.sink { [weak self] in self?.setGraphicalForeground($0) }
        refresh()
    }
    deinit { storageMeasurement?.cancel(); observers.forEach(NotificationCenter.default.removeObserver) }
    func persist() throws {
        guard catalogWritable else { throw EnvironmentError.invalidMetadata }
        try EnvironmentCatalog(environments: environments).write(LRRuntimeBridge.catalogURL())
    }
    func refresh() {
        if !discovering {
            discovering = true
            let root = LRRuntimeBridge.activeRootName()
            DispatchQueue.global(qos: .utility).async { [weak self] in
                let commands = LRRuntimeBridge.isRunning() ? LRRuntimeBridge.discoverApplications() : []
                let entries = LRRuntimeBridge.isRunning() ? LRRuntimeBridge.discoverGraphicalApplications() : []
                DispatchQueue.main.async {
                    guard let self else { return }
                    self.discovering = false
                    guard root == LRRuntimeBridge.activeRootName() else { return }
                    self.detected = commands.compactMap { item in
                        guard let name = item["name"], let command = item["command"] else { return nil }
                        return LinuxApplication(name: name, command: command)
                    }
                    var icons: [String: UIImage] = [:]
                    self.graphical = entries.compactMap { item in
                        guard let name = item["name"] as? String, let executable = item["executable"] as? String,
                              let args = item["arguments"] as? [String], let directory = item["directory"] as? String else { return nil }
                        var app = LinuxApplication(name: name, command: executable, arguments: args)
                        app.workingDirectory = directory
                        app.genericName = item["genericName"] as? String; app.comment = item["comment"] as? String
                        app.icon = item["icon"] as? String; app.categories = item["categories"] as? [String]
                        app.displayMode = (item["terminal"] as? Bool) == true ? .terminal : .application
                        guard (try? app.validate()) != nil else { return nil }
                        if let data = item["iconPNG"] as? Data, let image = UIImage(data: data), image.size.width <= 512, image.size.height <= 512 {
                            icons[app.launchKey] = image
                        }
                        return app
                    }
                    self.applicationIcons = icons
                }
            }
        }
        // Ubuntu can be upgraded in place; show the release that is running.
        if let version = LRRuntimeBridge.activeUbuntuVersion(),
           let index = environments.firstIndex(where: { $0.rootfsName == LRRuntimeBridge.activeRootName() }), environments[index].rootfsVersion != version {
            environments[index].rootfsVersion = version; try? persist()
        }
        logs = LRRuntimeBridge.logLines()
        // A rootfs can contain hundreds of thousands of files. Its storage
        // accounting must not compete with an interactive Linux GUI.
        // A full walk of a NixOS store is hundreds of thousands of files: every
        // 30 s kept the CPU busy in the background (iOS CPU-usage report on an
        // iPhone 15 Pro). Every 5 minutes, and never while a distribution is
        // being installed (the walk would race the extraction).
        guard !graphicalForeground, !measuringStorage, !UserDefaults.standard.bool(forKey: "InstallerActive"),
              Date().timeIntervalSince(lastStorageMeasurement) >= 300 else { return }; measuringStorage = true
        let items = environments.map { ($0.id, LRRuntimeBridge.rootURL($0.rootfsName), LRRuntimeBridge.exchangeURL($0.rootfsName)) }
        let generation = storageGeneration
        storageMeasurement = Task.detached(priority: .background) { [weak self] in
            guard let measured = EnvironmentStorage.measure(items), !Task.isCancelled else { return }
            await self?.setStorage(measured, generation: generation)
        }
    }
    private func setGraphicalForeground(_ active: Bool) {
        guard active != graphicalForeground else { return }
        graphicalForeground = active
        if active {
            storageGeneration = UUID()
            storageMeasurement?.cancel(); storageMeasurement = nil; measuringStorage = false
        } else { refresh() }
    }
    private func setStorage(_ measured: [UUID: Int64], generation: UUID) {
        guard generation == storageGeneration, !graphicalForeground else { return }
        storage = measured; measuringStorage = false; storageMeasurement = nil
        lastStorageMeasurement = Date()
        for index in environments.indices {
            environments[index].storageBytes = measured[environments[index].id]
            if active(environments[index]) {
                environments[index].lastBootResult = "Started normally"
                if environments[index].installationState?.hasPrefix("Imported") == true { environments[index].installationState = "Set up" }
                if ["debian", "ubuntu", "arch", "fedora", "kali", "steamos"].contains(environments[index].distributionID ?? "") {
                    environments[index].installationState = FileManager.default.fileExists(atPath: LRRuntimeBridge.rootURL(environments[index].rootfsName).appendingPathComponent("data/var/lib/linuxrunner/initialized").path) ? "Set up" : "First start not finished"
                    let support = LRRuntimeBridge.exchangeURL(environments[index].rootfsName).appendingPathComponent(".linuxrunner/gui")
                    if let profile = try? String(contentsOf: support.appendingPathComponent("profile-check.result"), encoding: .utf8) {
                        let first = profile.components(separatedBy: .newlines).first ?? ""
                        environments[index].desktopAvailability = first == "ready" ? "Installed" : first
                        environments[index].guiAvailability = first == "ready" ? "Installed" : "Needs repair"
                    }
                }
            }
        }
        try? persist()
    }

    func acceptInstalled(_ environment: LinuxEnvironment) {
        do { environments.append(environment); try persist(); refresh() } catch { self.error = error.localizedDescription }
    }
    func create(name: String) {
        guard !busy else { return }
        busy = true
        let root = UUID().uuidString.lowercased()
        LRRuntimeBridge.createEnvironment(root) { [weak self] failure in
            Task { @MainActor in
            guard let self else { return }
            self.busy = false
            if let failure { self.error = failure.localizedDescription; return }
            do {
                try FileManager.default.createDirectory(at: LRRuntimeBridge.exchangeURL(root), withIntermediateDirectories: true)
                self.environments.append(LinuxEnvironment(name: name.isEmpty ? "Alpine Linux" : name, rootfsName: root))
                try self.persist()
                self.refresh()
            } catch { self.error = error.localizedDescription }
            }
        }
    }
    func add(application: LinuxApplication, to environment: LinuxEnvironment) {
        do {
            try application.validate()
            guard let index = environments.firstIndex(where: { $0.id == environment.id }) else { return }
            let previous = environments
            environments[index].applications.append(application)
            do { try persist() } catch { environments = previous; throw error }
        } catch { self.error = error.localizedDescription }
    }
    func active(_ environment: LinuxEnvironment) -> Bool {
        environment.rootfsName == LRRuntimeBridge.activeRootName() && LRRuntimeBridge.isRunning()
    }
    func delete(_ environment: LinuxEnvironment) {
        guard !busy else { return }
        do { try persist() } catch { self.error = error.localizedDescription; return }
        busy = true
        LRRuntimeBridge.deleteEnvironment(environment.rootfsName) { [weak self] failure in
            Task { @MainActor in
            guard let self else { return }
            defer { self.busy = false }
            if let failure {
                self.error = failure.localizedDescription
                if LRRuntimeBridge.rootNames().contains(environment.rootfsName) { return }
            }
            self.environments.removeAll { $0.id == environment.id }
            self.storage.removeValue(forKey: environment.id)
            do { try self.persist() } catch { self.error = "Distribution files were deleted, but the catalog could not be saved: \(error.localizedDescription)" }
            self.refresh()
            }
        }
    }
    func size(_ environment: LinuxEnvironment) -> String {
        storage[environment.id].map { ByteCountFormatter.string(fromByteCount: $0, countStyle: .file) } ?? "Calculating…"
    }
}

private enum EnvironmentStorage {
    static func measure(_ items: [(UUID, URL, URL)]) -> [UUID: Int64]? {
        var sizes: [UUID: Int64] = [:]
        for (id, root, exchange) in items {
            guard let rootSize = StorageUsage.measuredBytes(root, isCancelled: { Task.isCancelled }),
                  let exchangeSize = StorageUsage.measuredBytes(exchange, isCancelled: { Task.isCancelled }) else { return nil }
            sizes[id] = rootSize + exchangeSize
        }
        return sizes
    }
}

@MainActor @objc(LinuxRunnerShell) final class LinuxRunnerShell: NSObject {
    @objc static func makeController(terminal: TerminalViewController) -> UIViewController {
        UIHostingController(rootView: ManagerView(terminal: terminal))
    }
    @objc(makeDesktopSettingsWithController:) static func makeDesktopSettings(controller: LRGUIViewController) -> UIViewController { UIHostingController(rootView: DesktopControlSettings(controller: controller)) }
    @objc(makeDesktopLogsController) static func makeDesktopLogsController() -> UIViewController { UIHostingController(rootView: DesktopLogsScreen()) }
    @objc(makeTaskManagerController) static func makeTaskManagerController() -> UIViewController {
        let host = UIHostingController(rootView: TaskManagerView())
        host.overrideUserInterfaceStyle = .dark
        return host
    }
}

// Password entry stays in the distribution's passwd PTY. Native state contains
// account names only; /etc/shadow and password bytes never enter SwiftUI.
private struct PasswordTarget: Identifiable { let name: String; var id: String { name } }
// Native password change: hashed in the app, set with chpasswd -e.
private struct SetPasswordSheet: View {
    let name: String
    @Environment(\.dismiss) private var dismiss
    @State private var password = ""
    @State private var confirmation = ""
    @State private var working: String?
    @State private var problem: String?
    var body: some View {
        NavigationView {
            LRForm {
                SecureField("New password", text: $password).textContentType(.newPassword)
                SecureField("Confirm password", text: $confirmation).textContentType(.newPassword)
                if !confirmation.isEmpty && password != confirmation { Text("The passwords do not match.").foregroundStyle(.lrWarning) }
                if let working { HStack(spacing: 10) { ProgressView(); Text(working) } }
                if let problem { Text(problem).foregroundStyle(.lrBad) }
            }
            .navigationTitle("Password for \(name)")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() }.disabled(working != nil) }
                ToolbarItem(placement: .confirmationAction) { Button("Save") {
                    working = "Preparing"; problem = nil
                    LRRuntimeBridge.setLinuxPassword(name, password: password, progress: { working = $0 }) { error in
                        working = nil
                        if let error { problem = error.localizedDescription } else { dismiss() }
                    }
                }.disabled(password.isEmpty || password != confirmation || working != nil) }
            }
        }.navigationViewStyle(.stack)
    }
}

/// What the upgrade section has to offer. Read when the section is created: it
/// is empty until then, and SwiftUI does not call onAppear for an empty view.
private final class UbuntuUpgradeModel: ObservableObject {
    @Published var available = false
    @Published var unfinished = false
    @Published var kept: String?          // "Ubuntu 24.04.4 LTS"
    @Published var swapRequested = false
    init(root: String, active: Bool) { refresh(root: root, active: active) }
    func refresh(root: String, active: Bool) {
        available = active && LRRuntimeBridge.ubuntuUpgradeAvailable()
        unfinished = active && LRRuntimeBridge.ubuntuUpgradeUnfinished()
        let copy = LRRuntimeBridge.keptCopy(root)
        kept = copy?["name"] as? String; swapRequested = copy?["swapRequested"] as? Bool == true
    }
}

/// Ubuntu 24.04 LTS to 26.04 LTS, and the way back. Shown only where one of
/// them applies. Progress is the app's usual installation card.
private struct UbuntuUpgradeSection: View {
    let root: String
    let active: Bool
    let finished: () -> Void
    @StateObject private var model: UbuntuUpgradeModel
    @State private var question: Question?
    @State private var running = false
    @State private var stage = ""
    @State private var result: String?
    @State private var failed = false
    private enum Question: String, Identifiable { case upgrade, goBack, delete; var id: String { rawValue } }
    private var available: Bool { model.available }
    private var unfinished: Bool { model.unfinished }
    private var kept: String? { model.kept }
    private var swapRequested: Bool { model.swapRequested }
    init(root: String, active: Bool, finished: @escaping () -> Void) {
        self.root = root; self.active = active; self.finished = finished
        _model = StateObject(wrappedValue: UbuntuUpgradeModel(root: root, active: active))
    }
    var body: some View {
        Group {
            if available || running || kept != nil || result != nil {
                Section {
                    if running {
                        HStack(spacing: 10) { ProgressView(); Text(stage).font(.subheadline) }
                    } else if swapRequested, let kept {
                        Label("\(kept) starts next time", systemImage: "arrow.uturn.backward.circle")
                        Button("Cancel Going Back") { swap(false) }
                    } else {
                        if available {
                            Button { question = .upgrade } label: {
                                Label(unfinished ? "Continue Upgrade to 26.04 LTS" : "Upgrade to Ubuntu 26.04 LTS", systemImage: "arrow.up.circle")
                            }
                        }
                        if let kept {
                            Button { question = .goBack } label: { Label("Go Back to \(kept)", systemImage: "arrow.uturn.backward.circle") }
                            Button(role: .destructive) { question = .delete } label: { Label("Delete the Kept Copy…", systemImage: "trash") }
                                .disabled(unfinished)
                        }
                    }
                    if let result {
                        Label(result, systemImage: failed ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                            .font(.footnote).foregroundColor(failed ? .lrWarning : .lrGood)
                    }
                } footer: {
                    if !running { Text(footer) }
                }
            }
        }
        .onAppear(perform: refresh)
        .alert(item: $question) { question in
            switch question {
            case .upgrade:
                return Alert(title: Text(unfinished ? "Continue the upgrade?" : "Upgrade to Ubuntu 26.04?"),
                             message: Text(unfinished ? "It picks up where it stopped. Keep LinuxRunner open and the device charging."
                                : "This downloads several hundred megabytes and can take an hour or more. Keep LinuxRunner open and the device charging. A complete copy of Ubuntu 24.04 is kept, so you can go back."
                                    + (kept.map { " It replaces the kept copy of \($0)." } ?? "")),
                             primaryButton: .default(Text(unfinished ? "Continue" : "Upgrade")) { start() }, secondaryButton: .cancel())
            case .goBack:
                return Alert(title: Text("Go back to \(kept ?? "")?"),
                             message: Text("Everything in this Linux system returns to the moment of the upgrade. The current system, with files made since, becomes the kept copy, and you can switch again. Imported files in Downloads are shared by both."),
                             primaryButton: .default(Text("Go Back")) { swap(true) }, secondaryButton: .cancel())
            case .delete:
                return Alert(title: Text("Delete the kept copy of \(kept ?? "")?"),
                             message: Text("This frees its storage. You cannot go back afterwards."),
                             primaryButton: .destructive(Text("Delete")) { deleteCopy() }, secondaryButton: .cancel())
            }
        }
    }
    private var footer: String {
        if swapRequested { return "Close LinuxRunner in the app switcher and open it again." }
        if unfinished { return "The last upgrade was interrupted while it was installing. Continue it, or go back." }
        if kept != nil && !available { return "A complete copy from before the upgrade is kept. It takes more space the more the two systems differ; delete it when everything works." }
        return available ? "Accounts, files, settings and installed apps stay. Everything is downloaded first, then a copy of 24.04 is kept, and only then it is installed." : ""
    }
    private func refresh() { model.refresh(root: root, active: active) }
    private func start() {
        if LRRuntimeBridge.desktopSessionSummary()["alive"] as? Bool == true {
            failed = true; result = "Stop the Linux desktop first, then try again."; return
        }
        // An empty battery is the likeliest thing to interrupt an hour of work.
        let device = UIDevice.current, monitored = device.isBatteryMonitoringEnabled
        device.isBatteryMonitoringEnabled = true
        let low = device.batteryState == .unplugged && device.batteryLevel >= 0 && device.batteryLevel < 0.5
        device.isBatteryMonitoringEnabled = monitored
        if low { failed = true; result = "The battery is below 50%. Connect the charger, then try again."; return }
        running = true; result = nil; stage = "Checking Ubuntu 24.04"
        LRRuntimeBridge.upgradeUbuntu({ stage = $0 }) { error in
            running = false; failed = error != nil
            result = error?.localizedDescription ?? "Ubuntu \(LRRuntimeBridge.activeUbuntuVersion() ?? "26.04") is installed. Restart LinuxRunner before opening the desktop."
            refresh(); finished()
        }
    }
    private func swap(_ back: Bool) {
        let name = kept ?? ""
        let error = LRRuntimeBridge.requestKeptCopySwap(back, environment: root)
        refresh()
        failed = error != nil
        result = error?.localizedDescription ?? (back && !swapRequested ? "\(name) is back in place." : nil)
        finished()
    }
    private func deleteCopy() {
        running = true; result = nil; stage = "Deleting the kept copy"
        LRRuntimeBridge.deleteKeptCopy(root) { error in
            running = false; failed = error != nil; result = error?.localizedDescription ?? "The kept copy was deleted."
            refresh(); finished()
        }
    }
}

private struct LinuxUsersView: View {
    @State private var accounts: [[String: String]] = []
    @State private var selected = "root"
    @State private var username = ""
    @State private var session: TerminalPresentation?
    @State private var error: String?
    @State private var confirmRemove = false
    @State private var removeName = ""
    @State private var newPassword = ""
    @State private var newConfirmation = ""
    @State private var newAdministrator = false
    @State private var creating: String?
    @State private var passwordFor: PasswordTarget?
    private var running: Bool { LRRuntimeBridge.isRunning() }
    private func createNative() {
        error = nil; creating = "Preparing"
        LRRuntimeBridge.createLinuxUser(username, password: newPassword, administrator: newAdministrator, progress: { creating = $0 }) { failure in
            creating = nil
            if let failure { error = failure.localizedDescription; return }
            newPassword = ""; newConfirmation = ""; username = ""; refresh()
        }
    }

    var body: some View {
        LRList {
            if !running {
                Section { Label("Start Linux to manage its users.", systemImage: "power").foregroundColor(.secondary) }
            }
            Section {
                ForEach(accounts, id: \.self) { account in accountRow(account) }
                if !accounts.isEmpty && !accounts.contains(where: { $0["name"] == selected }) {
                    Label("“\(selected)” no longer exists here. Choose another account.", systemImage: "exclamationmark.triangle.fill")
                        .font(.footnote).foregroundColor(.lrWarning)
                }
            } header: { Text("Accounts") } footer: {
                Text("New terminals and desktops open as the checked account. Ones that are already open keep their user.")
            }
            Section {
                TextField("Username", text: $username).autocorrectionDisabled().textInputAutocapitalization(.never).textContentType(.username)
                SecureField("Password", text: $newPassword).textContentType(.newPassword)
                SecureField("Confirm password", text: $newConfirmation).textContentType(.newPassword)
                Toggle("Administrator (can use sudo)", isOn: $newAdministrator)
                if !newConfirmation.isEmpty && newPassword != newConfirmation {
                    Text("The passwords do not match.").font(.footnote).foregroundColor(.lrWarning)
                }
                if let creating { HStack(spacing: 10) { ProgressView(); Text(creating).foregroundColor(.secondary) } }
                else {
                    Button("Create Account") { createNative() }
                        .disabled(!running || username.isEmpty || newPassword.isEmpty || newPassword != newConfirmation)
                }
            } header: { Text("New Account") } footer: {
                Text("Linux stores only a hash of the password. Missing account tools are installed automatically.")
            }
            if let error { Section { Label(error, systemImage: "exclamationmark.triangle.fill").font(.footnote).foregroundColor(.lrWarning) } }
        }
        .listStyle(.insetGrouped)
        .navigationTitle("Linux Users")
        .refreshable { await MainActor.run { refresh() } }
        .onAppear(perform: refresh)
        .sheet(item: $passwordFor) { target in SetPasswordSheet(name: target.name) }
        .confirmationDialog("Remove \(removeName)?", isPresented: $confirmRemove, titleVisibility: .visible) {
            Button("Remove Account, Keep Home", role: .destructive) {
                do { session = TerminalPresentation(controller: try LRRuntimeBridge.removeLinuxUserKeepingHome(removeName)) }
                catch { self.error = error.localizedDescription }
            }
        } message: {
            Text("Close this user's terminals and desktop first. The home folder and its files stay in Linux.")
        }
        .sheet(item: $session, onDismiss: refresh) { item in
            TerminalScreen(controller: item.controller)
        }
    }
    private func accountRow(_ account: [String: String]) -> some View {
        let name = account["name"] ?? "", isDefault = name == selected
        let ordinary = (Int(account["uid"] ?? "") ?? 0) >= 1000
        return HStack(spacing: 12) {
            Button { choose(name) } label: {
                HStack(spacing: 12) {
                    Image(systemName: name == "root" ? "person.crop.circle.badge.exclamationmark" : "person.crop.circle.fill")
                        .font(.title2).foregroundColor(isDefault ? .accentColor : .secondary).frame(width: 32)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(name).font(.body.weight(.medium)).foregroundColor(.primary)
                        Text(name == "root" ? "Full access; some apps refuse to run as root" : account["home"] ?? "").font(.caption).foregroundColor(.secondary)
                    }
                    Spacer(minLength: 8)
                    if isDefault { Image(systemName: "checkmark").font(.body.weight(.semibold)).foregroundColor(.accentColor) }
                }.contentShape(Rectangle())
            }
            .buttonStyle(.plain).disabled(!running)
            .accessibilityElement(children: .combine).accessibilityAddTraits(isDefault ? .isSelected : [])
            .accessibilityHint("New terminals open as this account")
            Menu {
                Button { login(name) } label: { Label("Open Terminal", systemImage: "terminal") }
                Button { passwordFor = PasswordTarget(name: name) } label: { Label("Set Password…", systemImage: "key") }
                if ordinary {
                    Button(role: .destructive) { removeName = name; confirmRemove = true } label: { Label("Remove Account…", systemImage: "trash") }
                        .disabled(name == LRRuntimeBridge.defaultLinuxUser())
                }
            } label: { Image(systemName: "ellipsis.circle").font(.title3).frame(width: 32, height: 36) }
            .disabled(!running).accessibilityLabel("Actions for \(name)")
        }
    }
    private func choose(_ name: String) {
        do { _ = try LRRuntimeBridge.setDefaultLinuxUser(name); error = nil; selected = name }
        catch { self.error = error.localizedDescription }
    }
    private func login(_ name: String) {
        do { session = TerminalPresentation(controller: try LRRuntimeBridge.terminal(forLinuxUser: name)) }
        catch { self.error = error.localizedDescription }
    }
    private func refresh() {
        accounts = LRRuntimeBridge.linuxAccounts()
        selected = LRRuntimeBridge.defaultLinuxUser()
    }
}

private struct TerminalPresentation: Identifiable {
    let id = UUID()
    let controller: TerminalViewController
}

struct ManagerView: View {
    @StateObject private var manager = EnvironmentManager()
    let terminal: TerminalViewController
    @State private var selectedTab = 0
    @State private var desktopSummary: [String: Any] = [:]
    @State private var confirmStopDesktop = false
    @State private var startingRuntime = false
    @State private var showTaskManager = false
    /// Startup recovery: why Linux was not started (safe mode) or why it stopped.
    @State private var recoveryReason: String? = LRRuntimeBridge.safeModeReason()
    @State private var autoStartRuntime = LRRuntimeBridge.autoStart()
    @AppStorage("LinuxRunner.developerMode") private var developerMode = false
    @AppStorage("LinuxRunner.keepScreenAwake") private var keepScreenAwake = true
    @AppStorage(BackgroundRunner.defaultsKey) private var keepRunningInBackground = false
    @ObservedObject private var backgroundRunner = BackgroundRunner.shared
    @ObservedObject private var updates = UpdateChecker.shared
    @AppStorage("LinuxRunner.experimentalMemoryPCFusion") private var memoryPCFusion = true
    @AppStorage("LinuxRunner.appearance") private var appearance = "dark"
    // One shared timer: a publisher stored on the view struct is rebuilt with
    // every re-render and its subscription was being dropped.
    private static let sharedSessionTimer = Timer.publish(every: 3, on: .main, in: .common).autoconnect()
    private var sessionTimer: Publishers.Autoconnect<Timer.TimerPublisher> { Self.sharedSessionTimer }
    /// What the full-screen graphical cover shows. The request is the cover's
    /// item, so its content receives the request itself: separate @State
    /// flags read only inside the content closure were captured stale, and
    /// Open Desktop showed the Standalone GUI Test (IPA 889–891 device reports).
    @State private var graphical: GraphicalRequest?
    @State private var desktopAfterSetup = false
    @State private var setup = false
    @AppStorage("LinuxRunnerSetup.step") private var setupStep = "welcome"
    @State private var diagnostics = false
    @State private var desktopSettings = false
    @State private var settings = false
    @State private var importer = false
    @State private var session: TerminalPresentation?
    @State private var share: ExportItem?
    @State private var importRoot: String?
    @State private var selectedEnvironment: LinuxEnvironment?
    @State private var pendingDistributionDeletion: LinuxEnvironment?
    @State private var showDetail = false
    @State private var showFiles = false
    @Environment(\.scenePhase) private var phase

    var body: some View {
        TabView(selection: $selectedTab) {
            NavigationView { home }.navigationViewStyle(.stack)
                .tabItem { Label("Home", systemImage: "house") }.tag(0)
            NavigationView { distributions }.navigationViewStyle(.stack)
                .tabItem { Label("Distributions", systemImage: "square.stack.3d.up") }.tag(1)
            NavigationView { preferences }.navigationViewStyle(.stack)
                .tabItem { Label("Settings", systemImage: "slider.horizontal.3") }.tag(3)
        }
        .overlay(alignment: .bottom) { InstallProgressCard() }
        .accentColor(Color("AccentColor")).tint(Color("AccentColor"))
        .preferredColorScheme(appearance == "system" ? nil : appearance == "light" ? .light : .dark)
        .onAppear {
            LongTaskCenter.shared.start()
            InstallScreensaver.shared.start()
            // Settings › JIT › Enable at Launch (built-in helper), after the UI is up.
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) { BuiltInJIT.shared.enableAtLaunchIfConfigured() }
            IPhoneBridge.shared.start()   // the `iphone` command in Linux
            desktopSummary = LRRuntimeBridge.desktopSessionSummary()
            // First launch without Linux, or setup waiting for its relaunch/account step.
            // Once per launch, so "Later" is respected.
            // Only when there is no Linux at all, or a setup the user started is
            // waiting for its restart; never for an existing, usable installation.
            if !SetupAutoPresentation.shown && !simulatorSuppressesSetup && (manager.environments.isEmpty || (setupStep == "relaunch" && LRRuntimeBridge.isRunning() && LRRuntimeBridge.activeRootName() == UserDefaults.standard.string(forKey: "LinuxRunnerSetup.root"))) { SetupAutoPresentation.shown = true; setup = true }
        }
        #if targetEnvironment(simulator)
        .onAppear { SimulatorWorkflow.start(desktop: openDesktop, guiTest: openGUITest, manager: manager,
                                            terminal: { if let environment = activeEnvironment { openTerminal(environment) } },
                                            type: { terminal.sendSessionInput($0) }, tab: { selectedTab = $0 }) }
        #endif
        // Opening the desktop from the wizard waits until the wizard's cover is
        // gone: a cover presented while another is dismissing is dropped.
        .fullScreenCover(isPresented: $setup, onDismiss: { if desktopAfterSetup { desktopAfterSetup = false; openDesktop() } }) {
            SetupWizardView(manager: manager, openDesktop: { desktopAfterSetup = true })
        }
        .onReceive(sessionTimer) { _ in if phase == .active { desktopSummary = LRRuntimeBridge.desktopSessionSummary() } }
        .alert("Delete Distribution?", isPresented: Binding(get: { pendingDistributionDeletion != nil }, set: { if !$0 { pendingDistributionDeletion = nil } })) {
            Button("Cancel", role: .cancel) { pendingDistributionDeletion = nil }
            Button("Delete Distribution", role: .destructive) {
                if let environment = pendingDistributionDeletion { manager.delete(environment) }
                pendingDistributionDeletion = nil
            }
        } message: {
            Text("Permanently delete \(pendingDistributionDeletion?.name ?? "this distribution"), including its packages, Linux home files and exchange files? Export anything you need first. The Shared folder in iOS Files, linked external folders and other distributions are kept.")
        }
        .alert("Stop Desktop?", isPresented: $confirmStopDesktop) {
            Button("Cancel", role: .cancel) { }
            Button("Stop", role: .destructive) { LRRuntimeBridge.stopDesktopSession(); desktopSummary = LRRuntimeBridge.desktopSessionSummary() }
        } message: { Text("Save documents first. This closes applications owned by the desktop; persistent files and the terminal environment remain.") }
        .fullScreenCover(item: $graphical, onDismiss: { desktopSummary = LRRuntimeBridge.desktopSessionSummary() }) { request in NativeController(controller: presentedController(request)) }
        .onReceive(NotificationCenter.default.publisher(for: Notification.Name("LinuxRunnerRuntimeHalted"))) { _ in
            let halt = LRRuntimeBridge.lastHalt() ?? [:]
            let status = (halt["status"] as? Int) ?? 0
            let how = status & 0x7f != 0 ? "was ended by signal \(status & 0x7f)" : "exited with status \((status >> 8) & 255)"
            recoveryReason = "\(halt["name"] as? String ?? "Linux") stopped: its init \(how). LinuxRunner stays open; close and reopen it to start Linux again."
            manager.refresh()
        }
        .onReceive(NotificationCenter.default.publisher(for: Notification.Name("LinuxRunnerLaunchGraphicalApplication"))) { note in
            // Modes (Arcadia): open an application inside the desktop.
            guard LRRuntimeBridge.isRunning(), let info = note.userInfo, let executable = info["executable"] as? String else { return }
            _ = LRRuntimeBridge.desktopTraceBegin("modes launch")
            graphical = GraphicalRequest(desktop: true, launch: ["requestID": UUID().uuidString, "executable": executable,
                                                                 "arguments": info["arguments"] as? [String] ?? [], "directory": info["directory"] as? String ?? "/root",
                                                                 "environment": [String: String]()])
        }
        .onReceive(NotificationCenter.default.publisher(for: Notification.Name("LinuxRunnerGraphicalDismissRequested"))) { _ in
            // Return to Home from inside the desktop: close the cover through SwiftUI.
            graphical = nil
            desktopSummary = LRRuntimeBridge.desktopSessionSummary()
        }
        .sheet(isPresented: $diagnostics) { DeveloperDiagnosticsView() }
        .sheet(isPresented: $desktopSettings) {
            if let navigation = LRRuntimeBridge.desktopController() as? UINavigationController,
               let viewer = navigation.viewControllers.first as? LRGUIViewController {
                DesktopControlSettings(controller: viewer, openDesktop: openDesktop)
            }
        }
        .fullScreenCover(item: $session) { item in
            TerminalScreen(controller: item.controller)
        }
        .sheet(item: $share) { item in ShareView(item: item) }
        .fileImporter(isPresented: $importer, allowedContentTypes: [.data], allowsMultipleSelection: false) { result in
            guard let root = importRoot else { return }
            transfer(result: result, root: root)
        }
        .alert("LinuxRunner", isPresented: Binding(get: { manager.error != nil }, set: { if !$0 { DispatchQueue.main.async { manager.error = nil } } })) {
            Button("OK") { manager.error = nil }
        } message: { Text(manager.error ?? "") }
        .onChange(of: phase) { _ in manager.refresh() }
    }
    private var activeEnvironment: LinuxEnvironment? { manager.environments.first(where: manager.active) }
    @AppStorage("LinuxRunnerGraphics.mode") private var graphicsMode = "mesa-metal-resident"
    private var desktopAlive: Bool { desktopSummary["alive"] as? Bool == true }
    private var recentApplications: [LinuxApplication] {
        let keys = UserDefaults.standard.stringArray(forKey: "LinuxRunner.launcher." + LRRuntimeBridge.activeRootName() + ".recent") ?? []
        return keys.prefix(6).compactMap { key in manager.graphical.first { $0.launchKey == key } }
    }
    private func openDesktop() { _ = LRRuntimeBridge.desktopTraceBegin("open-desktop button"); graphical = GraphicalRequest(desktop: true, launch: nil) }
    private func openGUITest() { LRRuntimeBridge.desktopTrace("gui-test", result: "info", detail: "Standalone GUI Test opened"); graphical = GraphicalRequest(desktop: false, launch: nil) }
    /// Built when the full-screen cover presents; records which controller the
    /// presentation actually received (desktop or GUI Test) for the timeline.
    private func presentedController(_ request: GraphicalRequest) -> UIViewController {
        // SwiftUI rebuilds the content on every refresh; record each request once.
        if GraphicalRequest.lastTraced != request.id {
            GraphicalRequest.lastTraced = request.id
            LRRuntimeBridge.desktopTrace("02 view", result: "info", detail: "full-screen content built desktop=\(request.desktop) application=\(request.launch != nil)")
        }
        return request.desktop ? (request.launch.map { LRRuntimeBridge.desktopController(withConfiguration: $0) } ?? LRRuntimeBridge.desktopController()) : LRRuntimeBridge.guiController()
    }
    private func startRuntime() {
        guard !startingRuntime, LRRuntimeBridge.canStartRuntime() else { return }
        startingRuntime = true
        // Yield once so the native loading state can be drawn before the
        // existing serialized boot path initializes the runtime.
        DispatchQueue.main.async {
            let result = LRRuntimeBridge.startRuntime()
            if LRRuntimeBridge.isRunning() {
                if terminal.sessionTerminalUUID == nil {
                    terminal.loadViewIfNeeded()
                    terminal.startNewSession()
                }
            } else {
                manager.error = "Linux could not start (\(result)). " + LRRuntimeBridge.runtimeStatus()
            }
            startingRuntime = false
            desktopSummary = LRRuntimeBridge.desktopSessionSummary()
            manager.refresh()
        }
    }
    /// Desktop state as the session reports it: Ready only after the window
    /// manager, panel and desktop surface checks pass and a frame was painted.
    private var desktopPhase: HomeStatus.Phase {
        guard LRRuntimeBridge.isRunning() else { return startingRuntime ? .starting : .off }
        let state = desktopSummary["state"] as? String ?? "Stopped"
        if state.hasPrefix("Ready") { return state.contains("degraded") ? .degraded : .ready }
        return desktopAlive ? .starting : .stopped
    }
    private var home: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                HStack(alignment: .center) {
                    VStack(alignment: .leading, spacing: 2) {
                        LRWordmark(running: LRRuntimeBridge.isRunning(), starting: startingRuntime)
                        Text(activeEnvironment?.name ?? "No Linux selected").font(.subheadline).foregroundColor(.secondary).lineLimit(1)
                    }
                    Spacer()
                    HomeStatus(phase: desktopPhase, open: LRRuntimeBridge.isRunning() ? openDesktop : nil, stop: desktopAlive ? { confirmStopDesktop = true } : nil)
                }
                VStack(spacing: 0) {
                    DesktopPreviewCard(phase: desktopPhase, stateText: desktopSummary["state"] as? String ?? "", open: LRRuntimeBridge.isRunning() ? openDesktop : startRuntime)
                    primaryAction
                }
                .background(LR.surface)
                .clipShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
                if let reason = recoveryReason {
                    RecoveryCard(reason: reason, halted: LRRuntimeBridge.runtimeHalted(), canStart: LRRuntimeBridge.canStartRuntime(),
                                 environments: manager.environments.map { ($0.name, $0.rootfsName) }, next: LRRuntimeBridge.nextRootName(),
                                 start: { LRRuntimeBridge.clearSafeMode(); recoveryReason = nil; startRuntime() },
                                 choose: { root in LRRuntimeBridge.setNextRootName(root); manager.refresh() },
                                 manage: activeEnvironment.map { AnyView(environmentDetail($0)) },
                                 showDiagnostics: { diagnostics = true },
                                 dismiss: { LRRuntimeBridge.clearSafeMode(); recoveryReason = nil })
                }
                if let warning = desktopUserWarning {
                    Label(warning, systemImage: "person.crop.circle.badge.exclamationmark").font(.footnote).foregroundColor(.lrWarning)
                        .padding(12).frame(maxWidth: .infinity, alignment: .leading).background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(LR.warning.opacity(0.12)))
                }
                tools
                    .fullScreenCover(isPresented: $showTaskManager) { TaskManagerView() }
                HomeTasks(center: LongTaskCenter.shared)
                if !LRRuntimeBridge.isRunning() && !startingRuntime {
                    Text(LRRuntimeBridge.runtimeStatus()).font(.footnote).foregroundColor(.secondary)
                }
            }.padding(.horizontal, 20).padding(.top, 12).padding(.bottom, 96)
        }
        .background(LR.background.ignoresSafeArea())
        .navigationBarHidden(true)
        .refreshable { manager.refresh(); desktopSummary = LRRuntimeBridge.desktopSessionSummary() }
    }
    // Plain rows, not a LazyVGrid: navigation links inside lazily recycled grid
    // cells stop responding after repeated push/pop (the whole row "froze"
    // going GPU -> back -> Devices).
    private var tools: some View {
        VStack(spacing: 10) {
            HStack(spacing: 10) {
                homeTile("Terminal", "terminal", enabled: activeEnvironment != nil) { if let environment = activeEnvironment { openTerminal(environment) } }
                homeLink("App Store", "bag", enabled: activeEnvironment != nil) { AppStoreView(manager: manager, run: run) }
            }
            HStack(spacing: 10) {
                homeLink("Files", "folder", enabled: activeEnvironment != nil) { if let environment = activeEnvironment { files(environment) } }
                homeTile("Task Manager", "chart.bar", enabled: LRRuntimeBridge.isRunning()) { showTaskManager = true }
            }
            HStack(spacing: 10) {
                homeLink("CPU & Memory", "cpu") { SystemResourcesView() }
                homeLink("GPU", "cube.transparent", active: gpuInUse) { GraphicsSettingsView() }
            }
            HStack(spacing: 10) {
                homeLink("Devices", "cable.connector") { DevicesView() }
                homeLink("App Crashes", "exclamationmark.bubble") { GuestCrashListView() }
            }
        }
    }
    private var primaryAction: some View {
        let running = LRRuntimeBridge.isRunning()
        let enabled = running || (!startingRuntime && LRRuntimeBridge.canStartRuntime())
        return Button(action: running ? openDesktop : startRuntime) {
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(running ? (desktopAlive ? "Resume Desktop" : "Open Desktop") : startingRuntime ? "Starting Linux…" : "Start Linux").font(.headline).foregroundColor(.primary)
                    Text(running ? (desktopPhase == .starting ? "The desktop is starting" : desktopAlive ? "Continue where you left off" : "Start a graphical session") : "Linux is not running").font(.caption).foregroundColor(.secondary)
                }
                Spacer(minLength: 8)
                Group {
                    if startingRuntime { ProgressView().tint(LR.onAccent) }
                    else { Text(running ? (desktopAlive ? "Resume" : "Open") : "Start").font(.subheadline.weight(.semibold)).foregroundColor(LR.onAccent) }
                }
                .frame(minWidth: 76, minHeight: 36)
                .background(Capsule().fill(Color.accentColor))
            }
            .padding(14).contentShape(Rectangle())
        }
        .buttonStyle(HomeTileStyle())
        .disabled(!enabled).opacity(enabled || startingRuntime ? 1 : 0.5)
        .accessibilityIdentifier(running ? "Open Desktop" : "Start Linux Runtime")
    }
    /// Green only when applications really use Metal: the last session routed
    /// them to the Metal bridge, or GPU mode on a distribution whose Mesa
    /// passed the bridge contract (others run on Mesa). The virgl device alone
    /// serves only the Hyprland/Wayfire compositors, so it does not count here.
    private var gpuInUse: Bool {
        if let routing = LRRuntimeBridge.graphicsSummary()["routing"] as? String { return routing.contains("active=mesa-metal") }
        return graphicsMode != "mesa" && ["debian", "ubuntu", "kali", "fedora", "arch", "archarm"].contains(LRRuntimeBridge.activeDistributionID() ?? "")
    }
    private var desktopUserWarning: String? {
        guard desktopAlive, let user = desktopSummary["user"] as? String else { return nil }
        if user == "root" { return "This desktop runs as root. Apps that need a normal user will refuse to start; choose a Linux user in Settings, then start a new desktop." }
        if user != LRRuntimeBridge.defaultLinuxUser() { return "The selected Linux user changed. Stop this desktop before launching apps as the new user." }
        return nil
    }
    private func homeTile(_ title: String, _ symbol: String, enabled: Bool = true, action: @escaping () -> Void) -> some View {
        Button(action: action) { HomeTile(title: title, symbol: symbol) }
            .buttonStyle(HomeTileStyle()).disabled(!enabled).opacity(enabled ? 1 : 0.4).accessibilityIdentifier(title)
    }
    private func homeLink<Destination: View>(_ title: String, _ symbol: String, active: Bool = false, enabled: Bool = true, @ViewBuilder destination: () -> Destination) -> some View {
        NavigationLink(destination: destination()) { HomeTile(title: title, symbol: symbol, active: active) }
            .buttonStyle(HomeTileStyle()).disabled(!enabled).opacity(enabled ? 1 : 0.4).accessibilityIdentifier(title)
    }
    private func desktopName(_ environment: LinuxEnvironment) -> String? {
        guard let id = UserDefaults.standard.string(forKey: "LinuxRunnerDesktop.environment." + environment.rootfsName) else { return nil }
        return DesktopCatalog.option(id).title
    }
    private func startSetup(_ distribution: String) {
        UserDefaults.standard.set(distribution, forKey: "LinuxRunnerSetup.distribution")
        setupStep = "install"; setup = true
    }
    private func catalog(_ title: String, _ items: [CatalogDistribution], note: String? = nil) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.title3.weight(.semibold))
                if let note { Text(note).font(.footnote).foregroundColor(.secondary) }
            }
            VStack(spacing: 0) {
                ForEach(items) { item in
                    Button { startSetup(item.id) } label: {
                        CatalogDistributionRow(item: item, installed: manager.environments.contains { ($0.flavor ?? $0.distributionID ?? "alpine") == item.id })
                    }
                    .buttonStyle(.plain).disabled(manager.busy).accessibilityIdentifier("Install \(item.name)")
                    if item.id != items.last?.id { Divider().padding(.leading, 66) }
                }
            }
            .background(RoundedRectangle(cornerRadius: 20, style: .continuous).fill(LR.surface))
        }
    }
    private var distributions: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                VStack(alignment: .leading, spacing: 12) {
                    Text("Installed").font(.title3.weight(.semibold))
                    if manager.environments.isEmpty {
                        Text("No Linux distribution yet. Choose one below.").font(.subheadline).foregroundColor(.secondary)
                            .padding(16).frame(maxWidth: .infinity, alignment: .leading)
                            .background(RoundedRectangle(cornerRadius: 20, style: .continuous).fill(LR.surface))
                    }
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 300), spacing: 14)], spacing: 14) {
                        ForEach(manager.environments) { environment in
                            NavigationLink(destination: environmentDetail(environment)) {
                                InstalledDistributionCard(name: environment.name, distributionID: environment.flavor ?? environment.distributionID,
                                    version: environment.rootfsVersion, size: manager.size(environment), desktop: desktopName(environment),
                                    active: manager.active(environment), nextLaunch: LRRuntimeBridge.nextRootName() == environment.rootfsName && !manager.active(environment))
                            }
                            .buttonStyle(HomeTileStyle())
                            .contextMenu {
                                if !manager.active(environment) { Button { LRRuntimeBridge.setNextRootName(environment.rootfsName); manager.refresh() } label: { Label("Use on Next Launch", systemImage: "arrow.uturn.right") } }
                                Button(role: .destructive) { pendingDistributionDeletion = environment } label: { Label("Delete…", systemImage: "trash") }
                                    .disabled(manager.busy || LRRuntimeBridge.environmentDeletionUnavailableReason(environment.rootfsName) != nil)
                            }
                        }
                    }
                }
                catalog("Add a Distribution", CatalogDistribution.all.filter { !$0.experimental })
                catalog("Experimental", CatalogDistribution.all.filter(\.experimental), note: "These install and start, with known gaps.")
                if manager.busy { ProgressView("Preparing environment…") }
                Text("Each distribution keeps its own packages and files. One runs at a time; switching takes effect when LinuxRunner is reopened.")
                    .font(.footnote).foregroundColor(.secondary)
            }
            .padding(.horizontal, 20).padding(.top, 12).padding(.bottom, 96)
            .frame(maxWidth: 980).frame(maxWidth: .infinity)
        }
        .background(LR.background.ignoresSafeArea())
        .navigationTitle("Distributions")
        .toolbar { Button { manager.refresh() } label: { Image(systemName: "arrow.clockwise") }.accessibilityLabel("Refresh Distributions") }
    }
    private var appVersion: String {
        let info = Bundle.main.infoDictionary
        return "Version \(info?["CFBundleShortVersionString"] as? String ?? "?") (\(info?["CFBundleVersion"] as? String ?? "?"))"
    }
    private var preferences: some View {
        LRList {
            Section {
                HStack(spacing: 14) {
                    DistroBadge(distributionID: activeEnvironment?.flavor ?? activeEnvironment?.distributionID, size: 56)
                    VStack(alignment: .leading, spacing: 3) {
                        Text("LinuxRunner").font(.title3.weight(.semibold))
                        Text(appVersion).font(.subheadline).foregroundColor(.secondary)
                        Text(activeEnvironment.map { "\($0.name) · ARM64" } ?? "No Linux running").font(.caption).foregroundColor(.secondary)
                    }
                }.padding(.vertical, 6)
            }
            Section {
                NavigationLink(destination: ModesView()) {
                    HStack {
                        SettingsLabel("LinuxRunner Modes", "sparkles")
                        Spacer()
                        Text("Agent, RDP, SSH").font(.caption).foregroundColor(.secondary).lineLimit(1)
                    }
                }
                Picker(selection: $appearance) { Text("Dark").tag("dark"); Text("Light").tag("light"); Text("System").tag("system") } label: { SettingsLabel("Appearance", "circle.lefthalf.filled") }
                Toggle(isOn: $keepScreenAwake) { SettingsLabel("Keep Screen Awake", "sun.max.fill") }
                Toggle(isOn: Binding(get: { LongTaskCenter.notificationsEnabled }, set: { LongTaskCenter.notificationsEnabled = $0 })) { SettingsLabel("Notify When Tasks Finish", "bell.badge.fill") }
                Toggle(isOn: $keepRunningInBackground) { SettingsLabel("Keep Linux Running in Background", "infinity") }
                    .onChange(of: keepRunningInBackground) { BackgroundRunner.shared.apply($0) }
                Picker(selection: Binding(get: { InstallScreensaver.minutes }, set: { InstallScreensaver.minutes = $0 })) {
                    Text("Off").tag(0); Text("3 minutes").tag(3); Text("4 minutes").tag(4); Text("5 minutes").tag(5)
                } label: { SettingsLabel("Install Screensaver", "moon.zzz.fill") }
            } header: { Text("General") }
            Section("Desktop & Display") {
                Button { desktopSettings = true } label: { SettingsLabel("Desktop Settings", "display") }.foregroundColor(.primary)
                NavigationLink(destination: DesktopEnvironmentView()) { SettingsLabel("Desktop Environment", "macwindow.on.rectangle") }
                NavigationLink(destination: DesktopPreferencesView()) { SettingsLabel("Display and Gestures", "hand.tap.fill") }
                NavigationLink(destination: AudioSettingsView()) { SettingsLabel("Audio", "speaker.wave.2.fill") }
            }
            Section("Graphics & Performance") {
                NavigationLink(destination: GraphicsSettingsView()) { SettingsLabel("Graphics", "cube.transparent.fill") }
                NavigationLink(destination: SystemResourcesView()) { SettingsLabel("CPU & Memory", "cpu.fill") }
                if LRRuntimeBridge.jitCompiledIn() {
                    NavigationLink(destination: ExecutionEngineView()) {
                        HStack {
                            SettingsLabel("JIT", "bolt.fill")
                            Spacer()
                            Text(JITPresentation(report: LRRuntimeBridge.jitStatusReport() as? [String: Any] ?? [:]).state.title).font(.caption).foregroundColor(.secondary).lineLimit(1)
                        }
                    }
                }
            }
            Section("Input & Controls") {
                NavigationLink(destination: TerminalSettingsView()) { SettingsLabel("Terminal & Keyboard", "keyboard.fill") }
            }
            Section("Linux") {
                NavigationLink(destination: LinuxUsersView()) { SettingsLabel("Linux Users", "person.2.fill") }
                NavigationLink(destination: ApplicationGridView(manager: manager, run: run)) { SettingsLabel("Applications", "square.grid.2x2.fill") }
                NavigationLink(destination: FileSharingView(environment: activeEnvironment, manager: manager, share: $share)) { SettingsLabel("File Sharing", "folder.fill") }
                NavigationLink(destination: DevicesView()) { SettingsLabel("Devices", "cable.connector") }
                NavigationLink(destination: NetworkDiagnosticsView()) { SettingsLabel("Network", "network") }
            }
            Section("Storage & Maintenance") {
                NavigationLink(destination: StorageManagementView(environments: manager.environments)) { SettingsLabel("Storage", "internaldrive.fill") }
                Button { LRRuntimeBridge.exportDesktopReport { url in if let url { share = ExportItem(url: url) } } } label: { SettingsLabel("Export Desktop Report", "doc.text.magnifyingglass") }.foregroundColor(.primary)
            }
            Section {
                Toggle(isOn: $developerMode) { SettingsLabel("Developer Mode", "hammer.fill") }
                if developerMode {
                    Toggle(isOn: $autoStartRuntime) { SettingsLabel("Start Linux at Launch", "power") }.onChange(of: autoStartRuntime) { UserDefaults.standard.set($0, forKey: "LinuxRunnerRuntimeAutoStart") }
                    if !LRRuntimeBridge.jitCompiledIn() { NavigationLink(destination: ExecutionEngineView()) { SettingsLabel("JIT", "bolt.fill") } }
                    Toggle(isOn: $memoryPCFusion) { SettingsLabel("Fast Memory Access", "memorychip.fill") }
                    Button { diagnostics = true } label: { SettingsLabel("Runtime Diagnostics", "stethoscope") }.foregroundColor(.primary)
                    Button(action: openGUITest) { SettingsLabel("Display Test", "rectangle.dashed") }.foregroundColor(.primary).disabled(!LRRuntimeBridge.isRunning())
                }
            } header: { Text("Advanced") } footer: {
                if developerMode { Text("Fast Memory Access makes the interpreter do less work per memory access. Leave it on unless an app misbehaves. Applies after LinuxRunner is closed and opened again.") }
            }
            Section("About") {
                NavigationLink(destination: UpdatesView()) {
                    HStack {
                        SettingsLabel("Updates", "arrow.down.circle.fill")
                        Spacer()
                        if updates.updateAvailable {
                            Text(updates.release?.version ?? "New").font(.caption.weight(.semibold)).foregroundColor(LR.onAccent)
                                .padding(.horizontal, 8).padding(.vertical, 3).background(Capsule().fill(Color.accentColor))
                        }
                    }
                }
                NavigationLink(destination: LinuxRunnerAboutView()) { SettingsLabel("About LinuxRunner", "info.circle.fill") }
            }
        }.listStyle(.insetGrouped).navigationTitle("Settings")
        .onAppear { updates.checkIfDue() }
    }
    private func openTerminal(_ environment: LinuxEnvironment) {
        guard manager.active(environment) else { return }
        if terminal.sessionTerminalUUID == nil { terminal.loadViewIfNeeded(); terminal.startNewSession() }
        session = TerminalPresentation(controller: terminal)
    }
    private func run(_ application: LinuxApplication) {
        do {
            try application.validate()
            guard LRRuntimeBridge.isRunning() else { manager.error = LRRuntimeBridge.runtimeStatus(); return }
            if application.displayMode == .application {
                _ = LRRuntimeBridge.desktopTraceBegin("application launcher")
                let launch: [String: Any] = ["requestID": UUID().uuidString, "executable": application.command, "arguments": application.arguments,
                    "directory": application.workingDirectory, "environment": application.environment ?? [:]]
                graphical = GraphicalRequest(desktop: true, launch: launch)
                return
            }
            let controller = LRRuntimeBridge.terminal(forCommand:[application.command] + application.arguments, directory: application.workingDirectory)
            session = TerminalPresentation(controller: controller)
        } catch { manager.error = error.localizedDescription }
    }
    private func environmentDetail(_ environment: LinuxEnvironment) -> some View {
        let active = manager.active(environment)
        return LRList {
            Section {
                HStack(spacing: 14) {
                    DistroBadge(distributionID: environment.flavor ?? environment.distributionID, size: 54)
                    VStack(alignment: .leading, spacing: 4) {
                        Text(environment.name).font(.title3.weight(.semibold))
                        Text("\(environment.distribution) \(environment.rootfsVersion) · ARM64").font(.subheadline).foregroundColor(.secondary)
                        HStack(spacing: 6) {
                            if active { StatusChip(text: "Active", color: .lrGood) }
                            else if LRRuntimeBridge.nextRootName() == environment.rootfsName { StatusChip(text: "Next launch", color: .accentColor) }
                            else { StatusChip(text: "Installed", color: .secondary) }
                            Text(manager.size(environment)).font(.caption).foregroundColor(.secondary)
                        }
                    }
                }.padding(.vertical, 4)
                if active {
                    Button { openTerminal(environment) } label: { Label("Open Terminal", systemImage: "terminal") }
                } else {
                    Button {
                        LRRuntimeBridge.setNextRootName(environment.rootfsName)
                        manager.error = "\(environment.name) will start next time. Close LinuxRunner from the app switcher and open it again. Files are kept."
                    } label: { Label("Use on Next Launch", systemImage: "arrow.uturn.right.circle") }
                }
            }
            Section("Manage") {
                if active {
                    NavigationLink(destination: DesktopEnvironmentView()) {
                        Label { HStack { Text("Desktop"); Spacer(); Text(desktopName(environment) ?? "LinuxRunner Desktop").foregroundColor(.secondary) } } icon: { Image(systemName: "macwindow") }
                    }
                    NavigationLink(destination: AppStoreView(manager: manager, run: run)) { Label("App Store", systemImage: "bag") }
                    if DesktopCatalog.packages(DesktopCatalog.activeDistribution()).supported || environment.distributionID == "steamos" {
                        NavigationLink(destination: PackageView(environment: environment, manager: manager, run: run)) { Label("Package Tools", systemImage: "shippingbox") }
                    }
                    NavigationLink(destination: LinuxUsersView()) { Label("Linux Users", systemImage: "person.2") }
                }
                NavigationLink(destination: files(environment)) { Label("Files", systemImage: "folder") }
                NavigationLink(destination: StorageManagementView(environments: manager.environments)) { Label("Storage", systemImage: "internaldrive") }
                if !active { Text("Desktop, packages and users are available while this distribution is running.").font(.caption).foregroundColor(.secondary) }
            }
            UbuntuUpgradeSection(root: environment.rootfsName, active: active) { manager.refresh() }
            Section {
                Button {
                    UserDefaults.standard.set(environment.distributionID ?? "alpine", forKey: "LinuxRunnerSetup.distribution")
                    UserDefaults.standard.set(environment.rootfsName, forKey: "LinuxRunnerSetup.root")
                    LRRuntimeBridge.setNextRootName(environment.rootfsName)
                    setupStep = active ? "account" : "relaunch"
                    setup = true
                } label: { Label("Continue Setup / Repair", systemImage: "wrench.and.screwdriver") }
            } footer: { Text("Re-runs account and desktop setup without deleting files. To check or repair packages, use Package Tools.") }
            Section("Advanced") {
                DisclosureGroup("Installation Details") {
                    detailRow("Home", environment.homePath)
                    if let state = environment.installationState { detailRow("Installation", LinuxEnvironment.plainState(state)) }
                    if let result = environment.lastBootResult { detailRow("Last start", LinuxEnvironment.plainState(result)) }
                    if let gui = environment.guiAvailability { detailRow("Desktop support", LinuxEnvironment.plainState(gui)) }
                    if let desktop = environment.desktopAvailability, desktop != environment.guiAvailability { detailRow("Desktop", LinuxEnvironment.plainState(desktop)) }
                    detailRow("Created", environment.createdAt.formatted(date: .abbreviated, time: .shortened))
                    if let last = environment.lastBootedAt { detailRow("Started on", last.formatted(date: .abbreviated, time: .shortened)) }
                }
                DisclosureGroup("Launchers") {
                    ForEach(manager.environments.first(where: { $0.id == environment.id })?.applications ?? []) { app in
                        Button { run(app) } label: { VStack(alignment: .leading) { Text(app.name); Text(([app.command] + app.arguments).joined(separator: " ")).font(.caption).foregroundColor(.secondary) } }
                            .disabled(!active).accessibilityIdentifier("run-\(app.name)")
                    }
                    NavigationLink("Create Launcher", destination: LauncherEditor { manager.add(application: $0, to: environment) })
                    if active && !manager.detected.isEmpty { ForEach(manager.detected) { app in Button(app.name) { run(app) } } }
                }
            }
            Section {
                Button(role: .destructive) { pendingDistributionDeletion = environment } label: { Label("Delete Distribution…", systemImage: "trash") }
                    .disabled(manager.busy || LRRuntimeBridge.environmentDeletionUnavailableReason(environment.rootfsName) != nil)
            } footer: {
                Text(LRRuntimeBridge.environmentDeletionUnavailableReason(environment.rootfsName) ?? "Deletes this distribution's packages and files. Export important files first.")
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle(environment.name).navigationBarTitleDisplayMode(.inline)
    }
    private func detailRow(_ title: String, _ value: String) -> some View {
        HStack(alignment: .firstTextBaseline) { Text(title).foregroundColor(.secondary); Spacer(); Text(value).multilineTextAlignment(.trailing).textSelection(.enabled) }.font(.callout)
    }
    private func files(_ environment: LinuxEnvironment) -> some View {
        ExchangeFilesView(environment: environment, manager: manager, share: $share)
    }
    private func transfer(result: Result<[URL], Error>, root: String) {
        do {
            guard let source = try result.get().first else { return }
            manager.busy = true
            Task.detached {
                do { try LRRuntimeBridge.importSharedFile(source, relative: "", root: root, control: LRTransferControl()) }
                catch { await MainActor.run { manager.error = error.localizedDescription } }
                await MainActor.run { manager.busy = false; manager.refresh() }
            }
        } catch { manager.error = error.localizedDescription }
    }
}

struct GraphicalRequest: Identifiable {
    static var lastTraced: UUID?
    let id = UUID()
    let desktop: Bool
    let launch: [String: Any]?
}

/// Embeds a long-lived UIKit controller (the desktop viewer, the terminal) in
/// SwiftUI. The same controller is shown again after its cover was dismissed
/// (Home, then back to the desktop). Handing SwiftUI that instance directly
/// left it attached to the torn-down previous container, and UIKit showed a
/// black screen instead of it. A fresh container per presentation detaches it
/// from any earlier parent first and embeds it as a proper child.
struct NativeController: UIViewControllerRepresentable {
    let controller: UIViewController
    func makeUIViewController(context: Context) -> UIViewController { NativeContainer(embedding: controller) }
    func updateUIViewController(_ uiViewController: UIViewController, context: Context) {
        (uiViewController as? NativeContainer)?.embedIfNeeded()
    }
    static func dismantleUIViewController(_ uiViewController: UIViewController, coordinator: ()) {
        (uiViewController as? NativeContainer)?.release()
    }
}

final class NativeContainer: UIViewController {
    private let child: UIViewController
    init(embedding child: UIViewController) { self.child = child; super.init(nibName: nil, bundle: nil) }
    required init?(coder: NSCoder) { fatalError("not used") }
    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .black
        embedIfNeeded()
    }
    func embedIfNeeded() {
        guard isViewLoaded, child.parent !== self else { return }
        if child.parent != nil || child.view.superview != nil {
            child.willMove(toParent: nil)
            child.view.removeFromSuperview()
            child.removeFromParent()
        }
        addChild(child)
        child.view.frame = view.bounds
        child.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        view.addSubview(child.view)
        child.didMove(toParent: self)
    }
    func release() {
        guard child.parent === self else { return }
        child.willMove(toParent: nil)
        child.view.removeFromSuperview()
        child.removeFromParent()
    }
    override var childForStatusBarHidden: UIViewController? { child }
    override var childForStatusBarStyle: UIViewController? { child }
    override var childForHomeIndicatorAutoHidden: UIViewController? { child }
    override var supportedInterfaceOrientations: UIInterfaceOrientationMask { child.supportedInterfaceOrientations }
}

extension EnvironmentCatalog {
    /// The name the user knows the running distribution by (never its folder's UUID).
    static func activeName() -> String {
        let root = LRRuntimeBridge.activeRootName()
        if let name = (try? read(LRRuntimeBridge.catalogURL()))?.environments.first(where: { $0.rootfsName == root })?.name { return name }
        return LRRuntimeBridge.isRunning() ? DesktopCatalog.distributionName(DesktopCatalog.activeDistribution()) : "None"
    }
}

struct TerminalScreen: View {
    let controller: TerminalViewController
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        // Minimal chrome: true black and one blue Done (font size is in Settings).
        VStack(spacing: 0) {
            HStack {
                Spacer()
                Button("Done") { dismiss() }.font(.body.weight(.semibold)).foregroundColor(.accentColor)
            }
            .padding(.horizontal, 16).padding(.vertical, 8)
            NativeController(controller: controller)
        }.background(Color.black.ignoresSafeArea())
         .onAppear { currentTerminalViewController = controller }
         .onDisappear {
             if currentTerminalViewController === controller { currentTerminalViewController = nil }
         }
    }
}

enum SetupAutoPresentation { static var shown = false }

struct LauncherEditor: View {
    var save: (LinuxApplication) -> Void
    @State private var name = ""
    @State private var command = ""
    @State private var arguments = ""
    @State private var directory = "/root"
    @State private var displayMode = LinuxDisplayMode.terminal
    @State private var environment = ""
    @State private var graphicsMode = ""
    @State private var error: String?
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        LRForm {
            Section {
                TextField("Name", text: $name)
                Picker("Opens in", selection: $displayMode) {
                    Text("Terminal").tag(LinuxDisplayMode.terminal)
                    Text("Desktop").tag(LinuxDisplayMode.application)
                }.pickerStyle(.segmented)
            }
            Section {
                TextField("Program, for example /usr/bin/htop", text: $command).autocorrectionDisabled().textInputAutocapitalization(.never)
                TextField("Arguments (optional)", text: $arguments).autocorrectionDisabled().textInputAutocapitalization(.never)
                TextField("Folder", text: $directory).autocorrectionDisabled().textInputAutocapitalization(.never)
            } header: { Text("Command") } footer: {
                Text("Use the program's full path. Put quotes around an argument that contains spaces.")
            }.font(.callout.monospaced())
            if displayMode == .application {
                Section {
                    TextField("Variables, for example LANG=C", text: $environment).font(.callout.monospaced()).autocorrectionDisabled().textInputAutocapitalization(.never)
                    Picker("Graphics", selection: $graphicsMode) {
                        Text("Same as Settings").tag("")
                        Text("GPU (Metal)").tag("mesa-metal-resident")
                        Text("Software").tag("software")
                        Text("Metal Verification").tag("mesa-metal-verify")
                    }
                } header: { Text("Desktop App") } footer: {
                    Text("If the GPU cannot start for this app, it uses software rendering.")
                }
            }
            if let error { Section { Label(error, systemImage: "exclamationmark.triangle.fill").font(.footnote).foregroundColor(.lrWarning) } }
        }
        .navigationTitle("New Launcher").navigationBarTitleDisplayMode(.inline)
        .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Save", action: store).disabled(name.isEmpty || command.isEmpty) } }
    }
    private func store() {
        guard let words = CommandWords.split(arguments) else { error = "A quote in the arguments is not closed."; return }
        var app = LinuxApplication(name: name, command: command.trimmingCharacters(in: .whitespaces), arguments: words, workingDirectory: directory)
        app.displayMode = displayMode
        if displayMode == .application {
            guard var variables = CommandWords.variables(environment) else { error = "Write variables as NAME=value, separated by spaces."; return }
            // Empty: follow the session default chosen in Settings › Graphics.
            if !graphicsMode.isEmpty { variables["LR_GUI_GPU_MODE"] = graphicsMode }
            app.environment = variables
        }
        do { try app.validate(); save(app); dismiss() } catch { self.error = error.localizedDescription }
    }
}

struct PackageView: View {
    let environment: LinuxEnvironment
    @ObservedObject var manager: EnvironmentManager
    var run: (LinuxApplication) -> Void
    @State private var query = ""
    @State private var packages: [LinuxPackageRecord] = []
    @State private var previousResult = ""
    @State private var resultReadID: UUID?
    @State private var resultsVisible = false
    @State private var details = ""
    @State private var log = ""
    private enum Status {
        case idle, running, done, failed(String)
        var text: String {
            switch self {
            case .idle: return "Ready"
            case .running: return "Working, or interrupted"
            case .done: return "Last action finished"
            case .failed(let code): return "Last action failed (code \(code))"
            }
        }
        var symbol: String {
            switch self { case .idle, .done: return "checkmark.circle.fill"; case .running: return "hourglass"; case .failed: return "exclamationmark.triangle.fill" }
        }
        var color: Color { switch self { case .idle, .running: return .secondary; case .done: return .lrGood; case .failed: return .lrWarning } }
    }
    @State private var status = Status.idle
    @State private var pendingOperation: String?
    @State private var showConfirmation = false
    @State private var error: String?
    @State private var share: ExportItem?
    private let timer = Timer.publish(every: 2, on: .main, in: .common).autoconnect()
    private var enabled: Bool { manager.active(environment) }
    /// The SteamOS image is read-only: packages can be listed, not changed.
    private var writable: Bool { environment.distributionID != "steamos" }
    private var named: Bool { PackageOperation.validName(query) }
    private var support: URL { LRRuntimeBridge.exchangeURL(environment.rootfsName).appendingPathComponent(".linuxrunner/gui") }
    var body: some View {
        LRForm {
            Section {
                HStack(spacing: 14) {
                    DistroBadge(distributionID: environment.flavor ?? environment.distributionID, size: 44)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(environment.name).font(.headline)
                        Label(enabled ? status.text : "Not running", systemImage: enabled ? status.symbol : "power")
                            .font(.caption).foregroundColor(enabled ? status.color : .secondary)
                    }
                }.padding(.vertical, 2)
                if !writable { Text("SteamOS packages can be listed here, but not changed.").font(.footnote).foregroundColor(.secondary) }
            }
            Section {
                HStack(spacing: 10) {
                    Image(systemName: "magnifyingglass").foregroundColor(.secondary)
                    TextField("Package name", text: $query).autocorrectionDisabled().textInputAutocapitalization(.never)
                        .submitLabel(.search).onSubmit { if named && writable { execute("search") } }
                    if !query.isEmpty {
                        Button { query = "" } label: { Image(systemName: "xmark.circle.fill").foregroundColor(.secondary) }
                            .buttonStyle(.plain).accessibilityLabel("Clear")
                    }
                }
                if named {
                    if writable { tool("Search", "text.magnifyingglass") { execute("search") } }
                    tool("Show Details", "info.circle") { execute("details") }
                    if writable {
                        tool("Install \(query)…", "arrow.down.circle") { confirm("install") }
                        tool("Update \(query)…", "arrow.up.circle") { confirm("upgrade") }
                        Button(role: .destructive) { confirm("remove") } label: { Label("Remove \(query)…", systemImage: "trash") }
                    }
                }
            } header: { Text("One Package") } footer: {
                Text("Each action opens a terminal and shows what the distribution's package manager does.")
            }.disabled(!enabled)
            Section("All Packages") {
                tool("Installed Packages", "shippingbox") { execute("installed") }
                tool("Available Updates", "arrow.triangle.2.circlepath") { execute("updates") }
                tool("Refresh Package Lists", "arrow.clockwise") { execute("update") }
            }.disabled(!enabled)
            if !details.isEmpty {
                Section("Details") { Text(details).font(.system(.caption, design: .monospaced)).textSelection(.enabled) }
            }
            if !packages.isEmpty {
                Section("Results (\(packages.count))") {
                    ForEach(packages) { package in
                        Button { query = package.name; execute("details") } label: {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(package.name).font(.body.weight(.medium)).foregroundColor(.primary)
                                Text(package.summary.isEmpty ? package.version : package.summary).font(.caption).foregroundColor(.secondary).lineLimit(2)
                            }
                        }.disabled(!enabled)
                    }
                }
            }
            Section {
                tool("Check for Problems", "stethoscope") { execute("diagnose") }
                tool("Check Dependencies", "point.3.connected.trianglepath.dotted") { execute("dependencies") }
                if environment.distributionID == "debian" { tool("Finish Interrupted Installation…", "gearshape.2") { confirm("configure") } }
                if writable { tool("Repair Packages…", "wrench.and.screwdriver") { confirm("repair") } }
                tool("Reset Desktop Sessions", "macwindow.badge.plus") { LRRuntimeBridge.resetGraphicalSessions(); manager.refresh() }
            } header: { Text("Repair Center") } footer: {
                Text("The two checks change nothing. Repair saves a copy of the package database first; it cannot undo other changes, so export important files before it.")
            }.disabled(!enabled)
            Section {
                if !log.isEmpty {
                    DisclosureGroup { Text(log).font(.system(.caption2, design: .monospaced)).textSelection(.enabled) } label: { Label("Last Log", systemImage: "doc.plaintext") }
                }
                tool("Export Report…", "square.and.arrow.up") {
                    do { share = ExportItem(url: try LRRuntimeBridge.exportFullDiagnosticBundle()) } catch { self.error = error.localizedDescription }
                }
                if let error { Label(error, systemImage: "exclamationmark.triangle.fill").font(.footnote).foregroundColor(.lrWarning) }
            } header: { Text("Help") }
        }.navigationTitle("Package Tools").navigationBarTitleDisplayMode(.inline)
        .onAppear { resultsVisible = true; readResults(); loadApplications() }.onReceive(timer) { _ in readResults() }
        .onDisappear { resultsVisible = false; resultReadID = nil }
        .onChange(of: environment.rootfsName) { _ in
            resultReadID = nil; packages = []; details = ""; log = ""; previousResult = ""
            status = .idle; readResults(); loadApplications()
        }
        .confirmationDialog(confirmationTitle, isPresented: $showConfirmation, titleVisibility: .visible) {
            Button("Continue in Terminal") { if let operation = pendingOperation { execute(operation) } }
            Button("Cancel", role: .cancel) {}
        } message: { Text(confirmationMessage) }
        .sheet(item: $share) { ShareView(item: $0) }
    }
    private func tool(_ title: String, _ symbol: String, action: @escaping () -> Void) -> some View {
        Button(action: action) { Label(title, systemImage: symbol) }
    }
    private var confirmationTitle: String {
        switch pendingOperation {
        case "install": return "Install \(query)?"
        case "upgrade": return "Update \(query)?"
        case "remove": return "Remove \(query)?"
        case "configure": return "Finish the interrupted installation?"
        default: return "Repair packages?"
        }
    }
    private var confirmationMessage: String {
        let rolling = ["arch", "manjaro"].contains(environment.distributionID ?? "")
        switch pendingOperation {
        case "install": return rolling ? "The whole system is updated with it, as rolling releases require. The terminal asks before it starts." : "Installs \(query) and what it needs into \(environment.name)."
        case "upgrade": return rolling ? "The whole system is updated together, as rolling releases require. The terminal asks before it starts." : "Updates \(query) and what it needs in \(environment.name)."
        case "remove": return "The terminal lists every package that would go and asks before removing it."
        default: return environment.distributionID == "fedora" ? "Checks Fedora's package database again and lists what is still wrong. It does not replace packages by itself."
            : "Runs the distribution's own repair. A copy of the package database is saved first; other changes cannot be undone."
        }
    }
    private func confirm(_ operation: String) { pendingOperation = operation; showConfirmation = true }
    private func execute(_ operation: String) {
        do {
            guard enabled, LRRuntimeBridge.activeRootName() == environment.rootfsName else { throw EnvironmentError.invalidMetadata }
            _ = try LRRuntimeBridge.prepareApplicationSupport()
            let command = try PackageOperation.command(operation, value: query)
            LRRuntimeBridge.logCategory("PACKAGE", event: "operation=\(operation) root=\(environment.rootfsName) requested")
            run(LinuxApplication(name: "Package " + operation, command: command[0], arguments: Array(command.dropFirst()), workingDirectory: "/root"))
        } catch { self.error = error.localizedDescription }
    }
    private func loadApplications() {
        // Reuse the root-scoped asynchronous discovery shared by the library.
        // Do not rescan guest desktop files/icons on the UI thread here.
        manager.refresh()
    }
    private func readResults() {
        guard resultsVisible && resultReadID == nil else { return }
        let request = UUID(), folder = support
        resultReadID = request
        DispatchQueue.global(qos: .utility).async {
            func read(_ name: String, _ bytes: UInt) -> String {
                LRRuntimeBridge.boundedDiagnosticTail(folder.appendingPathComponent(name), maxBytes: bytes)
            }
            let records = LinuxPackageRecord.parse(read("package-state.tsv", 262144))
            let detailText = read("package-details.txt", 16384)
            let logText = LRRuntimeBridge.redactDiagnosticText(read("package-operation.log", 8192), application: false)
            let code = read("package-result", 128).trimmingCharacters(in: .whitespacesAndNewlines)
            #if targetEnvironment(simulator)
            NotificationCenter.default.post(name: Notification.Name("LRSimulatorPackageResultRead"), object: nil, userInfo: ["mainThread": Thread.isMainThread, "records": records.count])
            #endif
            DispatchQueue.main.async {
                // Closing the screen or changing its environment invalidates
                // old reads; they cannot publish results into another view.
                guard resultReadID == request else { return }
                resultReadID = nil; packages = records; details = detailText; log = logText
                if code != previousResult { previousResult = code; if code == "0" { loadApplications() } }
                if code == "running" { status = .running }
                else if !code.isEmpty { status = code == "0" ? .done : .failed(code) }
            }
        }
    }
}

struct ExportItem: Identifiable { let id = UUID(); let url: URL }
struct ShareView: UIViewControllerRepresentable {
    let item: ExportItem
    func makeUIViewController(context: Context) -> UIActivityViewController {
        let controller = UIActivityViewController(activityItems: [item.url], applicationActivities: nil)
        controller.completionWithItemsHandler = { _, _, _, _ in LRRuntimeBridge.deleteExport(item.url) }
        return controller
    }
    func updateUIViewController(_ uiViewController: UIActivityViewController, context: Context) {}
}

// One entry point reuses both the guarded exchange and existing Files bookmarks.
private struct FileSharingView: View {
    let environment: LinuxEnvironment?
    @ObservedObject var manager: EnvironmentManager
    @Binding var share: ExportItem?
    @State private var folders: [[String: String]] = LRRuntimeBridge.sharedFolders()
    @State private var picking = false
    @State private var message: String?
    @State private var pendingRemoval: [String: String]?
    @State private var checks: [String: String] = [:]
    @State private var checking: String?
    @Environment(\.openURL) private var openURL
    private static let appFolderKey = "\u{1}app"
    /// Where the Files app shows the shared folder. Its last part is a long id;
    /// the first characters are enough to recognise it.
    static func filesPath(_ environment: LinuxEnvironment) -> String {
        let id = environment.rootfsName
        return "Files › On My \(UIDevice.current.userInterfaceIdiom == .pad ? "iPad" : "iPhone") › LinuxRunner › Shared › " + (id.count > 12 ? id.prefix(8) + "…" : id)
    }

    /// One line from a check: whether Linux and iOS read, wrote and saw the same files.
    private func verdict(_ summary: String) -> (ok: Bool, text: String) {
        if summary.contains("not running") { return (false, "Start Linux to check") }
        let failed = summary.contains("=failed") || summary.contains("=NO") || summary.contains("did not finish") || summary.contains("exists=0")
        return failed ? (false, "Problem found, see details") : (true, "Read, write and rename work both ways")
    }
    private func checkButton(_ key: String, run: @escaping (@escaping (String) -> Void) -> Void) -> some View {
        Button {
            checking = key
            run { summary in checks[key] = summary; checking = nil }
        } label: {
            Label(checking == key ? "Checking…" : "Check", systemImage: "checkmark.shield")
        }
        .disabled(checking != nil || !LRRuntimeBridge.isRunning())
    }
    @ViewBuilder private func result(_ key: String) -> some View {
        if let summary = checks[key] {
            let v = verdict(summary)
            Label(v.text, systemImage: v.ok ? "checkmark.circle.fill" : "exclamationmark.triangle.fill").font(.footnote.weight(.medium)).foregroundColor(v.ok ? .lrGood : .lrWarning)
            if !v.ok { LRMoreInfo(title: "Details") { Text(summary).font(.caption.monospaced()).textSelection(.enabled) } }
        }
    }

    var body: some View {
        ScrollView {
            VStack(spacing: 16) {
                if let environment {
                    // The app's own shared folder, visible in the Files app and in Linux.
                    let iosURL = LRRuntimeBridge.sharedExchangeURL(environment.rootfsName)
                    LRCard(title: "LinuxRunner Shared", symbol: "folder.fill", value: LRRuntimeBridge.isRunning() ? "Mounted" : "When Linux runs") {
                        VStack(alignment: .leading, spacing: 8) {
                            Label { Text("/mnt/LinuxRunnerShared  ·  ~/Shared").font(.caption.monospaced()).textSelection(.enabled) } icon: { Image(systemName: "terminal") }
                            Label { Text(Self.filesPath(environment)).font(.caption).textSelection(.enabled) } icon: { Image(systemName: "folder") }
                        }.foregroundStyle(.secondary)
                        HStack(spacing: 10) {
                            Button {
                                try? FileManager.default.createDirectory(at: iosURL, withIntermediateDirectories: true)
                                if let url = URL(string: "shareddocuments://" + iosURL.path) { openURL(url) }
                            } label: { Label("Files", systemImage: "arrow.up.forward.app").lineLimit(1) }
                            .accessibilityLabel("Open in Files")
                            .buttonStyle(.lrPrimary)
                            NavigationLink(destination: ExchangeFilesView(environment: environment, manager: manager, share: $share)) { Label("Browse", systemImage: "list.bullet") }
                                .buttonStyle(.lrSecondary)
                            checkButton(Self.appFolderKey) { done in LRRuntimeBridge.checkAppSharedFolder(done) }.buttonStyle(.lrSecondary)
                        }.font(.subheadline.weight(.semibold)).controlSize(.small)
                        result(Self.appFolderKey)
                    }
                } else {
                    LRCard(title: "LinuxRunner Shared", symbol: "folder.fill") {
                        Text("Install or select a Linux environment first.").font(.subheadline).foregroundStyle(.secondary)
                    }
                }

                // Folders from the Files app: iCloud Drive, On My iPhone, USB drives, servers.
                LRCard(title: "Folders from Files", symbol: "externaldrive.fill.badge.plus", value: folders.isEmpty ? nil : "\(folders.count)") {
                    if folders.isEmpty {
                        Text("Link any folder from the Files app (iCloud Drive, a USB drive, a server). Linux sees it at /mnt/<name>.").font(.subheadline).foregroundStyle(.secondary)
                    }
                    ForEach(folders, id: \.self) { folder in
                        let name = folder["name"] ?? "", available = folder["available"] == "yes"
                        VStack(alignment: .leading, spacing: 8) {
                            HStack(spacing: 10) {
                                Image(systemName: available ? "folder.fill" : "exclamationmark.triangle.fill").foregroundColor(available ? .accentColor : .lrWarning)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(folder["displayName"] ?? name).font(.subheadline.weight(.semibold))
                                    Text(folder["mountPoint"] ?? "").font(.caption.monospaced()).foregroundStyle(.secondary).textSelection(.enabled)
                                }
                                Spacer()
                                LRStatusPill(text: available ? "Linked" : "Unavailable", color: available ? .lrGood : .lrWarning)
                            }
                            if !available { Text("Moved, disconnected or access revoked. Reconnect it, or remove and add it again.").font(.caption).foregroundStyle(.lrWarning) }
                            HStack(spacing: 10) {
                                checkButton(name) { done in LRRuntimeBridge.checkSharedFolder(name, completion: done) }
                                Button(role: .destructive) { pendingRemoval = folder } label: { Label("Remove", systemImage: "minus.circle") }
                            }.buttonStyle(.lrSecondary).controlSize(.small).font(.caption.weight(.semibold))
                            result(name)
                        }
                        .padding(12)
                        .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(LR.raised))
                    }
                    Button { picking = true } label: { Label("Add Folder…", systemImage: "folder.badge.plus").frame(maxWidth: .infinity) }
                        .buttonStyle(.lrPrimary).disabled(!LRRuntimeBridge.isRunning())
                    if !LRRuntimeBridge.isRunning() { Text("Start Linux to add folders.").font(.caption).foregroundStyle(.secondary) }
                    if let message { Text(message).font(.footnote).foregroundStyle(.secondary) }
                    LRMoreInfo { Text("Linux programs read and write the folder where Files allows it; new files belong to the default Linux user. iCloud files download when opened. Removing a link never deletes the files.") }
                }

                if let environment {
                    LRCard(title: "Import & Export", symbol: "arrow.up.arrow.down") {
                        VStack(spacing: 6) {
                            NavigationLink(destination: ExchangeFilesView(environment: environment, manager: manager, share: $share)) {
                                LRNavRow(title: "Import Files", subtitle: "Copy files from iOS into Linux", symbol: "square.and.arrow.down")
                            }
                            Divider()
                            NavigationLink(destination: ExchangeFilesView(environment: environment, manager: manager, share: $share)) {
                                LRNavRow(title: "Export Files", subtitle: "Save Linux files or folders (ZIP) to Files", symbol: "square.and.arrow.up")
                            }
                        }.buttonStyle(.plain)
                    }
                }
            }
            .padding(.horizontal, 20).padding(.vertical, 12).padding(.bottom, 96)
        }
        .background(LR.background.ignoresSafeArea())
        .navigationTitle("File Sharing").navigationBarTitleDisplayMode(.inline)
        .onAppear { folders = LRRuntimeBridge.sharedFolders() }
        .fileImporter(isPresented: $picking, allowedContentTypes: [.folder], allowsMultipleSelection: false) { result in
            switch result {
            case .success(let urls):
                guard let url = urls.first else { return }
                do { try LRRuntimeBridge.addSharedFolder(url); folders = LRRuntimeBridge.sharedFolders(); message = "Linked at " + (folders.first { $0["path"] == url.path }?["mountPoint"] ?? "/mnt") + "." }
                catch { message = error.localizedDescription }
            case .failure(let error): message = error.localizedDescription
            }
        }
        .alert("Remove Linked Folder?", isPresented: Binding(get: { pendingRemoval != nil }, set: { if !$0 { pendingRemoval = nil } })) {
            Button("Cancel", role: .cancel) { pendingRemoval = nil }
            Button("Remove", role: .destructive) { if let name = pendingRemoval?["name"] { LRRuntimeBridge.removeSharedFolder(name) }; pendingRemoval = nil; folders = LRRuntimeBridge.sharedFolders() }
        } message: { Text("Linux programs lose access to \(pendingRemoval?["mountPoint"] ?? "this folder"). The files themselves are not deleted.") }
    }
}
private struct DesktopFileSharingDestination: View {
    @StateObject private var manager = EnvironmentManager()
    @State private var share: ExportItem?
    var body: some View { FileSharingView(environment: manager.environments.first { $0.rootfsName == LRRuntimeBridge.activeRootName() }, manager: manager, share: $share).sheet(item: $share) { ShareView(item: $0) } }
}

private struct SharedFileEntry: Identifiable {
    let name: String
    let directory: Bool
    let bytes: Int64
    var id: String { name }
}
private struct SaveToFilesPicker: UIViewControllerRepresentable {
    let url: URL
    let complete: () -> Void
    func makeCoordinator() -> Coordinator { Coordinator(complete) }
    func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        let picker = UIDocumentPickerViewController(forExporting: [url], asCopy: true)
        picker.delegate = context.coordinator
        return picker
    }
    func updateUIViewController(_ controller: UIDocumentPickerViewController, context: Context) {}
    final class Coordinator: NSObject, UIDocumentPickerDelegate {
        let complete: () -> Void
        init(_ complete: @escaping () -> Void) { self.complete = complete }
        func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) { complete() }
        func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) { complete() }
    }
}
struct ExchangeFilesView: View {
    let environment: LinuxEnvironment
    @ObservedObject var manager: EnvironmentManager
    @Binding var share: ExportItem?
    let relative: String
    @State private var entries: [SharedFileEntry] = []
    @State private var importer = false
    @State private var creatingFolder = false
    @State private var folderName = ""
    @State private var failure: String?
    @State private var operation: LRTransferControl?
    @State private var progress: [String: NSNumber] = [:]
    @State private var save: ExportItem?
    @State private var snapshot: URL?
    @State private var selected: SharedFileEntry?
    private let tick = Timer.publish(every: 0.3, on: .main, in: .common).autoconnect()
    init(environment: LinuxEnvironment, manager: EnvironmentManager, share: Binding<ExportItem?>, relative: String = "") {
        self.environment = environment; self.manager = manager; _share = share; self.relative = relative
    }
    private static func amount(_ bytes: Int64, _ total: Int64) -> String {
        let done = ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
        return total > 0 ? "\(done) of \(ByteCountFormatter.string(fromByteCount: total, countStyle: .file))" : done
    }
    private var guestPath: String { "/mnt/LinuxRunnerShared" + (relative.isEmpty ? "" : "/" + relative) }
    private func refresh() {
        Task.detached {
            do {
                let records = try LRRuntimeBridge.sharedEntries(relative, root: environment.rootfsName)
                let values = records.compactMap { item -> SharedFileEntry? in
                    guard let record = item as? [String: Any], let name = record["name"] as? String else { return nil }
                    return SharedFileEntry(name: name, directory: record["directory"] as? Bool == true, bytes: (record["bytes"] as? NSNumber)?.int64Value ?? 0)
                }
                await MainActor.run { entries = values }
            } catch { await MainActor.run { failure = error.localizedDescription } }
        }
    }
    private func export(_ entry: SharedFileEntry) {
        guard !manager.busy else { return }; let control = LRTransferControl(); operation = control; manager.busy = true; failure = nil
        Task.detached {
            do {
                let url = try LRRuntimeBridge.exportSharedItem(entry.name, relative: relative, root: environment.rootfsName, control: control)
                await MainActor.run { snapshot = url; save = ExportItem(url: url) }
            } catch { await MainActor.run { failure = error.localizedDescription } }
            await MainActor.run { operation = nil; manager.busy = false; refresh() }
        }
    }
    private func imported(_ result: Result<URL, Error>) {
        do {
            let source = try result.get(); let control = LRTransferControl(); operation = control; manager.busy = true; failure = nil
            Task.detached {
                do { try LRRuntimeBridge.importSharedFile(source, relative: relative, root: environment.rootfsName, control: control) }
                catch { await MainActor.run { failure = error.localizedDescription } }
                await MainActor.run { operation = nil; manager.busy = false; refresh() }
            }
        } catch { failure = error.localizedDescription }
    }
    var body: some View {
        LRList {
            Section {
                Button { importer = true } label: { Label("Import File…", systemImage: "square.and.arrow.down") }.disabled(manager.busy)
                Button { folderName = ""; creatingFolder = true } label: { Label("New Folder…", systemImage: "folder.badge.plus") }.disabled(manager.busy)
                if !relative.isEmpty {
                    Button { exportParent((relative as NSString).lastPathComponent) } label: { Label("Export This Folder (ZIP)…", systemImage: "square.and.arrow.up") }.disabled(manager.busy)
                }
                if let operation {
                    let bytes = progress["bytes"]?.int64Value ?? 0, total = progress["total"]?.int64Value ?? 0
                    VStack(alignment: .leading, spacing: 8) {
                        if total > 0 { ProgressView(value: Double(min(bytes, total)), total: Double(total)) }
                        HStack {
                            Text(Self.amount(bytes, total))
                                .font(.caption.monospacedDigit()).foregroundColor(.secondary)
                            Spacer()
                            Button("Cancel") { operation.cancel() }.font(.caption.weight(.semibold)).buttonStyle(.borderless)
                        }
                    }
                }
                if let failure { Label(failure, systemImage: "exclamationmark.triangle.fill").font(.footnote).foregroundColor(.lrWarning) }
            } footer: {
                VStack(alignment: .leading, spacing: 4) {
                    Text(relative.isEmpty ? "In Linux: \(guestPath) or ~/Shared" : "In Linux: \(guestPath)").textSelection(.enabled)
                    if relative.isEmpty { Text("In iOS: " + FileSharingView.filesPath(environment)) }
                }
            }
            Section("Files") {
                ForEach(entries) { entry in
                    if entry.directory {
                        NavigationLink(destination: ExchangeFilesView(environment: environment, manager: manager, share: $share, relative: relative.isEmpty ? entry.name : relative + "/" + entry.name)) {
                            Label(entry.name, systemImage: "folder")
                        }.contextMenu { Button { export(entry) } label: { Label("Export as ZIP…", systemImage: "square.and.arrow.up") } }
                    } else {
                        Button { selected = entry } label: {
                            HStack { Label(entry.name, systemImage: "doc").foregroundColor(.primary); Spacer(); Text(ByteCountFormatter.string(fromByteCount: entry.bytes, countStyle: .file)).font(.caption).foregroundColor(.secondary) }
                        }.disabled(manager.busy)
                    }
                }
                if entries.isEmpty { Text("This folder is empty.").foregroundColor(.secondary) }
            }
            if relative.isEmpty {
                Section { NavigationLink("Old Downloads Folder", destination: LegacyExchangeFilesView(environment: environment, manager: manager, share: $share)) }
            }
            Section { Text("One file can be up to 512 MB. Existing files are never overwritten. A folder is exported as a ZIP, without symbolic links.").font(.footnote).foregroundColor(.secondary) }
        }.navigationTitle(relative.isEmpty ? "Shared Files" : (relative as NSString).lastPathComponent)
            .onAppear(perform: refresh).refreshable { await MainActor.run { refresh() } }
            .toolbar { Button(action: refresh) { Image(systemName: "arrow.clockwise") }.accessibilityLabel("Refresh") }
            .onReceive(tick) { _ in if let operation { progress = operation.snapshot() } }
            .fileImporter(isPresented: $importer, allowedContentTypes: [.data], onCompletion: imported)
            .sheet(item: $save, onDismiss: { if let snapshot { LRRuntimeBridge.deleteExport(snapshot) }; snapshot = nil }) { item in SaveToFilesPicker(url: item.url) { save = nil } }
            .confirmationDialog("Export File", isPresented: Binding(get: { selected != nil }, set: { if !$0 { selected = nil } })) {
                if let selected { Button("Save to Files…") { export(selected); self.selected = nil } }
                Button("Cancel", role: .cancel) { selected = nil }
            }
            .alert("New Folder", isPresented: $creatingFolder) {
                TextField("Folder name", text: $folderName).autocorrectionDisabled().textInputAutocapitalization(.never)
                Button("Cancel", role: .cancel) { }
                Button("Create") { do { try LRRuntimeBridge.createSharedDirectory(folderName, relative: relative, root: environment.rootfsName); refresh() } catch { failure = error.localizedDescription } }
            }
    }
    private func exportParent(_ leaf: String) {
        // The current directory is explicitly selected, but the native archive
        // API still opens it fd-relative to its parent and refuses symbolic links.
        guard !manager.busy else { return }; let parent = (relative as NSString).deletingLastPathComponent
        let control = LRTransferControl(); operation = control; manager.busy = true; failure = nil
        Task.detached {
            do { let url = try LRRuntimeBridge.exportSharedItem(leaf, relative: parent == "." ? "" : parent, root: environment.rootfsName, control: control); await MainActor.run { snapshot = url; save = ExportItem(url: url) } }
            catch { await MainActor.run { failure = error.localizedDescription } }
            await MainActor.run { operation = nil; manager.busy = false }
        }
    }
}

private struct LegacyExchangeFilesView: View {
    let environment: LinuxEnvironment
    @ObservedObject var manager: EnvironmentManager
    @Binding var share: ExportItem?
    @State private var leaves: [String] = []
    @State private var importer = false
    var body: some View {
        LRList {
            Section {
                Text("/home/mobile/Downloads").font(.system(.subheadline, design: .monospaced)).textSelection(.enabled)
                Text("Used by earlier versions of LinuxRunner. New files are better kept in Shared Files.").font(.caption).foregroundColor(.secondary)
                Button("Import File") { importer = true }.disabled(manager.busy)
            }
            Section("Tap a file to export it") {
                ForEach(leaves, id: \.self) { leaf in
                    Button(leaf) {
                        manager.busy = true
                        Task.detached {
                            do {
                                let url = try LRRuntimeBridge.exportFile(leaf, root: environment.rootfsName)
                                await MainActor.run { share = ExportItem(url: url) }
                            } catch { await MainActor.run { manager.error = error.localizedDescription } }
                            await MainActor.run { manager.busy = false }
                        }
                    }.disabled(manager.busy)
                }
                if leaves.isEmpty { Text("This folder is empty.").foregroundColor(.secondary) }
            }
        }.navigationTitle("Old Downloads Folder")
         .onAppear(perform: refresh)
         .toolbar { Button("Refresh", action: refresh) }
         .fileImporter(isPresented: $importer, allowedContentTypes: [.data]) { result in
             do {
                 let source = try result.get()
                 manager.busy = true
                 Task.detached {
                     do { try LRRuntimeBridge.importFile(source, root: environment.rootfsName) }
                     catch { await MainActor.run { manager.error = error.localizedDescription } }
                     await MainActor.run { manager.busy = false; refresh(); manager.refresh() }
                 }
             } catch { manager.error = error.localizedDescription }
         }
    }
    private func refresh() {
        leaves = ((try? FileManager.default.contentsOfDirectory(at: LRRuntimeBridge.exchangeURL(environment.rootfsName), includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey])) ?? []).filter {
            guard !$0.lastPathComponent.hasPrefix("."), let info = try? $0.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey]) else { return false }
            return info.isRegularFile == true && info.isSymbolicLink != true
        }.map(\.lastPathComponent).sorted()
    }
}

struct DeveloperDiagnosticsView: View {
    @Environment(\.dismiss) private var dismiss
    @State private var entries: [[String: Any]] = []
    @State private var health: [String: Any] = [:]
    @State private var search = ""
    @State private var category = "All"
    @State private var severity = "All"
    @State private var pid = ""
    @State private var syscall = ""
    @State private var level = UserDefaults.standard.object(forKey: "DiagnosticLevel") == nil ? 2 : UserDefaults.standard.integer(forKey: "DiagnosticLevel")
    @State private var retention = UserDefaults.standard.object(forKey: "DiagnosticRetention") == nil ? 4 : UserDefaults.standard.integer(forKey: "DiagnosticRetention")
    @State private var share: ExportItem?
    @State private var failure: String?
    private let tick = Timer.publish(every: 2, on: .main, in: .common).autoconnect()
    private var filtered: [[String: Any]] { entries.filter { entry in
        (category == "All" || entry["category"] as? String == category) &&
        (severity == "All" || entry["level"] as? String == severity) &&
        (pid.isEmpty || (entry["pid"] as? Int) == Int(pid) || (entry["tid"] as? Int) == Int(pid)) &&
        (search.isEmpty || String(describing: entry["message"] ?? "").localizedCaseInsensitiveContains(search))
    } }
    var body: some View {
        NavigationView {
            LRList {
                Section("Runtime") { ForEach(health.keys.sorted(), id: \.self) { key in HStack { Text(key); Spacer(); Text(String(describing: health[key] ?? "unavailable")).foregroundColor(.secondary).textSelection(.enabled) } } }
                Section("Logging") {
                    Picker("Level", selection: $level) { ForEach(DiagnosticLevel.allCases, id: \.rawValue) { Text($0.label).tag($0.rawValue) } }
                    Text("Trace records every system call and slows Linux down a lot.").font(.caption).foregroundColor(.secondary)
                    Stepper("Previous log files: \(retention)", value: $retention, in: 1...16).onChange(of: retention) { value in DiagnosticCenter.setRetention(value) }
                    TextField("Guest PID/TID (optional)", text: $pid).keyboardType(.numberPad)
                    TextField("Syscall number (optional)", text: $syscall).keyboardType(.numberPad)
                    Button("Apply") { LRRuntimeBridge.configureDiagnostics(Int32(level), process: Int32(pid) ?? -1, syscall: Int32(syscall) ?? -1, errorsOnly: level < 4) }
                }
                Section("Live Log") {
                    Picker("Category", selection: $category) { Text("All").tag("All"); ForEach(Array(Set(entries.compactMap { $0["category"] as? String })).sorted(), id: \.self) { Text($0).tag($0) } }
                    Picker("Severity", selection: $severity) { Text("All").tag("All"); ForEach(DiagnosticLevel.allCases, id: \.rawValue) { Text($0.label).tag($0.label) } }
                    TextField("Search messages", text: $search)
                    ForEach(Array(filtered.enumerated()), id: \.offset) { _, entry in
                        VStack(alignment: .leading) {
                            Text("\(entry["level"] as? String ?? "") · \(entry["category"] as? String ?? "") · PID \((entry["pid"] as? NSNumber)?.intValue ?? 0)").font(.caption).foregroundColor(.secondary)
                            Text(entry["message"] as? String ?? "").font(.system(.caption, design: .monospaced)).textSelection(.enabled)
                        }
                    }
                }
                Section {
                    Button("Copy Shown Entries") { UIPasteboard.general.string = filtered.map { String(describing: $0["message"] ?? "") }.joined(separator: "\n") }
                    Button("Export Report…") {
                        Task.detached {
                            do { let url = try LRRuntimeBridge.exportFullDiagnosticBundle(); await MainActor.run { share = ExportItem(url: url) } }
                            catch { await MainActor.run { failure = error.localizedDescription } }
                        }
                    }
                    Text("Contains LinuxRunner's own records and recent display logs. Passwords, cookies, keys and what you typed are left out.").font(.caption).foregroundColor(.secondary)
                    if let failure { Text(failure).foregroundColor(.lrBad) }
                }
            }.navigationTitle("Developer Diagnostics").toolbar { Button("Done") { dismiss() } }
        }.navigationViewStyle(.stack).onAppear(perform: refresh).onReceive(tick) { _ in refresh() }.sheet(item: $share) { ShareView(item: $0) }
    }
    private func refresh() { entries = LRRuntimeBridge.diagnosticEntries().compactMap { $0 as? [String: Any] }; health = LRRuntimeBridge.healthSummary() as? [String: Any] ?? [:] }
}

struct StorageManagementView: View {
    let environments: [LinuxEnvironment]
    private struct Item: Identifiable, Sendable { let id = UUID(); let title: String; let bytes: Int64; var part = false }
    private struct Usage: Identifiable, Sendable { let id: UUID; let name: String; let badge: String?; let items: [Item] }
    @State private var distributions: [Usage] = []
    @State private var app: [Item] = []
    @State private var total: Int64?
    @State private var free: Int64?
    @State private var temporary: Int64 = 0
    @State private var cleaning = false
    private func size(_ bytes: Int64) -> String { ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file) }
    private var summary: String {
        guard let free else { return "used by LinuxRunner" }
        return "used by LinuxRunner · \(size(free)) free"
    }
    private func row(_ item: Item) -> some View {
        HStack {
            Text(item.title).foregroundColor(item.part ? .secondary : .primary).padding(.leading, item.part ? 16 : 0)
            Spacer()
            Text(size(item.bytes)).foregroundColor(.secondary).font(.body.monospacedDigit())
        }.font(item.part ? .subheadline : .body)
    }
    var body: some View {
        LRList {
            Section {
                HStack(spacing: 14) {
                    LRIconTile(symbol: "internaldrive.fill", size: 48)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(total.map(size) ?? "Measuring…").font(.title2.weight(.semibold).monospacedDigit())
                        Text(summary).font(.subheadline).foregroundColor(.secondary)
                    }
                    Spacer(minLength: 0)
                    if total == nil { ProgressView() }
                }.padding(.vertical, 6)
            }
            ForEach(distributions) { usage in
                Section {
                    ForEach(usage.items) { row($0) }
                } header: {
                    HStack(spacing: 8) { DistroBadge(distributionID: usage.badge, size: 20); Text(usage.name) }
                }
            }
            if !app.isEmpty { Section("LinuxRunner") { ForEach(app) { row($0) } } }
            Section {
                Button { cleaning = true } label: { Label("Clean Up Unfinished Installations", systemImage: "trash") }.disabled(temporary == 0)
            } footer: { Text("Removes only what an interrupted installation left behind. Distributions, files and packages stay.") }
        }
        .listStyle(.insetGrouped).navigationTitle("Storage").onAppear(perform: measure).refreshable { await MainActor.run { measure() } }
        .confirmationDialog("Clean up unfinished installations?", isPresented: $cleaning, titleVisibility: .visible) { Button("Clean Up", role: .destructive) {
            let staging = LRRuntimeBridge.managedStorageURL().appendingPathComponent("installer-temporary")
            // Installer creates this namespace exclusively; no rootfs/exchange paths.
            if !UserDefaults.standard.bool(forKey: "InstallerActive") { try? FileManager.default.removeItem(at: staging) }
            measure()
        } }
    }
    private func measure() {
        let items = environments
        Task.detached(priority: .utility) {
            let usages = items.map { e -> Usage in
                let root = LRRuntimeBridge.rootURL(e.rootfsName)
                var rows = [Item(title: "Linux system", bytes: StorageUsage.bytes(root)),
                            Item(title: "of it, downloaded packages", bytes: StorageUsage.bytes(root.appendingPathComponent("data/var/cache")), part: true),
                            // The shared folder, plus the exchange folder of earlier versions.
                            Item(title: "Shared files", bytes: StorageUsage.bytes(LRRuntimeBridge.sharedExchangeURL(e.rootfsName)) + StorageUsage.bytes(LRRuntimeBridge.exchangeURL(e.rootfsName)))]
                if LRRuntimeBridge.keptCopy(e.rootfsName) != nil {
                    rows.append(Item(title: "Copy kept from the upgrade", bytes: StorageUsage.bytes(LRRuntimeBridge.keptCopyURL(e.rootfsName))))
                }
                return Usage(id: e.id, name: e.name, badge: e.flavor ?? e.distributionID, items: rows)
            }
            let base = LRRuntimeBridge.managedStorageURL()
            let unfinished = StorageUsage.bytes(base.appendingPathComponent("installer-temporary"))
            let own = [Item(title: "App", bytes: StorageUsage.bytes(Bundle.main.bundleURL)),
                       Item(title: "Installation downloads", bytes: StorageUsage.bytes(base.appendingPathComponent("downloads"))),
                       Item(title: "Unfinished installations", bytes: unfinished),
                       Item(title: "Logs", bytes: StorageUsage.bytes(base.deletingLastPathComponent().appendingPathComponent("LinuxRunnerDiagnostics")))]
            // Shared files and saved updates live in Documents, outside the container.
            let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first.map(StorageUsage.bytes) ?? 0
            let everything = StorageUsage.bytes(base) + documents + own[0].bytes + own[3].bytes
            let available = try? base.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]).volumeAvailableCapacityForImportantUsage
            await MainActor.run { distributions = usages; app = own; total = everything; free = available; temporary = unfinished }
        }
    }
}

/// User-facing JIT state, derived only from the runtime's report (which is
/// "JIT Active" only after generated code ran and guest code was installed).
struct JITPresentation {
    enum State { case off, setupRequired, available, activating, active, unavailable, failed
        var title: String {
            switch self {
            case .off: return "Off"
            case .setupRequired: return "Setup Required"
            case .available: return "Available"
            case .activating: return "Activating"
            case .active: return "Active"
            case .unavailable: return "Unavailable"
            case .failed: return "Failed"
            }
        }
        var symbol: String {
            switch self {
            case .active: return "bolt.fill"
            case .available, .activating: return "bolt"
            case .setupRequired: return "wrench.and.screwdriver.fill"
            case .unavailable, .failed: return "exclamationmark.triangle.fill"
            case .off: return "cpu"
            }
        }
        var tint: Color {
            switch self {
            case .active: return .lrGood
            case .available, .activating: return .accentColor
            case .setupRequired, .off: return .secondary
            case .unavailable, .failed: return .lrWarning
            }
        }
    }
    let report: [String: Any]
    var activating = false
    var state: State {
        guard report["compiled"] as? Bool ?? false else { return .unavailable }
        switch report["state"] as? String {
        case "JIT Active", "JIT Initializing": return .active
        case "JIT Failed": return .failed
        case "JIT Unavailable": return activating ? .activating : .unavailable
        case "JIT Available": return activating ? .activating : .available
        case "Interpreter Active": return .off
        default: return activating ? .activating : .setupRequired
        }
    }
}

struct ExecutionEngineView: View {
    @State private var confirmJITRetry = false
    @State private var status = LRRuntimeBridge.executionBackendStatus() as? [String: Any] ?? [:]
    @State private var report = LRRuntimeBridge.jitStatusReport() as? [String: Any] ?? [:]
    @State private var mode = LRRuntimeBridge.executionMode()
    private let ticker = Timer.publish(every: 2, on: .main, in: .common).autoconnect()
    @State private var requested = false
    @State private var message: String?
    @State private var copied = false
    @ObservedObject private var builtIn = BuiltInJIT.shared
    @ObservedObject private var pairing = OnDevicePairing.shared
    @State private var importingPairing = false
    private var builtInReady: Bool { BuiltInJIT.unavailableReason == nil && builtIn.hasPairingFile }
    private var compiled: Bool { status["compiled"] as? Bool ?? false }
    private var active: Bool { (status["active"] as? String) == "jit" }
    private var presentation: JITPresentation { JITPresentation(report: report, activating: requested || builtIn.busy == "Enabling") }
    private var stikDebugInstalled: Bool { URL(string: "stikdebug://").map(UIApplication.shared.canOpenURL) ?? false }
    private var vpnInstalled: Bool { URL(string: "localdevvpn://").map(UIApplication.shared.canOpenURL) ?? false }
    private var debugger: Bool { report["debugger"] as? Bool ?? false }
    private var txm: Bool { report["txm"] as? Bool ?? false }

    var body: some View {
        ScrollView {
            VStack(spacing: 16) {
                hero
                if compiled {
                    if presentation.state != .active { activationCard }
                    builtInCard
                    if !builtInReady && (presentation.state == .setupRequired || presentation.state == .unavailable || presentation.state == .failed) { setupCard }
                    modeCard
                    detailsCard
                } else {
                    infoCard("This build of LinuxRunner has no JIT. Linux runs on the interpreter.")
                }
                compatibilityCard
            }
            .padding(.horizontal, 20).padding(.vertical, 12).padding(.bottom, 96)
            .animation(.easeOut(duration: 0.2), value: presentation.state.title)
            .animation(.spring(response: 0.35, dampingFraction: 0.85), value: pairing.phase)
        }
        .background(LR.background.ignoresSafeArea())
        .navigationTitle("JIT").navigationBarTitleDisplayMode(.inline)
        .alert("Retry JIT Activation?", isPresented: $confirmJITRetry) {
            Button("Cancel", role: .cancel) { }
            Button("Retry JIT") { activate(retryQuarantined: true) }
        } message: {
            Text("Last time, LinuxRunner closed while turning JIT on. Save your Linux work first: it may close again. If it does, LinuxRunner will not try by itself.")
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)) { _ in
            if requested { activateWhenAttached() } else { refresh() }
        }
        .onReceive(ticker) { _ in refresh() }
        .fileImporter(isPresented: $importingPairing, allowedContentTypes: [.propertyList, .xml, .data]) { result in
            switch result {
            case .success(let url):
                do { try builtIn.importPairing(from: url) } catch { builtIn.lastOK = false; builtIn.lastMessage = error.localizedDescription }
            case .failure(let error): builtIn.lastOK = false; builtIn.lastMessage = error.localizedDescription
            }
        }
    }

    // MARK: Cards

    private var hero: some View {
        let state = presentation.state
        return VStack(spacing: 10) {
            LRIconTile(symbol: state.symbol, tint: state.tint, size: 60)
            Text(state == .active ? "JIT Active" : "JIT \(state.title)").font(.title3.weight(.semibold))
            Text(heroDetail).font(.subheadline).foregroundStyle(.secondary).multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true)
            if compiled {
                HStack(spacing: 20) {
                    metric("Running", active ? "JIT" : "Interpreter")
                    metric("Debugger", debugger ? "Attached" : "None")
                    metric("Code blocks", ((report["blocks"] as? NSNumber)?.uint64Value ?? 0).formatted())
                }.padding(.top, 4)
            }
        }
        .padding(20).frame(maxWidth: .infinity)
        .background(RoundedRectangle(cornerRadius: 20, style: .continuous).fill(LR.surface))
    }
    private var heroDetail: String {
        switch presentation.state {
        case .active: return (report["state"] as? String) == "JIT Initializing"
            ? "Ready. It starts working as soon as Linux runs." : "Linux programs run as native code on this device."
        case .available: return "A debugger is attached. Tap Activate JIT to verify and start it."
        case .activating: return builtIn.busy != nil ? "Enabling JIT inside LinuxRunner…" : "Waiting for StikDebug. Return to LinuxRunner when it says JIT was enabled."
        case .setupRequired: return builtInReady ? "Ready to enable. Connect LocalDevVPN, then tap Enable JIT." : "JIT needs a one-time setup: a pairing file and LocalDevVPN. The interpreter keeps working meanwhile."
        case .unavailable: return "JIT could not be enabled. The interpreter is running."
        case .failed: return "A previous activation ended LinuxRunner, so automatic attempts are paused."
        case .off: return "The interpreter is selected. Choose Automatic below to use the JIT when iOS allows it."
        }
    }
    private func metric(_ label: String, _ value: String) -> some View {
        VStack(spacing: 2) { Text(label).font(.caption).foregroundStyle(.secondary); Text(value).font(.subheadline.weight(.semibold).monospacedDigit()) }
    }

    private var activationCard: some View {
        card("Activate", symbol: "bolt.circle.fill") {
            if builtInReady {
                Button { enableBuiltIn() } label: {
                    HStack(spacing: 8) {
                        if builtIn.busy != nil { ProgressView().tint(LR.onAccent) }
                        Label(builtIn.busy == "Enabling" ? "Enabling…" : "Enable JIT", systemImage: "bolt.fill").font(.body.weight(.semibold))
                    }.frame(maxWidth: .infinity, minHeight: 44)
                }
                .buttonStyle(.lrPrimary)
                .disabled(builtIn.busy != nil)
                if stikDebugInstalled { Button("Use StikDebug Instead") { requestAttachment() }.font(.footnote).frame(maxWidth: .infinity) }
            } else {
                Button { requestAttachment() } label: {
                    Label(debugger ? "Activate JIT" : "Activate with StikDebug", systemImage: "bolt.fill").font(.body.weight(.semibold)).frame(maxWidth: .infinity, minHeight: 44)
                }
                .buttonStyle(.lrPrimary)
                .disabled(presentation.state == .activating)
            }
            Button("Check Again") {
                if report["activationQuarantined"] as? Bool == true { confirmJITRetry = true } else { activate() }
            }
            .frame(maxWidth: .infinity)
            if let message { Label(message, systemImage: "info.circle").font(.footnote).foregroundStyle(.lrWarning).fixedSize(horizontal: false, vertical: true) }
            Text(txm
                 ? "StikDebug uses its universal.js script on this device. Allow it when StikDebug asks."
                 : "StikDebug opens, enables JIT and brings you back here.")
                .font(.footnote).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
    }

    private var builtInCard: some View {
        card("Built-in JIT", symbol: "checkmark.shield.fill") {
            if let reason = BuiltInJIT.unavailableReason {
                Text(reason).font(.footnote).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            } else {
                Text("Turns on JIT without opening another app. Pair once, and connect LocalDevVPN each time you enable it.")
                    .font(.footnote).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                step(1, "Pair with this \(UIDevice.current.userInterfaceIdiom == .pad ? "iPad" : "iPhone")", done: builtIn.hasPairingFile, detail: builtIn.hasPairingFile
                     ? "Paired. The pairing stays on this device."
                     : OnDevicePairing.isSupported
                        ? "Pair right here: no computer needed."
                        : "Pairing on the device needs iOS 27. Make a pairing file once on a computer (jitterbugpair or iloader, or export it from SideStore) and import it.")
                pairingPanel
                step(2, "LocalDevVPN", done: nil, detail: vpnInstalled ? "Installed. Connect it (on Wi-Fi) before enabling JIT." : "Install it from the App Store and connect it. Nothing leaves the iPhone.")
                if vpnInstalled, let url = URL(string: "localdevvpn://enable") {
                    Button { UIApplication.shared.open(url) } label: { Label("Open LocalDevVPN", systemImage: "network.badge.shield.half.filled").frame(maxWidth: .infinity, minHeight: 36) }.buttonStyle(.lrSecondary)
                }
                step(3, "Developer Mode", done: nil, detail: "Settings › Privacy & Security › Developer Mode, if iOS shows it.")
                step(4, "Check, then enable", done: presentation.state == .active, detail: "Check Setup downloads about 20 MB from Apple the first time. Then tap Enable JIT above.")
                Button { builtIn.prepare() } label: {
                    HStack(spacing: 6) { if builtIn.busy == "Preparing" { ProgressView() }; Text("Check Setup") }.frame(maxWidth: .infinity, minHeight: 36)
                }.buttonStyle(.lrSecondary).disabled(!builtIn.hasPairingFile || builtIn.busy != nil)
                if let text = builtIn.lastMessage {
                    Label(text, systemImage: builtIn.lastOK ? "checkmark.circle.fill" : (builtIn.busy != nil ? "hourglass" : "exclamationmark.triangle.fill"))
                        .font(.footnote).foregroundStyle(builtIn.lastOK ? .lrGood : (builtIn.busy != nil ? .secondary : .lrWarning)).fixedSize(horizontal: false, vertical: true)
                }
                Toggle(isOn: Binding(get: { builtIn.automatic }, set: { builtIn.automatic = $0 })) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Enable at Launch").font(.subheadline.weight(.medium))
                        Text("When LocalDevVPN is connected, JIT is enabled each time LinuxRunner opens.").font(.caption).foregroundStyle(.secondary)
                    }
                }.disabled(!builtIn.hasPairingFile)
            }
        }
    }
    @ViewBuilder private var pairingPanel: some View {
        switch pairing.phase {
        case .waiting, .pin:
            VStack(spacing: 12) {
                if case .pin(let code) = pairing.phase {
                    Text("Enter this code in Settings").font(.subheadline.weight(.medium)).foregroundStyle(.secondary)
                    HStack(spacing: 8) {
                        ForEach(Array(code.enumerated()), id: \.offset) { _, digit in
                            Text(String(digit)).font(.system(size: 30, weight: .bold, design: .rounded).monospacedDigit())
                                .frame(width: 40, height: 52)
                                .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(LR.raised))
                        }
                    }
                    .accessibilityElement(children: .ignore).accessibilityLabel("Pairing code \(code)")
                    Button { UIPasteboard.general.string = code } label: { Label("Copy Code", systemImage: "doc.on.doc").font(.footnote) }
                } else {
                    ProgressView()
                    Text("Waiting for Settings").font(.subheadline.weight(.medium))
                }
                VStack(alignment: .leading, spacing: 6) {
                    pairingInstruction("1", "Open Settings › Privacy & Security › Developer Mode.")
                    pairingInstruction("2", "Tap Pair Device and choose LinuxRunner.")
                    pairingInstruction("3", "Type the code shown here. LinuxRunner saves the pairing by itself.")
                }
                HStack(spacing: 10) {
                    if let settings = URL(string: UIApplication.openSettingsURLString) {
                        Button { UIApplication.shared.open(settings) } label: { Label("Open Settings", systemImage: "gear").frame(maxWidth: .infinity, minHeight: 36) }.buttonStyle(.lrPrimary)
                    }
                    Button("Cancel", role: .cancel) { pairing.cancel() }.buttonStyle(.lrSecondary)
                }
            }
            .padding(14).frame(maxWidth: .infinity)
            .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(Color.accentColor.opacity(0.10)))
            .transition(.opacity.combined(with: .scale(scale: 0.97)))
        default:
            VStack(spacing: 8) {
                if case .paired(let device) = pairing.phase {
                    Label("Paired with \(device)", systemImage: "checkmark.seal.fill").font(.footnote.weight(.semibold)).foregroundStyle(.lrGood)
                }
                if case .failed(let reason) = pairing.phase {
                    Label(reason, systemImage: "exclamationmark.triangle.fill").font(.footnote).foregroundStyle(.lrWarning).fixedSize(horizontal: false, vertical: true)
                }
                HStack(spacing: 10) {
                    if OnDevicePairing.isSupported {
                        Button { pairing.start() } label: { Label(builtIn.hasPairingFile ? "Pair Again" : "Pair on This Device", systemImage: "link.badge.plus").frame(maxWidth: .infinity, minHeight: 36) }
                            .buttonStyle(LRButtonStyle(primary: !builtIn.hasPairingFile))
                    }
                    Button { importingPairing = true } label: { Label(OnDevicePairing.isSupported ? "Import" : (builtIn.hasPairingFile ? "Replace File" : "Import Pairing File"), systemImage: "doc.badge.plus").frame(maxWidth: .infinity, minHeight: 36) }
                        .buttonStyle(.lrSecondary)
                    if builtIn.hasPairingFile { Button(role: .destructive) { builtIn.removePairing() } label: { Image(systemName: "trash").frame(minHeight: 36) }.buttonStyle(.lrSecondary).accessibilityLabel("Remove pairing") }
                }
            }
        }
    }
    private func pairingInstruction(_ number: String, _ text: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(number).font(.caption.weight(.bold)).foregroundColor(LR.onAccent).frame(width: 18, height: 18).background(Circle().fill(Color.accentColor))
            Text(text).font(.footnote).fixedSize(horizontal: false, vertical: true)
        }
    }
    private func enableBuiltIn() {
        if mode == "interpreter" { mode = "automatic"; LRRuntimeBridge.setExecutionMode(mode) }
        message = nil
        builtIn.enable { ok, detail in message = ok ? nil : detail; refresh() }
    }

    private var setupCard: some View {
        card("Or Use StikDebug", symbol: "list.number") {
            step(1, "Install StikDebug", done: stikDebugInstalled, detail: "Free, from stikdebug.xyz. It enables JIT for apps on your iPhone without a jailbreak.")
            step(2, "Turn on Developer Mode", done: nil, detail: "Settings › Privacy & Security › Developer Mode. iOS restarts once.")
            step(3, "Import the pairing file in StikDebug", done: nil, detail: "Created once on a computer (StikDebug explains how). It stays on the iPhone.")
            step(4, "Connect LocalDevVPN", done: vpnInstalled ? nil : false, detail: "StikDebug talks to iOS through this local VPN on Wi-Fi. Nothing leaves the iPhone.")
            step(5, "Tap Activate with StikDebug", done: presentation.state == .active, detail: txm ? "StikDebug asks to use universal.js: allow it." : "Return to LinuxRunner when StikDebug finishes.")
            if !stikDebugInstalled, let url = URL(string: "https://stikdebug.xyz") {
                Link(destination: url) { Label("Get StikDebug", systemImage: "safari").frame(maxWidth: .infinity, minHeight: 40) }.buttonStyle(.lrSecondary)
            }
        }
    }
    private func step(_ number: Int, _ title: String, done: Bool?, detail: String) -> some View {
        HStack(alignment: .top, spacing: 12) {
            ZStack {
                Circle().fill(done == true ? LR.good : LR.raised).frame(width: 26, height: 26)
                if done == true { Image(systemName: "checkmark").font(.caption.weight(.bold)).foregroundColor(LR.onAccent) }
                else { Text("\(number)").font(.caption.weight(.semibold)) }
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.subheadline.weight(.medium))
                Text(detail).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var modeCard: some View {
        card("Automatic Activation", symbol: "gearshape.2.fill") {
            Picker("Mode", selection: $mode) {
                Text("Interpreter").tag("interpreter")
                Text("Automatic").tag("automatic")
                Text("JIT").tag("jit")
            }
            .pickerStyle(.segmented)
            .onChange(of: mode) { LRRuntimeBridge.setExecutionMode($0); refresh() }
            Text("Automatic checks each time you return to LinuxRunner and starts the JIT once iOS allows it; until then the interpreter runs. Interpreter never uses the JIT.")
                .font(.footnote).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
    }

    private var detailsCard: some View {
        card("Diagnostics", symbol: "stethoscope") {
            row("Runtime state", report["state"] as? String ?? "")
            row("Native code", "\((report["code_kb"] as? NSNumber)?.uint64Value ?? 0) KB")
            row("Native segments", "\((report["segments"] as? NSNumber)?.uint64Value ?? 0)")
            row("Method", txm ? "universal.js (TXM)" : "Classic")
            row("StikDebug", stikDebugInstalled ? "Installed" : "Not found")
            row("Built-in helper", BuiltInJIT.unavailableReason == nil ? (builtIn.hasPairingFile ? "Ready" : "Needs pairing file") : "Unavailable")
            row("iOS", report["os"] as? String ?? "")
            Text(report["detail"] as? String ?? "").font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            Button { UIPasteboard.general.string = diagnosticsText; copied = true } label: {
                Label(copied ? "Copied" : "Copy Diagnostics", systemImage: copied ? "checkmark" : "doc.on.doc").font(.footnote)
            }
        }
    }
    private var diagnosticsText: String {
        (["LinuxRunner JIT diagnostics", "App: \(Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "?") (\(Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "?"))",
          "Device: \(Self.machine)", "StikDebug installed: \(stikDebugInstalled)", "Built-in helper: \(BuiltInJIT.unavailableReason ?? "available") pairing=\(builtIn.hasPairingFile)", "Built-in last: \(builtIn.lastMessage ?? "-")", "LocalDevVPN installed: \(vpnInstalled)"]
         + report.keys.sorted().map { "\($0): \(report[$0] ?? "")" }).joined(separator: "\n")
    }
    private static var machine: String {
        var info = utsname(); uname(&info)
        return withUnsafeBytes(of: &info.machine) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
    }

    private var compatibilityCard: some View {
        card("Good to Know", symbol: "lightbulb") {
            Text("JIT stays on until LinuxRunner is closed. Programs behave the same with and without it: code the JIT cannot translate runs on the interpreter.")
                .font(.footnote).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
    }
    private func infoCard(_ text: String) -> some View {
        Text(text).font(.footnote).foregroundStyle(.secondary).padding(16).frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 20, style: .continuous).fill(LR.surface))
    }
    private func card<Content: View>(_ title: String, symbol: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 12) { LRIconTile(symbol: symbol); Text(title).font(.headline) }
            content()
        }
        .padding(16).frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 20, style: .continuous).fill(LR.surface))
    }
    private func row(_ label: String, _ value: String) -> some View {
        HStack { Text(label).foregroundStyle(.secondary); Spacer(); Text(value).multilineTextAlignment(.trailing) }.font(.footnote)
    }

    // MARK: Actions

    private func refresh() {
        status = LRRuntimeBridge.executionBackendStatus() as? [String: Any] ?? [:]
        report = LRRuntimeBridge.jitStatusReport() as? [String: Any] ?? [:]
    }
    private func activate(retryQuarantined: Bool = false) {
        var detail: NSString?
        if mode == "interpreter" { mode = "automatic"; LRRuntimeBridge.setExecutionMode(mode) }
        let ok = retryQuarantined ? LRRuntimeBridge.retryJIT(afterFailure: &detail) : LRRuntimeBridge.activateJIT(&detail)
        message = ok ? nil : detail as String?
        refresh()
    }
    /// Back from StikDebug: its script may still be connecting. On TXM devices
    /// the region request is made only once a debugger is attached (polled for
    /// up to 30 s); asking earlier finds nobody to answer it.
    private func activateWhenAttached() {
        guard txm || LRRuntimeBridge.requiresPreparedJITRegion() else { activate(); requested = false; return }
        let started = Date()
        Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { timer in
            Task { @MainActor in
                guard requested else { timer.invalidate(); return }
                if LRRuntimeBridge.debuggerAttached() {
                    timer.invalidate(); activate(); requested = false
                } else if Date().timeIntervalSince(started) > 30 {
                    timer.invalidate(); requested = false
                    message = "StikDebug did not stay attached to LinuxRunner. In StikDebug, check that LocalDevVPN is connected and its pairing file is current, then tap Use StikDebug Instead again (LinuxRunner sends StikDebug the universal.js script itself)."
                    refresh()
                }
            }
        }
    }
    private func requestAttachment() {
        // Already attached (or Classic permission still valid): verify directly.
        if debugger && !txm { activate(); return }
        guard let url = LRRuntimeBridge.stikDebugRequestURL(), UIApplication.shared.canOpenURL(url) else {
            message = "StikDebug is not installed. Follow the setup steps below, then try again."
            return
        }
        requested = true; message = nil
        LRRuntimeBridge.logCategory("JIT", event: "StikDebug attachment requested")
        UIApplication.shared.open(url, options: [:]) { opened in if !opened { requested = false; message = "StikDebug could not be opened." } }
    }
}

private struct ApplicationGridView: View {
    @ObservedObject var manager: EnvironmentManager
    let run: (LinuxApplication) -> Void
    @State private var search = ""
    @State private var category = "All"
    @State private var favorites = Set<String>()
    @State private var recent = [String]()
    /// Only the running distribution's applications can be listed and opened.
    private var environment: LinuxEnvironment? { LRRuntimeBridge.isRunning() ? manager.environments.first(where: manager.active) : nil }
    private var available: [LinuxApplication] {
        guard let environment else { return [] }
        var seen = Set<String>()
        return (manager.graphical + environment.applications.filter { $0.displayMode == .application }).filter { seen.insert($0.launchKey).inserted }
    }
    /// The menu categories people know; the many extra desktop-entry tags (GTK,
    /// Qt, X-…) are left out. All, Favorites and Recent appear when they help.
    private static let known: [(String, String)] = [("Network", "Internet"), ("Graphics", "Graphics"), ("AudioVideo", "Media"), ("Office", "Office"), ("Development", "Development"),
                                                    ("Game", "Games"), ("Education", "Education"), ("Science", "Science"), ("Utility", "Utilities"), ("Settings", "Settings"), ("System", "System")]
    private var categories: [String] {
        let present = Set(available.flatMap { $0.categories ?? [] })
        return ["All"] + (favorites.isEmpty ? [] : ["Favorites"]) + (recent.isEmpty ? [] : ["Recent"]) + Self.known.map(\.0).filter(present.contains)
    }
    private func title(_ category: String) -> String { Self.known.first { $0.0 == category }?.1 ?? category }
    private var filtered: [LinuxApplication] {
        available.filter { app in
            (category == "All" || category == "Favorites" && favorites.contains(app.launchKey) || category == "Recent" && recent.contains(app.launchKey) || (app.categories ?? []).contains(category)) &&
            (search.isEmpty || [app.name, app.genericName ?? "", app.comment ?? ""].contains { $0.localizedCaseInsensitiveContains(search) })
        }.sorted { a, b in
            if category == "Recent" { return (recent.firstIndex(of: a.launchKey) ?? 999) < (recent.firstIndex(of: b.launchKey) ?? 999) }
            return a.name.localizedStandardCompare(b.name) == .orderedAscending
        }
    }
    private var preferenceKey: String { "LinuxRunner.launcher." + LRRuntimeBridge.activeRootName() }
    private func loadPreferences() {
        favorites = Set(UserDefaults.standard.stringArray(forKey: preferenceKey + ".favorites") ?? [])
        recent = UserDefaults.standard.stringArray(forKey: preferenceKey + ".recent") ?? []
    }
    private func favorite(_ app: LinuxApplication) {
        if favorites.contains(app.launchKey) { favorites.remove(app.launchKey) } else { favorites.insert(app.launchKey) }
        UserDefaults.standard.set(Array(favorites).sorted(), forKey: preferenceKey + ".favorites")
    }
    private func launch(_ app: LinuxApplication) {
        guard let environment, manager.active(environment) else { return }
        recent.removeAll { $0 == app.launchKey }; recent.insert(app.launchKey, at: 0)
        recent = Array(recent.prefix(20)); UserDefaults.standard.set(recent, forKey: preferenceKey + ".recent")
        run(app)
    }
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                if environment == nil {
                    message("power", "Linux is not running", "Start Linux on the Home screen to see its applications.")
                } else {
                    if categories.count > 1 {
                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: 8) {
                                ForEach(categories, id: \.self) { item in
                                    Button { withAnimation(.easeOut(duration: 0.15)) { category = item } } label: {
                                        Text(title(item)).font(.subheadline.weight(.medium)).foregroundColor(category == item ? LR.onAccent : .primary)
                                            .padding(.horizontal, 14).padding(.vertical, 8)
                                            .background(Capsule().fill(category == item ? Color.accentColor : LR.surface))
                                    }.buttonStyle(.plain).accessibilityAddTraits(category == item ? .isSelected : [])
                                }
                            }.padding(.horizontal, 20)
                        }.padding(.horizontal, -20)
                    }
                    if filtered.isEmpty {
                        if manager.discovering { ProgressView("Looking for applications…").frame(maxWidth: .infinity).padding(.vertical, 60) }
                        else if available.isEmpty { message("square.grid.2x2", "No desktop applications yet", "Install one from the App Store, or make a launcher for a command.") }
                        else { message("magnifyingglass", "Nothing found", "No application matches.") }
                    }
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 96), spacing: 12)], spacing: 12) {
                        ForEach(filtered, id: \.launchKey) { app in
                            Button { launch(app) } label: { tile(app) }
                                .buttonStyle(HomeTileStyle()).accessibilityIdentifier("launch-" + app.name)
                                .contextMenu {
                                    Button { launch(app) } label: { Label("Open", systemImage: "arrow.up.forward.app") }
                                    Button { favorite(app) } label: { favorites.contains(app.launchKey) ? Label("Remove from Favorites", systemImage: "star.slash") : Label("Add to Favorites", systemImage: "star") }
                                }
                        }
                    }
                    if !available.isEmpty { Text("Applications open in the shared desktop and keep running until you stop it.").font(.footnote).foregroundColor(.secondary) }
                }
            }.padding(.horizontal, 20).padding(.vertical, 12).padding(.bottom, 96)
        }.background(LR.background.ignoresSafeArea())
            .navigationTitle("Applications").searchable(text: $search, prompt: "Search applications")
            .toolbar {
                ToolbarItemGroup(placement: .navigationBarTrailing) {
                    Button { manager.refresh() } label: { Image(systemName: "arrow.clockwise") }.accessibilityLabel("Refresh Applications")
                    if let environment {
                        NavigationLink(destination: LauncherEditor { manager.add(application: $0, to: environment) }) { Image(systemName: "plus") }.accessibilityLabel("New Launcher")
                    }
                }
            }
            .onAppear { loadPreferences(); manager.refresh() }
    }
    private func tile(_ app: LinuxApplication) -> some View {
        VStack(spacing: 8) {
            Group {
                if let image = manager.applicationIcons[app.launchKey] { Image(uiImage: image).resizable().scaledToFit() }
                else { Image(systemName: "app.fill").font(.system(size: 36)).foregroundColor(.accentColor) }
            }.frame(width: 48, height: 48)
            Text(app.name).font(.caption.weight(.medium)).foregroundColor(.primary).lineLimit(2).multilineTextAlignment(.center)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 6).padding(.top, 14).padding(.bottom, 8).frame(maxWidth: .infinity, minHeight: 112)
        .background(RoundedRectangle(cornerRadius: 20, style: .continuous).fill(LR.surface))
        .overlay(alignment: .topTrailing) {
            if favorites.contains(app.launchKey) { Image(systemName: "star.fill").font(.caption2).foregroundColor(.lrWarning).padding(8) }
        }
        .contentShape(Rectangle())
    }
    private func message(_ symbol: String, _ title: String, _ detail: String) -> some View {
        VStack(spacing: 10) {
            Image(systemName: symbol).font(.system(size: 38)).foregroundColor(.secondary)
            Text(title).font(.title3.weight(.semibold))
            Text(detail).font(.subheadline).foregroundColor(.secondary).multilineTextAlignment(.center)
        }.frame(maxWidth: .infinity).padding(.vertical, 60)
    }
}

// Desktop controls share the existing viewer/session; this handle never retains it.
@MainActor private final class DesktopControlHandle: ObservableObject {
    weak var controller: LRGUIViewController?
    init(_ controller: LRGUIViewController) { self.controller = controller }
}
private struct DesktopControlSettings: View {
    @Environment(\.dismiss) private var dismiss
    @StateObject private var handle: DesktopControlHandle
    @State private var state: [String: Any] = [:]
    @State private var health: [String: Any] = [:]
    @State private var pending: String?
    @State private var sharedCapture = LRRuntimeBridge.desktopSharedImagesEnabled()
    @AppStorage("LinuxRunnerDesktop.externalDisplay") private var externalOutput = true
    @AppStorage("LinuxRunnerInput.touchpadGain") private var touchpadGain = 1.5
    @AppStorage("LinuxRunnerInput.mouseGain") private var mouseGain = 1.0
    @AppStorage("LinuxRunnerInput.scrollGain") private var scrollGain = 1.0
    @AppStorage("LinuxRunnerDesktop.portraitTouchpad") private var portraitTouchpad = true
    private let tick = Timer.publish(every: 2, on: .main, in: .common).autoconnect()
    let openDesktop: (() -> Void)?
    init(controller: LRGUIViewController, openDesktop: (() -> Void)? = nil) { _handle = StateObject(wrappedValue: DesktopControlHandle(controller)); self.openDesktop = openDesktop }
    private func action(_ name: String) {
        let controller = handle.controller
        dismiss()
        // Presenting another native sheet waits until this one is dismissed.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { if name == "start", let openDesktop { openDesktop() } else { controller?.performDesktopAction(name) } }
    }
    private func refresh() { state = handle.controller?.desktopControlState() as? [String: Any] ?? [:]; health = LRRuntimeBridge.healthSummary() as? [String: Any] ?? [:]; sharedCapture = LRRuntimeBridge.desktopSharedImagesEnabled() }
    private func value(_ key: String) -> String { state[key] as? String ?? "—" }
    private var desktopTitle: String {
        let id = state["desktopEnvironment"] as? String ?? ""
        return DesktopCatalog.options.first { $0.id == id }?.title ?? (id.isEmpty || id == "Not reported" ? "Starting" : id)
    }
    private let distribution = EnvironmentCatalog.activeName()
    private static var temperature: String {
        switch ProcessInfo.processInfo.thermalState {
        case .nominal: return "Normal"
        case .fair: return "Warm"
        case .serious: return "Hot, iOS slows the device"
        case .critical: return "Too hot"
        @unknown default: return "—"
        }
    }
    private func viewButton(_ title: String, _ symbol: String, _ name: String) -> some View {
        Button { action(name) } label: {
            VStack(spacing: 4) { Image(systemName: symbol); Text(title).font(.caption2).lineLimit(1).minimumScaleFactor(0.8) }.frame(maxWidth: .infinity, minHeight: 40)
        }
    }
    private func speed(_ title: String, _ value: Binding<Double>) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack { Text(title); Spacer(); Text("\(value.wrappedValue, specifier: "%.2g")×").foregroundColor(.secondary).font(.body.monospacedDigit()) }
            Slider(value: value, in: 0.25...4, step: 0.25).accessibilityLabel(title)
        }
    }
    private var alive: Bool { state["alive"] as? Bool == true }
    var body: some View {
        NavigationView {
            LRForm {
                Section("Status") {
                    LabeledContentRow("Desktop", value: alive ? desktopTitle : "Off")
                    if alive { LabeledContentRow("Session", value: value("state")) }
                    LabeledContentRow("Distribution", value: distribution)
                    if alive {
                        LabeledContentRow("Linux user", value: value("user"))
                        LabeledContentRow("Resolution", value: value("framebuffer"))
                    }
                    if let bytes = health["host_resident_bytes"] as? NSNumber, health["memory_measured"] as? Bool == true {
                        LabeledContentRow("App memory", value: ByteCountFormatter.string(fromByteCount: bytes.int64Value, countStyle: .memory))
                    }
                    LabeledContentRow("Temperature", value: Self.temperature)
                }
                Section {
                    Button(alive ? "Reconnect" : "Start Desktop") { action("start") }.disabled(!LRRuntimeBridge.isRunning())
                    Button("Restart Desktop…") { pending = "restart" }.disabled(!alive)
                    Button("Stop Desktop…", role: .destructive) { pending = "stop" }.disabled(!alive)
                }
                Section {
                    HStack(spacing: 10) {
                        viewButton("Fit", "arrow.down.right.and.arrow.up.left", "fit"); viewButton("Actual Size", "1.magnifyingglass", "actual"); viewButton("Full Screen", "arrow.up.left.and.arrow.down.right", "fullscreen")
                    }.buttonStyle(.lrSecondary).disabled(!alive)
                    NavigationLink("Resolution & Gestures", destination: DesktopPreferencesView())
                    NavigationLink("Graphics", destination: GraphicsSettingsView())
                    NavigationLink("Desktop Environment", destination: DesktopEnvironmentView())
                } header: { Text("Display") }
                Section {
                    Toggle("Use a Connected Display", isOn: $externalOutput)
                    LabeledContentRow("Display", value: state["externalConnected"] as? Bool == true ? "Connected" : "Not connected")
                    Button("Connect with AirPlay…") { action("wireless") }
                    Button(state["touchpad"] as? Bool == true ? "Show Desktop on This Device" : state["trackpadRequested"] as? Bool == true ? "Cancel Trackpad Connection" : "Use This Device as Trackpad") { action("touchpad") }
                } header: { Text("External Display") } footer: {
                    if state["trackpadReady"] as? Bool != true { Text("The trackpad opens once a separate display shows the desktop.") }
                }
                Section {
                    Toggle("Touchpad Below the Desktop", isOn: $portraitTouchpad)
                    speed("Touchpad Speed", $touchpadGain)
                    speed("Mouse Speed", $mouseGain)
                    speed("Scrolling Speed", $scrollGain)
                    Button("Paste Clipboard into Linux") { action("clipboard") }.disabled(!alive)
                    NavigationLink("Terminal & Keyboard", destination: TerminalSettingsView())
                } header: { Text("Input") } footer: {
                    Text("The touchpad fills the space under the desktop in portrait: slide to move, tap to click, hold and slide to drag, two fingers to scroll or right-click.")
                }
                Section { NavigationLink("File Sharing", destination: DesktopFileSharingDestination()) }
                Section {
                    Toggle("Fast Image Transfer", isOn: Binding(get: { sharedCapture }, set: { value in
                        UserDefaults.standard.set(value, forKey: "LinuxRunnerGUISharedImages")
                        sharedCapture = value
                    }))
                    Button("Install or Repair Desktop Components") { action("install") }.disabled(LRRuntimeBridge.installationRunning())
                    NavigationLink("Desktop Logs", destination: DesktopLogsContent())
                    DisclosureGroup("Technical Details") {
                        LabeledContentRow("Display server", value: value("displayServer"))
                        LabeledContentRow("Drawn with", value: value("presenter"))
                        if let maximum = state["screenMaximumRefresh"] as? Int, maximum > 0 { LabeledContentRow("Screen refresh rate", value: "up to \(maximum) Hz") }
                        if let modes = state["screenModes"] as? [String], !modes.isEmpty { LabeledContentRow("Screen modes", value: modes.joined(separator: "\n")) }
                        if let detail = state["statusDetail"] as? String, !detail.isEmpty { Text(detail).font(.caption).foregroundColor(.secondary).textSelection(.enabled) }
                    }
                } header: { Text("Advanced") } footer: {
                    Text("Fast Image Transfer applies at the next desktop start. Turn it off only if the picture is wrong.")
                }
            }.navigationTitle("Desktop Settings").toolbar { Button("Done") { dismiss() } }
        }.navigationViewStyle(.stack).onAppear(perform: refresh).onReceive(tick) { _ in refresh() }
            .alert("\(pending == "restart" ? "Restart" : "Stop") Desktop?", isPresented: Binding(get: { pending != nil }, set: { if !$0 { pending = nil } })) {
                Button("Cancel", role: .cancel) { pending = nil }
                Button(pending == "restart" ? "Restart" : "Stop", role: .destructive) { let operation = pending; pending = nil; if let operation { action(operation) } }
            } message: { Text("Save your documents first. All apps in this desktop close; files and terminals stay.") }
    }
}
private struct LabeledContentRow: View {
    let title: String
    let value: String
    init(_ title: String, value: String) { self.title = title; self.value = value }
    var body: some View { HStack(alignment: .firstTextBaseline) { Text(title); Spacer(); Text(value).foregroundColor(.secondary).multilineTextAlignment(.trailing).textSelection(.enabled) } }
}
private struct DesktopLogsContent: View {
    @State private var entries: [[String: Any]] = []
    @State private var search = ""
    @State private var component = "All"
    @State private var severity = "All"
    @State private var loading = false
    @State private var failure: String?
    @State private var share: ExportItem?
    private var filtered: [[String: Any]] { entries.filter { entry in
        (component == "All" || entry["category"] as? String == component) &&
        (severity == "All" || entry["level"] as? String == severity) &&
        (search.isEmpty || (entry["message"] as? String ?? "").localizedCaseInsensitiveContains(search))
    } }
    private func refresh() {
        guard !loading else { return }; loading = true
        Task.detached {
            let records = LRRuntimeBridge.desktopDiagnosticEntries().compactMap { $0 as? [String: Any] }
            await MainActor.run { entries = records; loading = false }
        }
    }
    private func timestamp(_ entry: [String: Any]) -> String {
        let seconds = (entry["timestamp"] as? NSNumber)?.doubleValue ?? 0
        guard seconds > 0 else { return "" }
        let time = Date(timeIntervalSince1970: seconds).formatted(date: .omitted, time: .standard)
        return entry["file_time"] as? Bool == true ? "File of " + time : time
    }
    private func heading(_ entry: [String: Any]) -> String {
        [timestamp(entry), entry["level"] as? String ?? "", entry["category"] as? String ?? ""].filter { !$0.isEmpty }.joined(separator: " · ")
    }
    private var copiedText: String { filtered.map { "\(heading($0))\n\($0["message"] as? String ?? "")" }.joined(separator: "\n\n") }
    var body: some View {
        LRList {
            Section("Filters") {
                Picker("Component", selection: $component) { Text("All").tag("All"); ForEach(Array(Set(entries.compactMap { $0["category"] as? String })).sorted(), id: \.self) { Text($0).tag($0) } }
                Picker("Severity", selection: $severity) { Text("All").tag("All"); ForEach(["ERROR", "WARNING", "INFO", "DEBUG", "TRACE"], id: \.self) { Text($0).tag($0) } }
                if loading { HStack(spacing: 10) { ProgressView(); Text("Reading logs…").foregroundColor(.secondary) } }
            }
            Section("Entries") {
                ForEach(Array(filtered.enumerated()), id: \.offset) { _, entry in
                    VStack(alignment: .leading, spacing: 4) {
                        Text(heading(entry)).font(.caption).foregroundColor(.secondary)
                        Text(entry["message"] as? String ?? "").font(.system(.caption, design: .monospaced)).textSelection(.enabled)
                    }
                }
                if !loading && filtered.isEmpty { Text("Nothing here yet. Start the desktop, or refresh after a problem.").foregroundColor(.secondary) }
            }
            Section("Share") {
                Button("Copy Shown Entries") { UIPasteboard.general.string = copiedText }
                Button("Export Report…") {
                    Task.detached {
                        do { let url = try LRRuntimeBridge.exportFullDiagnosticBundle(); await MainActor.run { share = ExportItem(url: url) } }
                        catch { await MainActor.run { failure = error.localizedDescription } }
                    }
                }
                if let failure { Text(failure).foregroundColor(.lrWarning) }
            }
        }.navigationTitle("Desktop Logs").searchable(text: $search, prompt: "Search logs")
            .toolbar { Button(action: refresh) { Image(systemName: "arrow.clockwise") }.accessibilityLabel("Refresh") }.onAppear(perform: refresh)
            .sheet(item: $share) { ShareView(item: $0) }
    }
}
private struct DesktopLogsScreen: View {
    @Environment(\.dismiss) private var dismiss
    var body: some View { NavigationView { DesktopLogsContent().toolbar { Button("Done") { dismiss() } } }.navigationViewStyle(.stack) }
}

private struct DesktopPreferencesView: View {
    @State private var resolution = 3
    @AppStorage("LinuxRunnerDesktop.autoFullscreen") private var autoFullscreen = true
    @State private var metalPresentation = false
    private var key: String { "LinuxRunnerDesktop.resolution." + LRRuntimeBridge.activeRootName() }
    private func gesture(_ symbol: String, _ title: String, _ detail: String) -> some View {
        HStack(spacing: 12) {
            Image(systemName: symbol).foregroundColor(.accentColor).frame(width: 26)
            Text(title); Spacer(minLength: 12)
            Text(detail).foregroundColor(.secondary).multilineTextAlignment(.trailing)
        }
    }
    var body: some View { LRForm {
        Section {
            Picker("Resolution", selection: $resolution) { Text("640 × 480").tag(0); Text("800 × 600").tag(1); Text("1024 × 768").tag(2); Text("960 × 540 · Wide").tag(3); Text("Fit Screen").tag(4) }
            Toggle("Full Screen in Landscape", isOn: $autoFullscreen)
        } header: { Text("Display") } footer: { Text("A new resolution applies the next time the desktop starts.") }
        Section("Gestures") {
            gesture("hand.tap", "Tap", "Click")
            gesture("hand.point.up.left", "Long press", "Right-click")
            gesture("arrow.up.left.and.arrow.down.right", "Pinch", "Zoom")
            gesture("hand.draw", "Two fingers", "Scroll, or move the picture while zoomed")
        }
        Section {
            Toggle("Draw with Metal", isOn: $metalPresentation)
        } header: { Text("Experimental") } footer: { Text("Shows the desktop picture through the GPU. Applies when the desktop is opened again.") }
    }.navigationTitle("Display & Gestures").onAppear { resolution = LRRuntimeBridge.desktopResolutionIndex(); metalPresentation = LRRuntimeBridge.desktopMetalPresentationEnabled() }.onChange(of: resolution) { UserDefaults.standard.set($0, forKey: key) }.onChange(of: metalPresentation) { UserDefaults.standard.set($0, forKey: "LinuxRunnerDesktop.metalPresentation") } }
}
/// Graphics renderer for Linux applications, plus live evidence of what actually ran on the GPU.
// Folders the user picks in Files (iPhone, iCloud Drive, other providers or an
// external drive) appear in Linux at /mnt/<name>. Access is security-scoped and
// remembered with a bookmark; only folders picked here are reachable.
// Public host information only: no SSID entitlement, scan, probe or namespace.
@MainActor private final class HostNetworkStatus: ObservableObject {
    @Published var status = "Checking…"
    @Published var connection = "Unknown"
    @Published var details = ""
    @Published var addresses: [String] = []
    @Published var availableInterfaces: [String] = []
    private var monitor: NWPathMonitor?
    private var generation: UInt64 = 0
    func start() {
        guard monitor == nil else { refreshAddresses(); return }
        generation &+= 1; let generation = self.generation
        let monitor = NWPathMonitor(); self.monitor = monitor
        monitor.pathUpdateHandler = { [weak self] path in
            let names: [(NWInterface.InterfaceType, String)] = [(.wifi,"Wi-Fi"),(.cellular,"Cellular"),(.wiredEthernet,"Ethernet"),(.loopback,"Loopback"),(.other,"Other / VPN")]
            let used = names.filter { path.usesInterfaceType($0.0) }.map { $0.1 }.joined(separator: ", ")
            let state = path.status == .satisfied ? "Available" : path.status == .requiresConnection ? "Connection required" : "Unavailable"
            let interfaces = path.availableInterfaces.map { interface in "\(interface.name) · \(names.first(where: { $0.0 == interface.type })?.1 ?? "Other")" }.sorted()
            let details = "IPv4: \(path.supportsIPv4 ? "yes" : "no") · IPv6: \(path.supportsIPv6 ? "yes" : "no") · DNS: \(path.supportsDNS ? "yes" : "no")" + (path.isExpensive ? " · Metered" : "") + (path.isConstrained ? " · Low Data Mode" : "")
            DispatchQueue.main.async { [weak self] in
                guard let self = self, self.monitor != nil, self.generation == generation else { return }
                self.status = state; self.connection = used.isEmpty ? "None" : used
                self.details = details; self.availableInterfaces = interfaces; self.refreshAddresses()
            }
        }
        monitor.start(queue: DispatchQueue(label: "dev.linuxrunner.network-status"))
        refreshAddresses()
    }
    func stop() { generation &+= 1; monitor?.cancel(); monitor = nil }
    deinit { monitor?.cancel() }
    func refreshAddresses() {
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0 else { addresses = ["Not available"]; return }
        defer { freeifaddrs(list) }
        var result = Set<String>(), cursor = list
        while let entry = cursor {
            defer { cursor = entry.pointee.ifa_next }
            guard let name = entry.pointee.ifa_name, let address = entry.pointee.ifa_addr,
                  address.pointee.sa_family == UInt8(AF_INET) || address.pointee.sa_family == UInt8(AF_INET6) else { continue }
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            if getnameinfo(address, socklen_t(address.pointee.sa_len), &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 {
                result.insert("\(String(cString: name)): \(String(cString: host))")
            }
        }
        addresses = result.sorted()
    }
}
private struct NetworkDiagnosticsView: View {
    @StateObject private var network = HostNetworkStatus()
    var body: some View {
        LRList {
            Section {
                LabeledContentRow("Internet", value: network.status)
                LabeledContentRow("Through", value: network.connection)
                if !network.details.isEmpty { Text(network.details).font(.caption).foregroundColor(.secondary) }
            } header: { Text("Connection") } footer: { Text("Linux uses this device's own connection, including a VPN or an Ethernet adapter.") }
            Section {
                ForEach(network.addresses, id: \.self) { Text($0).font(.callout.monospaced()).textSelection(.enabled) }
                Button("Refresh", action: network.refreshAddresses)
            } header: { Text("Addresses") } footer: { Text("Shared with iOS and other apps. Hide them before you share a screenshot.") }
            Section("Interfaces") {
                ForEach(network.availableInterfaces, id: \.self) { Text($0).font(.callout) }
                if network.availableInterfaces.isEmpty { Text("None").foregroundColor(.secondary) }
            }
            Section {
                Text("iOS does not let apps scan for Wi-Fi networks or control network hardware directly, so tools that need this do not work in Linux.")
                    .font(.footnote).foregroundColor(.secondary)
            } header: { Text("Limits") }
        }.navigationTitle("Network").onAppear { network.start() }.onDisappear { network.stop() }
    }
}

// Linux programs' sound plays on the iPhone while a desktop or app session
// runs (PulseAudio in the session → loopback stream → AVAudioEngine).
// What external devices reach Linux, detected live through public iOS APIs.
// iOS gives apps no raw USB access, so each category says which path it uses.
private struct DevicesView: View {
    private struct Row: Identifiable { let id = UUID(); let name: String; let symbol: String; let detected: String; let linux: String; let works: Bool; let connected: Bool }
    @State private var rows: [Row] = []
    @State private var input: [String: Any] = [:]
    @AppStorage("LinuxRunnerInput.mouseMode") private var mouseMode = "auto"
    @AppStorage("LinuxRunnerDesktop.externalDisplay") private var externalOutput = true
    @State private var wirelessHelp = false
    @State private var selected: Row?
    private let timer = Timer.publish(every: 2, on: .main, in: .common).autoconnect()
    private func tile(_ row: Row) -> some View {
        Button { selected = row } label: {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    LRIconTile(symbol: row.symbol, tint: row.works ? .primary : .secondary, size: 34)
                    Spacer()
                    if row.connected { Circle().fill(LR.good).frame(width: 8, height: 8) }
                }
                Text(row.name).font(.subheadline.weight(.semibold)).foregroundColor(.primary).lineLimit(2).multilineTextAlignment(.leading)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
                HStack(spacing: 6) {
                    LRStatusPill(text: row.works ? "Works" : "Not yet", color: row.works ? .lrGood : .secondary)
                    Text(row.detected).font(.caption2).foregroundColor(.secondary).lineLimit(1)
                }
            }
            .padding(12).frame(maxWidth: .infinity, minHeight: 128, alignment: .topLeading)
            .background(RoundedRectangle(cornerRadius: 20, style: .continuous).fill(LR.surface))
        }.buttonStyle(HomeTileStyle())
    }
    var body: some View {
        ScrollView {
            VStack(spacing: 16) {
                // Connected and supported devices; tap one for what Linux can do with it.
                let pairs = stride(from: 0, to: rows.count, by: 2).map { Array(rows[$0..<min($0 + 2, rows.count)]) }
                VStack(spacing: 12) {
                    ForEach(pairs.indices, id: \.self) { index in
                        HStack(spacing: 12) {
                            ForEach(pairs[index]) { tile($0) }
                            if pairs[index].count == 1 { Color.clear.frame(maxWidth: .infinity) }
                        }
                    }
                }

                LRCard(title: "Development Boards", symbol: "memorychip") {
                    VStack(spacing: 6) {
                        NavigationLink(destination: BluetoothSerialView()) { LRNavRow(title: "Bluetooth Serial", subtitle: "ESP32, Arduino BLE → /dev/ttyBLE", symbol: "dot.radiowaves.left.and.right") }
                        Divider()
                        NavigationLink(destination: USBSerialView()) { LRNavRow(title: "USB Serial Adapter", subtitle: "Pico, ESP32-S3, Leonardo → /dev/ttyMIDI", symbol: "cable.connector") }
                        Divider()
                        NavigationLink(destination: EmbeddedCompatibilityView()) { LRNavRow(title: "What Works", subtitle: "Embedded development on iPhone", symbol: "checklist") }
                    }.buttonStyle(.plain)
                }

                LRCard(title: "Mouse & Pointer", symbol: "cursorarrow.rays") {
                    LRChoiceList(choices: [
                        LRChoice(id: "auto", title: "Automatic", subtitle: "Pointer mode when a mouse or AssistiveTouch is active", symbol: "wand.and.stars"),
                        LRChoice(id: "touch", title: "Touch Gestures", subtitle: "Tap to click, long press to right-click", symbol: "hand.tap"),
                        LRChoice(id: "pointer", title: "Mouse Pointer", subtitle: "Clicks at the pointer; drag and double-click", symbol: "cursorarrow"),
                    ], selection: $mouseMode)
                    LRMoreInfo(title: "Live input") {
                        ForEach(inputLines, id: \.self) { line in Text(line).font(.caption.monospaced()) }
                        Text("Open the desktop, use the mouse, then return here to see which events iOS delivered.")
                    }
                }

                LRCard(title: "External Display", symbol: "tv") {
                    Toggle("Use a Connected Display", isOn: $externalOutput).font(.subheadline)
                    Button { wirelessHelp = true } label: { Label("Connect with AirPlay", systemImage: "airplayvideo") }.font(.subheadline.weight(.semibold))
                    LRMoreInfo {
                        Text("A USB-C or AirPlay display shows the desktop in its own window while input stays on this device. Choose Desktop → Use This Device as Trackpad for a separate display; mirroring alone shows the same screen on both.")
                        Text("Resolution is chosen when a desktop starts: restart it with Fit Screen for a new monitor. Software rendering is limited to 1600 × 1200.")
                        Text("Linux cannot control raw USB devices; devices iOS supports work through the interfaces above.")
                    }
                }
            }
            .padding(.horizontal, 20).padding(.vertical, 12).padding(.bottom, 96)
        }
        .background(LR.background.ignoresSafeArea())
        .navigationTitle("Devices").navigationBarTitleDisplayMode(.inline)
        .onAppear(perform: refresh).onReceive(timer) { _ in refresh() }
        .alert(selected?.name ?? "", isPresented: Binding(get: { selected != nil }, set: { if !$0 { selected = nil } })) {
            Button("OK", role: .cancel) { selected = nil }
        } message: { Text(selected.map { "\($0.detected)\n\n\($0.linux)" } ?? "") }
        .alert("Wireless Linux Desktop", isPresented: $wirelessHelp) {
            Button("OK", role: .cancel) { }
        } message: {
            Text("Join the same Wi-Fi as the Apple TV, AirPlay TV or Mac. In Control Center, tap Screen Mirroring and choose it, then open the Linux desktop. If it only mirrors this screen, choose Desktop → Wireless Display → Use Full-Screen Desktop. Miracast receivers do not work.")
        }
    }
    private var inputLines: [String] {
        var lines = ["pointer mode: \(input["pointer_mode"] ?? "?")", "AssistiveTouch: \((input["assistive_touch"] as? Bool ?? false) ? "on" : "off")",
                     "GameController mice: \(input["gc_mice"] ?? "none")", "latency (event → X11): \(input["latency_ms"] ?? "none")"]
        if let counts = input["counts"] as? [String: NSNumber] { lines += counts.keys.sorted().map { "\($0): \(counts[$0]!)" } }
        return lines
    }
    private func refresh() {
        input = LRRuntimeBridge.inputDiagnostics() as? [String: Any] ?? [:]
        let folders = LRRuntimeBridge.sharedFolders()
        let available = folders.filter { $0["available"] == "yes" }.count
        let outputs = AVAudioSession.sharedInstance().currentRoute.outputs.map { $0.portName }.joined(separator: ", ")
        let controllers = GCController.controllers().map { $0.vendorName ?? "Controller" }
        let keyboard = GCKeyboard.coalesced != nil, mouse = !GCMouse.mice().isEmpty
        rows = [
            Row(name: "Keyboard", symbol: "keyboard", detected: keyboard ? "Connected" : "None", linux: "Key presses from USB and Bluetooth keyboards go to the Linux desktop and terminal.", works: true, connected: keyboard),
            Row(name: "Mouse & Trackpad", symbol: "computermouse", detected: mouse ? "Connected" : "None", linux: "Pointer, clicks and scrolling on the desktop through iOS pointer events. On iPhone, iOS provides a pointer through AssistiveTouch.", works: true, connected: mouse),
            Row(name: "Drives & Folders", symbol: "externaldrive", detected: folders.isEmpty ? "None shared" : "\(available) of \(folders.count)", linux: "Folders you share in File Sharing (on a drive, iCloud or On My iPhone) appear in Linux at /mnt/<name>.", works: true, connected: available > 0),
            Row(name: "Audio Output", symbol: "hifispeaker", detected: outputs.isEmpty ? "None" : outputs, linux: "Linux sound plays through whatever iOS uses, including USB audio interfaces and headphones.", works: true, connected: !outputs.isEmpty),
            Row(name: "Microphone", symbol: "mic", detected: "—", linux: "Linux programs cannot record audio in this version.", works: false, connected: false),
            Row(name: "Game Controllers", symbol: "gamecontroller", detected: controllers.isEmpty ? "None" : controllers.joined(separator: ", "), linux: "Detected by iOS, but not yet passed to Linux programs as joysticks.", works: false, connected: !controllers.isEmpty),
            Row(name: "USB Serial & Raw USB", symbol: "cable.connector", detected: "—", linux: "iOS gives apps no USB host access to CH340, CP210x or FTDI chips. Use a USB Serial Adapter (USB MIDI), Bluetooth Serial or Wi-Fi instead.", works: false, connected: false),
        ]
    }
}

// Terminal & Keyboard in LinuxRunner's own design, over the same stored
// terminal preferences the terminal reads (UserPreferences).
// Native screens opened from Objective-C (the terminal's settings button and
// Command-comma), replacing the inherited Linux iOS Kit settings storyboard.
@objc(LRNativeScreens) final class LRNativeScreens: NSObject {
    @objc static func terminalSettings() -> UIViewController {
        let host = UIHostingController(rootView: NavigationView { TerminalSettingsView() }.navigationViewStyle(.stack))
        host.modalPresentationStyle = .formSheet
        return host
    }
}

// Open-source components and their licenses (native; replaces the inherited
// About storyboard). Bundled notice files are shown verbatim.
private struct NoticesView: View {
    @Environment(\.dismiss) private var dismiss
    private let components: [(String, String)] = [
        ("iSH", "LinuxRunner's runtime is derived from iSH. GNU GPL version 3 (contributions after 0e3a4144 also GPL version 2), with the iSH App Store terms in LICENSE.IOS."),
        ("ios-linuxkit (Rui Carmo)", "LinuxRunner's direct upstream, itself derived from iSH. Same licence terms as iSH."),
        ("Linux kernel headers", "GNU GPL version 2 with the Linux syscall note."),
        ("xterm.js, hterm, ghostty-web", "Terminal frontends: MIT (xterm.js), BSD 3-Clause (hterm, The Chromium OS Authors), ghostty-web (see project notices)."),
        ("Fira Code and JetBrains Mono (Nerd Fonts)", "SIL Open Font License 1.1."),
        ("Alpine Linux minirootfs 3.24.2 (bundled)", "BusyBox, apk-tools, alpine-baselayout, scanelf: GPL-2.0; musl: MIT; OpenSSL: Apache-2.0; zlib: Zlib; ca-certificates: MPL-2.0 and MIT. Source: Alpine aports."),
        ("libarchive", "BSD 2-Clause License."),
        ("glslang and SPIRV-Cross", "BSD 3-Clause / Apache 2.0 (see their notices below)."),
        ("Mesa (guest graphics, installed from Debian)", "MIT License."),
        ("Debian and Alpine packages", "Installed from the distributions' official repositories under each package's own license (/usr/share/doc/<package>/copyright in Linux)."),
    ]
    private var bundled: [(String, String)] {
        guard let support = Bundle.main.url(forResource: "GUISupport", withExtension: "bundle") else { return [] }
        return ["gpu-bridge-notice.txt", "shader-compiler-notices.txt", "mesa-demos-notice.txt", "terminal-notices.txt"].compactMap { name in
            (try? String(contentsOf: support.appendingPathComponent(name))).map { (name, $0) }
        }
    }
    var body: some View {
        NavigationView {
            LRList {
                Section { ForEach(components, id: \.0) { item in VStack(alignment: .leading, spacing: 4) { Text(item.0).font(.headline); Text(item.1).font(.footnote).foregroundStyle(.secondary) } } }
                ForEach(bundled, id: \.0) { item in Section(item.0) { Text(item.1).font(.caption.monospaced()).textSelection(.enabled) } }
            }
            .navigationTitle("Notices & Credits")
            .toolbar { Button("Done") { dismiss() } }
        }.navigationViewStyle(.stack)
    }
}

private struct TerminalSettingsView: View {
    private let prefs = UserPreferences.shared()
    @State private var fontSize = 12.0
    @State private var cursor = 0
    @State private var blink = true
    @State private var scheme = 0
    @State private var capsLock = 0
    @State private var optionEscape = false
    @State private var backtickEscape = false
    @State private var controlSpace = false
    @State private var hideExtraKeys = false
    @AppStorage("LinuxRunnerTerminal.sharpness") private var sharpness = "sharp"
    var body: some View {
        LRForm {
            Section {
                Picker("Text Sharpness", selection: $sharpness) { Text("Sharp").tag("sharp"); Text("Balanced").tag("balanced"); Text("Battery Saver").tag("battery") }
                    // Re-sending a preference makes open terminals apply the new density now.
                    .onChange(of: sharpness) { _ in prefs.fontSize = prefs.fontSize }
            } footer: { Text("Sharp draws terminal text at the screen's full resolution. Battery Saver uses one pixel per point, as earlier versions did on iPhone: lighter, but blurry on Retina screens.") }
            Section("Appearance") {
                Stepper(value: $fontSize, in: 8...32, step: 1) { HStack { Text("Font Size"); Spacer(); Text("\(Int(fontSize)) pt").foregroundStyle(.secondary) } }
                    .onChange(of: fontSize) { prefs.fontSize = NSNumber(value: $0) }
                Picker("Cursor", selection: $cursor) { Text("Block").tag(0); Text("Bar").tag(1); Text("Underline").tag(2) }
                    .onChange(of: cursor) { if let v = CursorStyle(rawValue: $0) { prefs.cursorStyle = v } }
                Toggle("Blinking Cursor", isOn: $blink).onChange(of: blink) { prefs.blinkCursor = $0 }
                Picker("Colors", selection: $scheme) { Text("Match System").tag(0); Text("Light").tag(1); Text("Dark").tag(2) }
                    .onChange(of: scheme) { prefs.colorScheme = .init(rawValue: $0) ?? prefs.colorScheme }
            }
            Section {
                Picker("Caps Lock", selection: $capsLock) { Text("Caps Lock").tag(0); Text("Control").tag(1); Text("Escape").tag(2) }
                    .onChange(of: capsLock) { if let v = CapsLockMapping(rawValue: $0) { prefs.capsLockMapping = v } }
                Toggle("Option Sends Escape", isOn: $optionEscape).onChange(of: optionEscape) { prefs.optionMapping = $0 ? OptionMapEsc : OptionMapNone }
                Toggle("Backtick Sends Escape", isOn: $backtickEscape).onChange(of: backtickEscape) { prefs.backtickMapEscape = $0 }
                Toggle("Ctrl-Space Goes to Linux", isOn: $controlSpace).onChange(of: controlSpace) { prefs.overrideControlSpace = $0 }
                Toggle("Hide Extra Keys with Hardware Keyboard", isOn: $hideExtraKeys).onChange(of: hideExtraKeys) { prefs.hideExtraKeysWithExternalKeyboard = $0 }
            } header: { Text("Keyboard") } footer: { Text("The terminal's key bar provides Esc, Tab, Ctrl, Alt and arrow keys on screen. Changes apply to open terminals.") }
        }
        .navigationTitle("Terminal & Keyboard")
        .onAppear {
            fontSize = prefs.fontSize.doubleValue; cursor = prefs.cursorStyle.rawValue; blink = prefs.blinkCursor; scheme = prefs.colorScheme.rawValue
            capsLock = prefs.capsLockMapping.rawValue; optionEscape = prefs.optionMapping == OptionMapEsc; backtickEscape = prefs.backtickMapEscape
            controlSpace = prefs.overrideControlSpace; hideExtraKeys = prefs.hideExtraKeysWithExternalKeyboard
        }
    }
}

private struct AudioSettingsView: View {
    @AppStorage("LinuxRunnerAudio.enabled") private var enabled = true
    @State private var audio: [String: Any] = [:]
    private let timer = Timer.publish(every: 1, on: .main, in: .common).autoconnect()
    var body: some View {
        LRList {
            Section {
                Toggle("Linux Sound", isOn: $enabled)
            } footer: { Text("Plays sound from Linux programs (browsers, media players, games) through the iPhone, mixed with other apps. Applies to the next desktop or app session. Sound stops while LinuxRunner is in the background.") }
            Section("Current Session") {
                valueRow("Status", value: audio["state"] as? String ?? "No running session")
                if let played = audio["played_ms"] as? Int, played > 0 {
                    valueRow("Played", value: String(format: "%.1f s", Double(played) / 1000))
                    valueRow("Dropped to keep latency low", value: String(format: "%.1f s", Double(audio["dropped_ms"] as? Int ?? 0) / 1000))
                    valueRow("Underruns", value: "\(audio["underruns"] as? Int ?? 0)")
                }
                if let error = audio["last_error"] as? String, !error.isEmpty { Text(error).font(.footnote).foregroundStyle(.lrWarning) }
            }
            Section("Microphone") { Text("Not available yet: Linux programs cannot record from the iPhone microphone in this version.").font(.footnote).foregroundStyle(.secondary) }
        }
        .navigationTitle("Audio")
        .onAppear(perform: refresh).onReceive(timer) { _ in refresh() }
    }
    private func valueRow(_ title: String, value: String) -> some View { HStack { Text(title); Spacer(); Text(value).foregroundStyle(.secondary).multilineTextAlignment(.trailing) } }
    private func refresh() { audio = LRRuntimeBridge.desktopSessionSummary()["audio"] as? [String: Any] ?? [:] }
}

private struct DesktopEnvironmentView: View {
    @AppStorage private var environment: String
    @AppStorage private var hyprlandEffects: String
    init() {
        let key = "LinuxRunnerDesktop.environment." + LRRuntimeBridge.activeRootName()
        let previous = LRRuntimeBridge.activeEnvironmentIsDebian() && !LRRuntimeBridge.activeEnvironmentIsKali() && !LRRuntimeBridge.activeEnvironmentIsUbuntu() ? UserDefaults.standard.string(forKey: "LinuxRunnerDesktop.environment") : nil
        _environment = AppStorage(wrappedValue: previous ?? "linuxrunner", key)
        _hyprlandEffects = AppStorage(wrappedValue: "visual", "LinuxRunnerDesktop.hyprland.effects." + LRRuntimeBridge.activeRootName())
    }
    @State private var installed: [String: Bool] = [:]
    @State private var wayfireDisplayReady = LRRuntimeBridge.wayfireBridgeDependenciesInstalled()
    @State private var installing: String?
    @State private var progress: String?
    @State private var failure: String?
    @State private var pendingInstall: DesktopOption?
    private let distro = DesktopCatalog.activeDistribution()
    // Only desktops this distribution can install and start are listed.
    private var options: [DesktopOption] { DesktopCatalog.offered(distro) }
    private var current: DesktopOption { options.first { $0.id == environment } ?? DesktopCatalog.option("linuxrunner") }
    private func isInstalled(_ id: String) -> Bool { installed[id] ?? DesktopCatalog.isInstalled(id) }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                hero
                Text("Available on \(DesktopCatalog.distributionName(distro))".uppercased())
                    .font(.caption.weight(.semibold)).foregroundColor(.secondary).padding(.horizontal, 4)
                VStack(spacing: 10) {
                    ForEach(options) { option in
                        DesktopChoiceCard(option: display(option), distro: distro, selected: current.id == option.id,
                                          installed: isInstalled(option.id), progress: installing == option.id ? (progress ?? "Starting") : nil,
                                          enabled: installing == nil && (isInstalled(option.id) || LRRuntimeBridge.isRunning())) { choose(option) }
                    }
                }
                if current.id == "hyprland" { hyprlandEffectsCard }
                if current.id == "wayfire" && isInstalled("wayfire") && !wayfireDisplayReady && ["debian", "arch", "fedora"].contains(distro) {
                    Button { install(DesktopCatalog.option("wayfire")) } label: {
                        Label(installing == "wayfire" ? "Installing…" : "Install Wayfire display components", systemImage: "display.and.arrow.down")
                            .frame(maxWidth: .infinity).padding(12)
                            .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(LR.surface))
                    }.disabled(installing != nil || !LRRuntimeBridge.isRunning())
                }
                if let failure {
                    Label(failure, systemImage: "exclamationmark.triangle.fill").font(.footnote).foregroundColor(.lrWarning)
                        .padding(12).frame(maxWidth: .infinity, alignment: .leading)
                        .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(LR.warning.opacity(0.12)))
                }
                Text(LRRuntimeBridge.isRunning()
                     ? "Applies to the next desktop start; stop a running desktop first to switch. Desktops install from \(DesktopCatalog.distributionName(distro))'s own packages (network needed once). The LinuxRunner Desktop always stays installed as the fallback."
                     : "Start Linux to install a desktop. Installed desktops can be selected now and apply to the next desktop start.")
                    .font(.footnote).foregroundColor(.secondary).padding(.horizontal, 4)
            }
            .padding(16)
        }
        .background(LR.background.ignoresSafeArea())
        .navigationTitle("Desktop Environment")
        .onAppear(perform: refresh)
        .confirmationDialog(pendingInstall.map { "Install \($0.title)?" } ?? "", isPresented: Binding(get: { pendingInstall != nil }, set: { if !$0 { pendingInstall = nil } }), titleVisibility: .visible) {
            if let option = pendingInstall { Button("Install \(option.title)") { install(option) } }
            Button("Cancel", role: .cancel) { pendingInstall = nil }
        } message: { Text("Downloads \(pendingInstall?.title ?? "the desktop") from \(DesktopCatalog.distributionName(distro))'s packages and selects it for the next desktop start.") }
    }

    private var hero: some View {
        HStack(spacing: 16) {
            DesktopBadge(desktopID: current.id, size: 64)
            VStack(alignment: .leading, spacing: 4) {
                Text("Open Desktop starts").font(.caption.weight(.semibold)).foregroundColor(.secondary)
                Text(display(current).title).font(.title3.weight(.bold)).foregroundColor(.primary)
                HStack(spacing: 6) {
                    DistroBadge(distributionID: distro, size: 18)
                    Text(DesktopCatalog.distributionName(distro)).font(.caption).foregroundColor(.secondary)
                    if (LRRuntimeBridge.gpuStatus() as? [String: Any])?["device"] as? Bool == true {
                        StatusChip(text: "GPU", color: .lrGood)
                    }
                }
            }
            Spacer()
        }
        .padding(16)
        .background(RoundedRectangle(cornerRadius: 20, style: .continuous)
            .fill(LR.surface))
    }

    private var hyprlandEffectsCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Hyprland effects").font(.subheadline.weight(.semibold))
            Picker("Effects", selection: $hyprlandEffects) {
                Text("Performance").tag("performance"); Text("Balanced").tag("balanced"); Text("Visual").tag("visual")
            }.pickerStyle(.segmented)
            Text("Applies next session. Performance turns effects off; Balanced adds light shadows and animations; Visual adds blur. Software rendering always turns effects off. Your other Hyprland settings are kept.")
                .font(.caption).foregroundColor(.secondary)
        }
        .padding(14)
        .background(RoundedRectangle(cornerRadius: 20, style: .continuous).fill(LR.surface))
    }

    /// Distribution-specific wording for the same desktop.
    private func display(_ option: DesktopOption) -> DesktopOption {
        switch (option.id, distro) {
        case ("linuxrunner", "arch"):
            return DesktopOption(id: option.id, title: option.title, detail: "Openbox with the LXQt panel and PCManFM-Qt. Fastest start and lowest memory use.", experimental: false, lightweight: true)
        case ("xfce", "kali"):
            return DesktopOption(id: option.id, title: "Kali Desktop (Xfce)", detail: "Kali's own desktop (kali-desktop-xfce) with the Kali menu, themes and wallpaper.", experimental: false, lightweight: false)
        case ("gnome", "ubuntu") where LRRuntimeBridge.activeFlavor() == "zorin":
            return DesktopOption(id: option.id, title: "Zorin Desktop", detail: "Zorin OS's own desktop: GNOME Shell with the Zorin menu, taskbar, desktop icons, tiling and Zorin themes. Requires a regular user and substantial memory.", experimental: true, lightweight: false)
        case ("xfce", _):
            return DesktopOption(id: option.id, title: option.title, detail: "The Xfce desktop from your distribution: panel, Whisker-style menu, Thunar file manager and settings. Light and familiar.", experimental: false, lightweight: true)
        case ("plasma", "arch"), ("plasma", "fedora"):
            return DesktopOption(id: option.id, title: option.title, detail: "KDE Plasma Wayland: KWin, Plasma panel, Dolphin, Konsole and System Settings. Needs a regular Linux user and the most memory.", experimental: true, lightweight: false)
        default: return option
        }
    }

    private func refresh() {
        var state: [String: Bool] = [:]
        for option in options { state[option.id] = DesktopCatalog.isInstalled(option.id) }
        installed = state
        wayfireDisplayReady = LRRuntimeBridge.wayfireBridgeDependenciesInstalled()
        if !options.contains(where: { $0.id == environment }) { environment = "linuxrunner" }
    }

    private func choose(_ option: DesktopOption) {
        failure = nil
        if isInstalled(option.id) { withAnimation(.easeInOut(duration: 0.2)) { environment = option.id } }
        else { pendingInstall = option }
    }

    private func install(_ option: DesktopOption) {
        pendingInstall = nil
        guard let installer = DesktopCatalog.installer(option.id) else { environment = option.id; return }
        failure = nil; installing = option.id; progress = "Starting"
        installer({ progress = $0 }) { error in
            installing = nil; progress = nil
            refresh()
            if let error { failure = error.localizedDescription }
            else if isInstalled(option.id) { withAnimation { environment = option.id } }
        }
    }
}
private struct GraphicsSettingsView: View {
    @AppStorage("LinuxRunnerGraphics.mode") private var mode = "mesa-metal-resident"
    @State private var gpuMode = LRRuntimeBridge.gpuMode()
    @State private var gpu = LRRuntimeBridge.gpuStatus() as? [String: Any] ?? [:]
    @State private var vulkan = LRRuntimeBridge.vulkanEnabled()
    @State private var vulkanInstall: String?
    @State private var vulkanFailure: String?
    @AppStorage("LinuxRunner.developerMode") private var developerMode = false
    @State private var summary: [String: Any] = [:]
    private let refresh = Timer.publish(every: 2, on: .main, in: .common).autoconnect()
    private var processes: [[String: String]] { (summary["processes"] as? [[String: String]]) ?? [] }
    private var deviceActive: Bool { gpu["device"] as? Bool ?? false }
    /// "Apple A17 Pro GPU" from ANGLE's renderer string; the raw detail otherwise.
    private var chipName: String? {
        let detail = gpu["detail"] as? String ?? ""
        guard let range = detail.range(of: #"Renderer: ([^,)]+)"#, options: .regularExpression) else { return nil }
        return String(detail[range]).replacingOccurrences(of: "Renderer: ", with: "")
    }
    private var restartNeeded: Bool { (gpu["restartNeeded"] as? Bool ?? false) || (gpuMode != "metal" && gpuMode != "automatic" && deviceActive) }
    var body: some View {
        ScrollView {
            VStack(spacing: 16) {
                // Status at a glance.
                HStack(spacing: 14) {
                    LRIconTile(symbol: deviceActive ? "bolt.fill" : "cube.transparent", tint: deviceActive ? .lrGood : .secondary, size: 56)
                    VStack(alignment: .leading, spacing: 4) {
                        let running = LRRuntimeBridge.isRunning()
                        Text(deviceActive ? "Metal GPU Active" : running ? "Software Rendering" : "Linux Not Running").font(.title3.weight(.bold))
                        Text(chipName ?? (deviceActive ? "virtual GPU through ANGLE" : running ? "Linux graphics run on the CPU" : "The GPU starts together with Linux")).font(.subheadline).foregroundStyle(.secondary).lineLimit(2)
                        HStack(spacing: 6) {
                            if deviceActive { LRStatusPill(text: "virgl", color: .secondary); LRStatusPill(text: "ANGLE", color: .secondary); LRStatusPill(text: "Experimental", color: .lrWarning) }
                            else if running { LRStatusPill(text: "Mesa", color: .secondary) }
                        }
                    }
                    Spacer(minLength: 0)
                }
                .padding(16).frame(maxWidth: .infinity, alignment: .leading)
                .background(RoundedRectangle(cornerRadius: 20, style: .continuous).fill(LR.surface))

                if LRRuntimeBridge.virglCompiledIn() {
                    LRCard(title: "Linux GPU", symbol: "bolt.square.fill", value: ["automatic": "Automatic", "metal": "Metal", "software": "Software"][gpuMode]) {
                        LRChoiceList(choices: [
                            LRChoice(id: "automatic", title: "Automatic", subtitle: "Metal GPU when it starts; software otherwise", symbol: "wand.and.stars"),
                            LRChoice(id: "metal", title: "Metal GPU", subtitle: "Virtual GPU on the iPhone's graphics chip", symbol: "bolt.fill"),
                            LRChoice(id: "software", title: "Software", subtitle: "CPU only; most compatible, slowest", symbol: "cpu"),
                        ], selection: $gpuMode)
                        .onChange(of: gpuMode) { LRRuntimeBridge.setGPUMode($0); gpu = LRRuntimeBridge.gpuStatus() as? [String: Any] ?? [:] }
                        if restartNeeded { Label("Takes effect after LinuxRunner restarts", systemImage: "arrow.clockwise.circle.fill").font(.footnote.weight(.medium)).foregroundColor(.lrWarning) }
                        LRMoreInfo {
                            Text("Linux gets a virtual GPU through Mesa's virgl driver, translated to Metal by ANGLE. Desktops, Hyprland, Plasma and SteamOS composite with it; each application picks its own renderer below. If the GPU does not start, LinuxRunner uses software and says why.")
                            if let detail = gpu["detail"] as? String, !detail.isEmpty { Text(detail).font(.caption.monospaced()).textSelection(.enabled) }
                        }
                    }
                }

                if LRRuntimeBridge.virglCompiledIn() {
                    LRCard(title: "Vulkan", symbol: "cube.transparent.fill",
                           value: !Self.vulkanDistribution ? "Not for this distribution" : !LRRuntimeBridge.vulkanCompiledIn() ? "Unavailable" : LRRuntimeBridge.vulkanActive() ? "Active" : vulkan ? "On" : "Off") {
                      if !Self.vulkanDistribution {
                        Text("Works on Arch Linux ARM, Manjaro, Fedora, openSUSE and NixOS. Apps on this distribution use GPU (Metal) below.")
                            .font(.footnote).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                      } else if !LRRuntimeBridge.vulkanCompiledIn() {
                        Text("This installation has no Vulkan driver (Frameworks/KosmicKrisp.framework). If you re-signed the app, keep its frameworks when signing.")
                            .font(.footnote).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                      } else {
                        Toggle(isOn: $vulkan) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text("Vulkan for Linux").font(.body.weight(.semibold))
                                Text("Venus on KosmicKrisp (Metal 4). Experimental").font(.footnote).foregroundStyle(.secondary)
                            }
                        }
                        .onChange(of: vulkan) { LRRuntimeBridge.setVulkanEnabled($0) }
                        if vulkan != LRRuntimeBridge.vulkanActive() { Label("Takes effect after LinuxRunner restarts", systemImage: "arrow.clockwise.circle.fill").font(.footnote.weight(.medium)).foregroundColor(.lrWarning) }
                        let status = LRRuntimeBridge.vulkanStatus()
                        if !status.isEmpty { Text(status).font(.footnote).foregroundStyle(.secondary) }
                        if let vulkanInstall { Label(vulkanInstall, systemImage: "arrow.down.circle").font(.footnote) }
                        if let vulkanFailure { Label(vulkanFailure, systemImage: "exclamationmark.triangle.fill").font(.footnote).foregroundColor(.lrWarning) }
                        LRMoreInfo {
                            Text("Gives Linux apps Vulkan on the iPhone GPU, and OpenGL 4.6 when Vulkan (Zink) is chosen below. Needs iOS 26 and an A14 chip or later. Tested on a Mac; iPhone results are still being collected. If it does not start, OpenGL keeps working.")
                        }
                      }
                    }
                }

                LRCard(title: "Applications", symbol: "square.stack.3d.up.fill", value: mode == "mesa" ? "Software" : mode == "zink" ? "Vulkan" : "GPU") {
                    LRChoiceList(choices: [
                        LRChoice(id: "mesa-metal-resident", title: "GPU (Metal)", subtitle: "OpenGL draws run on the GPU; recommended", symbol: "bolt.fill"),
                    ] + ((LRRuntimeBridge.vulkanActive() && Self.vulkanDistribution) || mode == "zink" ? [LRChoice(id: "zink", title: "Vulkan (Zink)", subtitle: "OpenGL 4.6 through Vulkan on the GPU; experimental", symbol: "cube.transparent.fill")] : []) + [
                        LRChoice(id: "mesa", title: "Software (Mesa)", subtitle: "Every draw on the CPU; for troubleshooting", symbol: "cpu"),
                    ] + (developerMode || mode == "mesa-metal-verify" ? [LRChoice(id: "mesa-metal-verify", title: "Metal Verification", subtitle: "Compares each draw with Mesa; diagnostics only", symbol: "checkmark.seal")] : []),
                    selection: $mode)
                    .onChange(of: mode) { if $0 == "zink" { installVulkanDriver() } }
                    LRMoreInfo { Text(description + " Applies to the next desktop start and to applications opened from LinuxRunner; browsers keep software rendering.") }
                }

                LRCard(title: "Live", symbol: "waveform.path.ecg", value: summary["session"] as? Bool == true ? "Desktop running" : "Idle") {
                    if summary["session"] as? Bool == true {
                        Label(routingText, systemImage: "dot.radiowaves.left.and.right").font(.subheadline)
                    } else {
                        Text("Start a desktop to see which renderer it uses.").font(.subheadline).foregroundStyle(.secondary)
                    }
                    ForEach(processes.indices, id: \.self) { index in
                        ProcessGraphicsRow(values: processes[index])
                            .padding(10).background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(LR.raised))
                    }
                }
            }
            .padding(.horizontal, 20).padding(.vertical, 12).padding(.bottom, 96)
        }
        .background(LR.background.ignoresSafeArea())
        .navigationTitle("Graphics").navigationBarTitleDisplayMode(.inline)
        .onAppear { summary = LRRuntimeBridge.graphicsSummary(); gpu = LRRuntimeBridge.gpuStatus() as? [String: Any] ?? [:] }
        .onReceive(refresh) { _ in summary = LRRuntimeBridge.graphicsSummary() }
    }
    /// Distributions whose Mesa ran Vulkan (Venus) and Zink on LinuxRunner (Mac
    /// fixtures, docs/development/ZINK_DISTROS_20261129.md). Debian 13's Mesa
    /// crashes in Zink; the others are untested.
    static var vulkanDistribution: Bool { ["arch", "manjaro", "fedora", "opensuse", "nixos"].contains(DesktopCatalog.activeDistribution()) }
    /// Zink needs the distribution's Venus driver; installed once, on choosing it.
    private func installVulkanDriver() {
        guard vulkanInstall == nil else { return }
        vulkanFailure = nil; vulkanInstall = "Installing the Vulkan driver"
        LRRuntimeBridge.installDesktop("vulkan", progress: { vulkanInstall = $0 }) { error in
            vulkanInstall = nil
            if let error { vulkanFailure = "Vulkan driver: " + error.localizedDescription }
        }
    }
    private var description: String {
        switch mode {
        case "zink": return "OpenGL applications use the distribution's Mesa through Zink on Venus Vulkan, drawn by the iPhone GPU through KosmicKrisp. Falls back to GPU (Metal) when Vulkan is off or the driver is missing."
        case "mesa-metal-resident": return "Supported OpenGL draws run on the iPhone GPU through Metal, with images kept on the GPU between draws. Unsupported operations fall back to software Mesa. Tested on Mac with Blender; device results are still being collected."
        case "mesa-metal-verify": return "Development diagnostics: every Metal draw is compared with Mesa. Much slower; use only to investigate rendering differences."
        default: return "All Linux graphics are rendered by Mesa on the CPU. Most compatible; slowest for 3D applications."
        }
    }
    private var routingText: String {
        guard let line = summary["routing"] as? String else { return "Waiting for the session to report its renderer…" }
        let fields = Dictionary(uniqueKeysWithValues: line.split(separator: " ").compactMap { part -> (String, String)? in
            let pair = part.split(separator: "=", maxSplits: 1); return pair.count == 2 ? (String(pair[0]), String(pair[1])) : nil })
        let active = fields["active"] ?? "?"
        if let reason = fields["reason"] { return "Requested \(fields["requested"] ?? "?"), using software: " + reason.replacingOccurrences(of: "-", with: " ") }
        return active == "mesa" ? "Applications render in software (Mesa)" : (active == "mesa-metal-resident" ? "Applications draw on the Metal GPU" : "Metal verification running")
    }
}
private struct ProcessGraphicsRow: View {
    let values: [String: String]
    private func number(_ key: String) -> Double { Double(values[key] ?? "") ?? 0 }
    var body: some View {
        let metal = number("metal_draws"), mesa = number("mesa_draws"), total = metal + mesa
        let age = Date().timeIntervalSince1970 - number("updated_unix")
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(values["command"] ?? "process").font(.subheadline.weight(.semibold)).lineLimit(1)
                Spacer()
                Text(age < 5 ? String(format: "%.0f fps", number("fps")) : "idle").font(.caption.monospacedDigit()).foregroundColor(.secondary)
            }
            ProgressView(value: total > 0 ? metal / total : 0).tint(.lrGood)
            Text(String(format: "%.0f%% of draws on the GPU · %@ GPU, %@ software", total > 0 ? 100 * metal / total : 0, format(metal), format(mesa))).font(.caption).foregroundColor(.secondary)
            if let reasons = values["reasons"], reasons != "none" { Text("Software fallbacks: " + reasons.replacingOccurrences(of: ",", with: ", ")).font(.caption2).foregroundColor(.secondary).lineLimit(2) }
        }.accessibilityElement(children: .combine)
    }
    private func format(_ value: Double) -> String { value >= 10_000 ? String(format: "%.0fk", value / 1000) : String(format: "%.0f", value) }
}
private struct LinuxRunnerAboutView: View {
    @State private var notices = false
    private func info(_ key: String) -> String { Bundle.main.object(forInfoDictionaryKey: key) as? String ?? "—" }
    var body: some View { LRList {
        Section {
            HStack(spacing: 14) {
                LRIconTile(symbol: "terminal.fill", size: 56)
                VStack(alignment: .leading, spacing: 3) {
                    Text("LinuxRunner").font(.title2.weight(.bold))
                    Text("Real ARM64 Linux programs on your \(UIDevice.current.userInterfaceIdiom == .pad ? "iPad" : "iPhone")").font(.subheadline).foregroundColor(.secondary)
                }
            }.padding(.vertical, 6)
        }
        Section {
            LabeledContentRow("Version", value: info("CFBundleShortVersionString"))
            LabeledContentRow("Build", value: info("CFBundleVersion"))
            LabeledContentRow("Source", value: String(info("LinuxRunnerSourceCommit").prefix(12)))
        }
        Section { Button("Licenses & Credits") { notices = true } } footer: {
            Text("No virtual machine and no Linux kernel: LinuxRunner runs the programs itself. It is built from open-source software.")
        }
    }.navigationTitle("About").sheet(isPresented: $notices) { NoticesView() } }
}

struct GuestCrashListView: View {
    @State private var reports: [GuestCrashReport] = []
    var body: some View {
        LRList {
            if reports.isEmpty { Text("No Linux app has crashed.").foregroundColor(.secondary) }
            ForEach(reports) { report in
                NavigationLink(destination: GuestCrashDetailView(report: report)) {
                    VStack(alignment: .leading, spacing: 5) {
                        Text(report.summary).font(.subheadline)
                        Text(report.timestamp, style: .date).font(.caption).foregroundColor(.secondary)
                        Text("PID \(report.metadata["pid"] ?? "?") · TID \(report.metadata["tid"] ?? "?")").font(.caption).foregroundColor(.secondary)
                    }
                }
            }
            Section { Text(GuestCrashCenter.storageStatus()).font(.footnote).foregroundColor(.secondary); Text("The latest 20 crashes are kept. Reports leave out what the app printed and the contents of web pages.").font(.footnote).foregroundColor(.secondary) }
        }.navigationTitle("App Crashes")
            .onAppear { reports = GuestCrashCenter.reports() }
            .onReceive(NotificationCenter.default.publisher(for: Notification.Name("LRGuestCrashRecorded"))) { _ in reports = GuestCrashCenter.reports() }
    }
}
struct GuestCrashDetailView: View {
    let report: GuestCrashReport
    var dismissible = false
    @Environment(\.dismiss) private var dismiss
    @State private var share: ExportItem?
    @State private var error: String?
    var body: some View {
        LRList {
            Section {
                Text(report.summary).font(.headline).textSelection(.enabled)
                Button("Copy Error") { UIPasteboard.general.string = report.summary }
                Button("Copy Full Report") { UIPasteboard.general.string = report.fullText }
                Button("Share Report") { do { share = ExportItem(url: try GuestCrashCenter.export(report)) } catch { self.error = error.localizedDescription } }
                if let error = error { Label(error, systemImage: "exclamationmark.triangle.fill").font(.footnote).foregroundColor(.lrWarning) }
            }
            Section("Full Report") { Text(report.fullText).font(.system(.caption, design: .monospaced)).textSelection(.enabled) }
        }.navigationTitle("Crash Details")
            .toolbar { if dismissible { Button("Done") { dismiss() } } }
            .sheet(item: $share) { ShareView(item: $0) }
    }
}

/// Simulator layout runs (LR_SIM_NO_SETUP=1) open the tabs directly instead
/// of the first-run setup sheet. Always false on devices.
var simulatorSuppressesSetup: Bool {
    #if targetEnvironment(simulator)
    return ProcessInfo.processInfo.environment["LR_SIM_NO_SETUP"] == "1"
    #else
    return false
    #endif
}

#if targetEnvironment(simulator)
/// Simulator-only workflow driver for reproducing user sequences without
/// touches: LR_SIM_SCRIPT="wait:10;desktop;wait:60;report;close;guitest;…".
/// Calls the same functions as the buttons; never compiled for devices.
enum SimulatorWorkflow {
    private static var started = false
    private static var reports = 0
    private static var installer: DebianInstaller?
    private static var fedoraInstaller: FedoraInstaller?
    @MainActor private static func packageDiscoveryContract(_ manager: EnvironmentManager) async {
        let fm = FileManager.default
        guard let docs = fm.urls(for: .documentDirectory, in: .userDomainMask).first,
              let environment = manager.environments.first(where: { manager.active($0) }) else { return }
        let root = LRRuntimeBridge.activeRootName()
        manager.refresh()
        for _ in 0..<300 {
            if !manager.discovering && !manager.graphical.isEmpty { break }
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
        let context = LRRuntimeBridge.applicationDiscoveryContextContract()
        let sample = fm.temporaryDirectory.appendingPathComponent("lr-package-tail-" + UUID().uuidString)
        let link = sample.appendingPathExtension("link")
        var bounded: [String: Bool] = [:]
        do {
            guard !fm.fileExists(atPath: sample.path), fm.createFile(atPath: sample.path, contents: nil) else { throw EnvironmentError.invalidMetadata }
            defer { try? fm.removeItem(at: sample); try? fm.removeItem(at: link) }
            let handle = try FileHandle(forWritingTo: sample)
            let marker = Data("☃PACKAGE_TAIL_OK\n".utf8), size: UInt64 = 64 * 1024 * 1024
            try handle.truncate(atOffset: size); try handle.seek(toOffset: size - UInt64(marker.count))
            try handle.write(contentsOf: marker); try handle.close()
            bounded["large_log_tail"] = LRRuntimeBridge.boundedDiagnosticTail(sample, maxBytes: 18) == "PACKAGE_TAIL_OK\n"
            bounded["allocation_cap"] = LRRuntimeBridge.boundedDiagnosticTail(sample, maxBytes: UInt.max).utf8.count <= 262144
            try fm.createSymbolicLink(at: link, withDestinationURL: sample)
            bounded["symlink_refused"] = LRRuntimeBridge.boundedDiagnosticTail(link, maxBytes: 18).isEmpty
            bounded["directory_refused"] = LRRuntimeBridge.boundedDiagnosticTail(fm.temporaryDirectory, maxBytes: 18).isEmpty
        } catch { bounded["fixture_error"] = false }
        var scans: [[String: Any]] = []
        var reads: [[String: Any]] = []
        let observer = NotificationCenter.default.addObserver(forName: Notification.Name("LRSimulatorApplicationDiscovery"), object: nil, queue: .main) { note in
            if let values = note.userInfo as? [String: Any] { scans.append(values) }
        }
        defer { NotificationCenter.default.removeObserver(observer) }
        let readObserver = NotificationCenter.default.addObserver(forName: Notification.Name("LRSimulatorPackageResultRead"), object: nil, queue: .main) { note in
            if let values = note.userInfo as? [String: Any] { reads.append(values) }
        }
        defer { NotificationCenter.default.removeObserver(readObserver) }
        var gaps: [Double] = []
        var previous = ProcessInfo.processInfo.systemUptime
        let timer = Timer(timeInterval: 0.02, repeats: true) { _ in
            let now = ProcessInfo.processInfo.systemUptime
            gaps.append((now - previous) * 1000); previous = now
        }
        RunLoop.main.add(timer, forMode: .common)
        defer { timer.invalidate() }
        var top = UIApplication.shared.connectedScenes.compactMap { ($0 as? UIWindowScene)?.keyWindow }.first?.rootViewController
        while let presented = top?.presentedViewController { top = presented }
        let page = PackageView(environment: environment, manager: manager, run: { _ in })
        let host = UIHostingController(rootView: NavigationView { page }.navigationViewStyle(.stack))
        host.overrideUserInterfaceStyle = .dark
        top?.present(host, animated: false)
        try? await Task.sleep(nanoseconds: 3_000_000_000)
        // Cold Simulator presentation can defer onAppear; wait for actual
        // discovery/read events, rather than treating a fixed sleep as proof.
        let deadline = ProcessInfo.processInfo.systemUptime + 12
        while (scans.isEmpty || reads.isEmpty) && ProcessInfo.processInfo.systemUptime < deadline {
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
        let mainScans = scans.filter { $0["mainThread"] as? Bool == true }
        let contextsRestored = context["terminal_context_restored"] as? Bool == true && context["graphical_context_restored"] as? Bool == true
        let readsOffMain = !reads.isEmpty && reads.allSatisfy { $0["mainThread"] as? Bool == false }
        let pass = mainScans.isEmpty && !scans.isEmpty && !manager.graphical.isEmpty && root == LRRuntimeBridge.activeRootName() && contextsRestored && readsOffMain && bounded.count == 4 && bounded.values.allSatisfy({ $0 })
        let value: [String: Any] = ["status": pass ? "PASS" : "FAIL", "context": context, "bounded_log": bounded, "result_reads": reads, "scope": "Actual native Package Center presentation and guest VFS discovery on Simulator; not physical iPad freeze qualification", "root": root, "cached_applications": manager.graphical.count, "scans": scans, "main_thread_scans": mainScans.count, "main_runloop_max_gap_ms": gaps.max() ?? 0, "main_runloop_samples": gaps.count, "physical_device": false]
        let path = docs.appendingPathComponent("Diagnostics/package-discovery-contract.json")
        try? fm.createDirectory(at: path.deletingLastPathComponent(), withIntermediateDirectories: true)
        if let data = try? JSONSerialization.data(withJSONObject: value, options: .prettyPrinted) { try? data.write(to: path, options: .atomic) }
        host.dismiss(animated: false)
    }
    @MainActor private static func desktopSessionContract(desktop: @escaping () -> Void) async {
        let fm = FileManager.default
        guard let docs = fm.urls(for: .documentDirectory, in: .userDomainMask).first else { return }
        let folder = docs.appendingPathComponent("Diagnostics")
        try? fm.createDirectory(at: folder, withIntermediateDirectories: true)
        let ack = folder.appendingPathComponent("desktop-host-probe.json")
        try? fm.removeItem(at: ack)
        for phase in 1...4 { try? fm.removeItem(at: folder.appendingPathComponent("desktop-native-state-\(phase).json")) }
        try? fm.removeItem(at: folder.appendingPathComponent("desktop-native-contract.json"))
        var checks: [String: Bool] = [:]
        func session() -> [AnyHashable: Any] { LRRuntimeBridge.desktopSessionSummary() }
        func record(_ phase: Int) {
            let value: [String: Any] = ["phase": phase, "session": session(), "input": LRRuntimeBridge.inputDiagnostics(), "application_state": UIApplication.shared.applicationState.rawValue, "graphics": LRRuntimeBridge.graphicsSummary(), "tasks": LRRuntimeBridge.taskSnapshot(), "physical_device": false, "timestamp": Date().timeIntervalSince1970]
            if let data = try? JSONSerialization.data(withJSONObject: value, options: .prettyPrinted) {
                try? data.write(to: folder.appendingPathComponent("desktop-native-state.json"), options: .atomic)
                try? data.write(to: folder.appendingPathComponent("desktop-native-state-\(phase).json"), options: .atomic)
            }
        }
        func waitFor(_ seconds: Int, _ predicate: () -> Bool) async -> Bool {
            let deadline = ProcessInfo.processInfo.systemUptime + Double(seconds)
            while ProcessInfo.processInfo.systemUptime < deadline {
                if predicate() { return true }
                try? await Task.sleep(nanoseconds: 200_000_000)
            }
            return predicate()
        }
        func ready() -> Bool {
            let s = session()
            return s["alive"] as? Bool == true && s["connected"] as? Bool == true && (s["state"] as? String ?? "").hasPrefix("Ready")
        }
        desktop()
        checks["initial_ready_and_painted"] = await waitFor(300, ready)
        record(1)
        if checks["initial_ready_and_painted"] == true {
            try? await Task.sleep(nanoseconds: 1_000_000_000)
            NotificationCenter.default.post(name: Notification.Name("LRSimulatorClose"), object: nil)
            checks["viewer_detach_keeps_desktop"] = await waitFor(20) { session()["alive"] as? Bool == true && session()["connected"] as? Bool == false }
            record(2)
            // Host coordination only: the probe itself must prove typed guest
            // commands, real window movement and a fresh RFB connection.
            checks["host_probe_completed"] = await waitFor(180) { fm.fileExists(atPath: ack.path) }
            let result = (try? Data(contentsOf: ack)).flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
            checks["real_pointer_keyboard_and_rfb_reconnect"] = result?["status"] as? String == "PASS"
            desktop()
            checks["native_reconnect_ready"] = await waitFor(60, ready)
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            record(3)
            // Public UIKit responder-chain test, after the host probe leaves a
            // real normal-user xterm focused. This is not physical HID input.
            let token = "keyboard-responder-" + UUID().uuidString.lowercased()
            let account = LRRuntimeBridge.linuxAccounts().first { $0["name"] == LRRuntimeBridge.defaultLinuxUser() }
            let home = account?["home"] ?? ""
            let before = LRRuntimeBridge.inputDiagnostics()
            let command = "printf 'UIKIT_RESPONDER_OK\\n' >~/\(token)\n"
            let accepted = UIApplication.shared.sendAction(NSSelectorFromString("insertText:"), to: nil, from: command, for: nil)
            let proof = LRRuntimeBridge.rootURL(LRRuntimeBridge.activeRootName()).appendingPathComponent("data" + home).appendingPathComponent(token)
            var executed = false
            if !home.isEmpty { executed = await waitFor(20) { (try? String(contentsOf: proof, encoding: .utf8)) == "UIKIT_RESPONDER_OK\n" } }
            let keyboard: [String: Any] = ["status": before["keyboard_first_responder"] as? Bool == true && accepted && executed ? "PASS" : "FAIL", "surface_first_responder": before["keyboard_first_responder"] as? Bool ?? false, "responder_action_accepted": accepted, "typed_guest_command_executed": executed, "physical_keyboard": false, "scope": "UIKit responder action through production text input and RFB to a normal-user X11 terminal"]
            if let data = try? JSONSerialization.data(withJSONObject: keyboard, options: .prettyPrinted) { try? data.write(to: folder.appendingPathComponent("keyboard-responder-contract.json"), options: .atomic) }
            try? await Task.sleep(nanoseconds: 1_000_000_000)
            LRRuntimeBridge.stopDesktopSession()
            checks["explicit_stop"] = await waitFor(60) { session()["alive"] as? Bool == false }
            record(4)
            let displayNames: Set<String> = ["Xvfb", "x11vnc", "openbox", "lxpanel", "pcmanfm", "xterm"]
            checks["owned_display_children_cleaned"] = !LRRuntimeBridge.taskSnapshot().contains { displayNames.contains($0["name"] as? String ?? "") && $0["state"] as? String != "Z" }
        }
        let value: [String: Any] = ["status": checks.values.allSatisfy({ $0 }) ? "PASS" : "FAIL", "checks": checks, "physical_device": false]
        if let data = try? JSONSerialization.data(withJSONObject: value, options: .prettyPrinted) {
            try? data.write(to: folder.appendingPathComponent("desktop-native-contract.json"), options: .atomic)
        }
    }
    @MainActor private static func fedoraContract(_ manager: EnvironmentManager) async {
        let fm = FileManager.default
        var checks: [String: Bool] = [:]
        var failure: String?
        let root = LRRuntimeBridge.activeRootName()
        let exchange = LRRuntimeBridge.exchangeURL(root)
        let proof = "fedora-native-" + UUID().uuidString.lowercased()
        do {
            guard LRRuntimeBridge.activeEnvironmentIsFedora() else { throw FedoraInstallError.failure("The active environment is not Fedora.") }
            checks["fedora_identity"] = true
            if let expected = ProcessInfo.processInfo.environment["LR_SIM_EXPECT_DEFAULT_USER"] {
                checks["default_user_survived_relaunch"] = LRRuntimeBridge.defaultLinuxUser() == expected
            }
            let initialized = LRRuntimeBridge.rootURL(root).appendingPathComponent("data/var/lib/linuxrunner/initialized")
            for _ in 0..<180 {
                if fm.fileExists(atPath: initialized.path) { break }
                try await Task.sleep(nanoseconds: 1_000_000_000)
            }
            checks["first_start_validated"] = fm.fileExists(atPath: initialized.path)
            guard checks["first_start_validated"] == true else { throw FedoraInstallError.failure("Fedora first-start validation did not complete.") }
            let user = "lrfedora902"
            if !LRRuntimeBridge.linuxAccounts().contains(where: { $0["name"] == user }) {
                let error: Error? = await withCheckedContinuation { continuation in
                    LRRuntimeBridge.createLinuxUser(user, password: "simulator-test-password", administrator: true, progress: { _ in }) { continuation.resume(returning: $0) }
                }
                if let error { throw error }
            }
            try LRRuntimeBridge.setDefaultLinuxUser(user)
            checks["default_user"] = LRRuntimeBridge.defaultLinuxUser() == user
            _ = try LRRuntimeBridge.prepareApplicationSupport()
            let script = """
            set -eu
            cd /home/mobile/Downloads/.linuxrunner/gui
            /bin/sh ./package-manager.sh diagnose
            /bin/sh ./package-manager.sh installed
            grep -q '^bash' package-state.tsv
            /bin/sh ./package-manager.sh search bash
            grep -q '^bash' package-state.tsv
            /bin/sh ./package-manager.sh details bash
            rpm -q bash
            curl --fail --silent --show-error --max-time 45 https://example.com/ >/home/mobile/Downloads/fedora-https.html
            printf 'PACKAGE_CHECKS_OK\\n' >/home/mobile/Downloads/\(proof)-packages.ok
            """
            let process = LRRuntimeBridge.terminal(forCommand: ["/bin/sh", "-ec", script], directory: "/")
            for _ in 0..<300 {
                if fm.fileExists(atPath: exchange.appendingPathComponent(proof + "-packages.ok").path) { break }
                try await Task.sleep(nanoseconds: 1_000_000_000)
            }
            _ = process
            checks["native_package_operations_and_https"] = (try? String(contentsOf: exchange.appendingPathComponent(proof + "-packages.ok"), encoding: .utf8)) == "PACKAGE_CHECKS_OK\n"
            let login = try LRRuntimeBridge.terminal(forLinuxUser: user)
            login.sendSessionInput("test \"$(id -u)\" -ge 1000 && printf 'NORMAL_USER_OK\\n' >\"$HOME/\(proof)-user.ok\"; exit\n")
            let userFile = LRRuntimeBridge.rootURL(root).appendingPathComponent("data/home/\(user)/\(proof)-user.ok")
            for _ in 0..<60 {
                if fm.fileExists(atPath: userFile.path) { break }
                try await Task.sleep(nanoseconds: 1_000_000_000)
            }
            _ = login
            checks["normal_user_interactive_login"] = (try? String(contentsOf: userFile, encoding: .utf8)) == "NORMAL_USER_OK\n"
            manager.refresh()
            checks["catalog_identity"] = manager.environments.contains { $0.rootfsName == root && $0.distributionID == "fedora" && $0.packageManager == "dnf" }
        } catch { failure = error.localizedDescription }
        let result: [String: Any] = ["status": failure == nil && !checks.isEmpty && checks.values.allSatisfy({ $0 }) ? "PASS" : "FAIL", "checks": checks, "error": failure ?? "", "physical_device": false]
        if let documents = fm.urls(for: .documentDirectory, in: .userDomainMask).first,
           let data = try? JSONSerialization.data(withJSONObject: result, options: .prettyPrinted) {
            let url = documents.appendingPathComponent("Diagnostics/fedora-native-contract.json")
            try? fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? data.write(to: url, options: .atomic)
        }
    }
    @MainActor private static func deletionContract(_ manager: EnvironmentManager) async {
        let fm = FileManager.default
        let root = "delete-test-" + UUID().uuidString.lowercased()
        let original = Set(LRRuntimeBridge.rootNames())
        let next = LRRuntimeBridge.nextRootName()
        var checks: [String: Bool] = [:]
        do {
            let failure: Error? = await withCheckedContinuation { continuation in
                LRRuntimeBridge.createEnvironment(root) { continuation.resume(returning: $0) }
            }
            if let failure { throw failure }
            let environment = LinuxEnvironment(name: "Deletion contract fixture", rootfsName: root)
            manager.acceptInstalled(environment)
            let exchange = LRRuntimeBridge.exchangeURL(root)
            try fm.createDirectory(at: exchange, withIntermediateDirectories: true)
            let shared = fm.temporaryDirectory.appendingPathComponent(root + "-external")
            try fm.createDirectory(at: shared, withIntermediateDirectories: true)
            defer { try? fm.removeItem(at: shared) }
            let sentinel = shared.appendingPathComponent("keep.txt")
            try Data("USER_SHARED_DATA".utf8).write(to: sentinel)
            let appShared = LRRuntimeBridge.sharedExchangeURL(root)
            try fm.createDirectory(at: appShared, withIntermediateDirectories: true)
            let appSentinel = appShared.appendingPathComponent("keep.txt")
            try Data("APP_SHARED_DATA".utf8).write(to: appSentinel)
            defer { try? fm.removeItem(at: appShared) }
            try fm.createSymbolicLink(at: exchange.appendingPathComponent("linked-folder"), withDestinationURL: shared)
            try fm.createSymbolicLink(at: LRRuntimeBridge.rootURL(root).appendingPathComponent("data/linked-folder"), withDestinationURL: shared)
            checks["mounted_root_blocked"] = LRRuntimeBridge.environmentDeletionUnavailableReason(LRRuntimeBridge.activeRootName()) != nil
            checks["path_traversal_blocked"] = LRRuntimeBridge.environmentDeletionUnavailableReason("../" + root) != nil
            LRRuntimeBridge.setNextRootName(root)
            checks["selected_next_root_blocked"] = LRRuntimeBridge.environmentDeletionUnavailableReason(root) != nil
            LRRuntimeBridge.setNextRootName(next)
            checks["inactive_root_allowed"] = LRRuntimeBridge.environmentDeletionUnavailableReason(root) == nil
            manager.delete(environment)
            for _ in 0..<600 {
                if !manager.busy { break }
                try await Task.sleep(nanoseconds: 100_000_000)
            }
            checks["root_removed"] = !fm.fileExists(atPath: LRRuntimeBridge.rootURL(root).path)
            checks["exchange_removed"] = !fm.fileExists(atPath: exchange.path)
            checks["other_roots_kept"] = Set(LRRuntimeBridge.rootNames()) == original
            checks["shared_target_kept"] = (try Data(contentsOf: sentinel)) == Data("USER_SHARED_DATA".utf8)
            checks["ios_files_shared_folder_kept"] = (try Data(contentsOf: appSentinel)) == Data("APP_SHARED_DATA".utf8)
            checks["catalog_updated"] = !(try EnvironmentCatalog.read(LRRuntimeBridge.catalogURL())).environments.contains { $0.rootfsName == root }
            checks["repeated_delete_rejected"] = LRRuntimeBridge.environmentDeletionUnavailableReason(root) != nil
            checks["next_launch_preserved"] = LRRuntimeBridge.nextRootName() == next
        } catch { checks["exception_free"] = false }
        let result: [String: Any] = ["status": !checks.isEmpty && checks.values.allSatisfy({ $0 }) ? "PASS" : "FAIL", "checks": checks, "physical_device": false]
        if let documents = fm.urls(for: .documentDirectory, in: .userDomainMask).first,
           let data = try? JSONSerialization.data(withJSONObject: result, options: .prettyPrinted) {
            let url = documents.appendingPathComponent("Diagnostics/distribution-delete-contract.json")
            try? fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? data.write(to: url, options: .atomic)
        }
    }
    static func start(desktop: @escaping () -> Void, guiTest: @escaping () -> Void, manager: EnvironmentManager,
                      terminal: @escaping () -> Void = {}, type: @escaping (String) -> Void = { _ in }, tab: @escaping (Int) -> Void = { _ in }) {
        guard !started, let script = ProcessInfo.processInfo.environment["LR_SIM_SCRIPT"] else { return }
        started = true
        var delay = 0.0
        for step in script.split(separator: ";").map(String.init) {
            if step.hasPrefix("wait:") { delay += Double(step.dropFirst(5)) ?? 0; continue }
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
                LRRuntimeBridge.desktopTrace("simulator", result: "info", detail: "workflow step \(step)")
                if step.hasPrefix("tab:") { tab(Int(step.dropFirst(4)) ?? 0); return }
                if step.hasPrefix("type:") { type(String(step.dropFirst(5)) + "\n"); return }
                switch step {
                case "distribution-delete-contract":
                    Task { @MainActor in await deletionContract(manager) }
                case "fedora-contract":
                    Task { @MainActor in await fedoraContract(manager) }
                case "fedora-desktop-install":
                    guard LRRuntimeBridge.activeEnvironmentIsFedora() else { break }
                    LRRuntimeBridge.prepareDesktopProfile({ stage in
                        LRRuntimeBridge.desktopTrace("simulator", result: "info", detail: "Fedora desktop: " + stage)
                    }) { error in
                        guard let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first else { return }
                        let result: [String: Any] = ["status": error == nil ? "PASS" : "FAIL", "error": error?.localizedDescription ?? "", "scope": "Production desktop profile installer; rendering tested separately", "physical_device": false]
                        let url = documents.appendingPathComponent("Diagnostics/fedora-desktop-install.json")
                        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                        if let data = try? JSONSerialization.data(withJSONObject: result, options: .prettyPrinted) { try? data.write(to: url, options: .atomic) }
                    }
                case "network-contract":
                    let model = HostNetworkStatus(); LRRuntimeBridge.desktopTrace("network-test", result: "info", detail: "before start"); model.start(); LRRuntimeBridge.desktopTrace("network-test", result: "info", detail: "after start")
                    DispatchQueue.main.asyncAfter(deadline: .now() + 4) {
                        var result: [String: Any] = ["environment": "iOS Simulator native public Network/getifaddrs APIs", "status": model.status == "Waiting for system path" || model.addresses.isEmpty ? "FAIL" : "PASS", "path": model.status, "connection": model.connection, "address_count": model.addresses.count, "available_interface_count": model.availableInterfaces.count, "details": model.details, "physical_device": false]
                        let abi = LRRuntimeBridge.networkABIContract(); result["linuxABI"] = abi
                        if abi["status"] as? String != "PASS" { result["status"] = "FAIL" }
                        LRRuntimeBridge.desktopTrace("network-test", result: "info", detail: "timer fired"); model.stop(); LRRuntimeBridge.desktopTrace("network-test", result: "info", detail: "monitor stopped")
                        if let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first,
                           let data = try? JSONSerialization.data(withJSONObject: result, options: .prettyPrinted) {
                            let url = documents.appendingPathComponent("Diagnostics/network-contract.json")
                            try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                            try? data.write(to: url, options: .atomic)
                        }
                    }
                case "desktop-files-contract":
                    LRRuntimeBridge.runDesktopFilesContract { result in
                        guard let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first, let data = try? JSONSerialization.data(withJSONObject: result, options: .prettyPrinted) else { return }
                        let url = documents.appendingPathComponent("Diagnostics/desktop-files-contract.json")
                        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                        try? data.write(to: url, options: .atomic)
                    }
                case "external-contract":
                    LRRuntimeBridge.runExternalDisplayContract { result in
                        guard let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first,
                              let data = try? JSONSerialization.data(withJSONObject: result, options: .prettyPrinted) else { return }
                        let url = documents.appendingPathComponent("Diagnostics/external-display-contract.json")
                        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                        try? data.write(to: url, options: .atomic)
                        LRRuntimeBridge.desktopTrace("simulator", result: result["status"] as? String == "PASS" ? "ok" : "fail", detail: "external display component contract completed")
                    }
                case "terminal": terminal()
                case "taskmanager":
                    // The desktop menu's Task Manager, over whatever is in front.
                    var top = UIApplication.shared.connectedScenes.compactMap { ($0 as? UIWindowScene)?.keyWindow }.first?.rootViewController
                    while let next = top?.presentedViewController { top = next }
                    top?.present(LinuxRunnerShell.makeTaskManagerController(), animated: true)
                case "jit-status", "gpu-status":
                    // Settings › Execution Engine or › Graphics, over whatever is in front.
                    var top = UIApplication.shared.connectedScenes.compactMap { ($0 as? UIWindowScene)?.keyWindow }.first?.rootViewController
                    while let next = top?.presentedViewController { top = next }
                    let page: AnyView = step == "jit-status" ? AnyView(ExecutionEngineView()) : AnyView(GraphicsSettingsView())
                    let host = UIHostingController(rootView: NavigationView { page }.navigationViewStyle(.stack))
                    host.overrideUserInterfaceStyle = .dark
                    top?.present(host, animated: true)
                case "desktop": desktop()
                case "desktop-session-contract":
                    Task { @MainActor in await desktopSessionContract(desktop: desktop) }
                case "package-discovery-contract":
                    Task { @MainActor in await packageDiscoveryContract(manager) }
                case "desktop-stop": LRRuntimeBridge.stopDesktopSession()
                case "desktop-state":
                    if let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first {
                        let result: [String: Any] = ["session": LRRuntimeBridge.desktopSessionSummary(), "graphics": LRRuntimeBridge.graphicsSummary(), "tasks": LRRuntimeBridge.taskSnapshot(), "physical_device": false, "timestamp": Date().timeIntervalSince1970]
                        let url = documents.appendingPathComponent("Diagnostics/desktop-native-state.json")
                        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                        if let data = try? JSONSerialization.data(withJSONObject: result, options: .prettyPrinted) { try? data.write(to: url, options: .atomic) }
                    }
                case "guitest": guiTest()
                case "install-fedora":
                    let fedora = FedoraInstaller(); fedoraInstaller = fedora
                    fedora.install { environment in
                        manager.acceptInstalled(environment); LRRuntimeBridge.setNextRootName(environment.rootfsName)
                        LRRuntimeBridge.desktopTrace("simulator", result: "ok", detail: "fedora installed root=\(environment.rootfsName)")
                    }
                case "install-debian":
                    // The app's own Debian installer (download, verify, bootstrap), then
                    // selected for the next launch, as the setup wizard does.
                    let debian = DebianInstaller(); installer = debian
                    debian.install { environment in
                        manager.acceptInstalled(environment); LRRuntimeBridge.setNextRootName(environment.rootfsName)
                        LRRuntimeBridge.desktopTrace("simulator", result: "ok", detail: "debian installed root=\(environment.rootfsName)")
                    }
                case "close": NotificationCenter.default.post(name: Notification.Name("LRSimulatorClose"), object: nil)
                case "retry": NotificationCenter.default.post(name: Notification.Name("LRSimulatorRetry"), object: nil)
                case "share":
                    // Same call the Files picker result goes to (the picker UI itself is skipped).
                    if let path = ProcessInfo.processInfo.environment["LR_SIM_SHARE_PATH"] {
                        do { try LRRuntimeBridge.addSharedFolder(URL(fileURLWithPath: path, isDirectory: true)); LRRuntimeBridge.desktopTrace("simulator", result: "ok", detail: "shared \(path)") }
                        catch { LRRuntimeBridge.desktopTrace("simulator", result: "fail", detail: "share failed: \(error.localizedDescription)") }
                    }
                case "user":
                    // A normal default Linux user, as on the iPhone (account tools install if missing).
                    let name = ProcessInfo.processInfo.environment["LR_SIM_USER"] ?? "lrsim"
                    LRRuntimeBridge.createLinuxUser(name, password: "lrsim-password", administrator: false, progress: { _ in }) { error in
                        if let error { LRRuntimeBridge.desktopTrace("simulator", result: "fail", detail: "user failed: \(error.localizedDescription)"); return }
                        try? LRRuntimeBridge.setDefaultLinuxUser(name); LRRuntimeBridge.desktopTrace("simulator", result: "ok", detail: "default user \(name)")
                    }
                case "checkshare":
                    for folder in LRRuntimeBridge.sharedFolders() {
                        let name = folder["name"] ?? ""
                        LRRuntimeBridge.checkSharedFolder(name) { summary in
                            guard let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first else { return }
                            let line = "\(folder["mountPoint"] ?? "") available=\(folder["available"] ?? "?")\n\(summary)\n"
                            let file = documents.appendingPathComponent("Diagnostics/share-check-\(name).txt")
                            try? line.write(to: file, atomically: true, encoding: .utf8)
                            LRRuntimeBridge.desktopTrace("simulator", result: "info", detail: "share check \(name) done")
                        }
                    }
                case "report":
                    LRRuntimeBridge.exportDesktopReport { url in
                        guard let url, let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first else { return }
                        reports += 1
                        let destination = documents.appendingPathComponent("Diagnostics/simulator-report-\(reports).txt")
                        try? FileManager.default.removeItem(at: destination)
                        try? FileManager.default.copyItem(at: url, to: destination)
                    }
                default: break
                }
            }
            delay += 0.5
        }
    }
}
#endif

// MARK: - Installation progress (account tools, desktop components, KDE Plasma)
// LRRuntimeBridge posts LRInstallProgressNotification from the real installer
// state: stage lines, Debian's configured/total packages, apt's own percentages.
// The card shows a percentage only when the installer measured one.
final class InstallMonitor: ObservableObject {
    struct State {
        var title: String, stage: String, detail: String, fraction: Double, elapsed: Double, phase: String, error: String?, log: String?
        var steps: [String] = [], kind: String = ""
    }
    static let shared = InstallMonitor()
    @Published var state: State?
    private var hide: DispatchWorkItem?
    private init() {
        NotificationCenter.default.addObserver(forName: Notification.Name("LRInstallProgressNotification"), object: nil, queue: .main) { [weak self] note in
            guard let self, let info = note.userInfo else { return }
            let state = State(title: info["title"] as? String ?? "Installing", stage: info["stage"] as? String ?? "",
                              detail: info["detail"] as? String ?? "", fraction: (info["fraction"] as? NSNumber)?.doubleValue ?? -1,
                              elapsed: (info["elapsed"] as? NSNumber)?.doubleValue ?? 0, phase: info["phase"] as? String ?? "running",
                              error: info["error"] as? String, log: info["log"] as? String,
                              steps: info["steps"] as? [String] ?? [], kind: info["kind"] as? String ?? "")
            self.hide?.cancel()
            self.state = state
            if state.phase == "succeeded" {
                let work = DispatchWorkItem { [weak self] in if self?.state?.phase == "succeeded" { self?.state = nil } }
                self.hide = work
                DispatchQueue.main.asyncAfter(deadline: .now() + 4, execute: work)
            }
        }
    }
    func dismiss() { state = nil }
}

// Installation progress: a compact floating card. Collapsed it is one line
// (step, percentage ring); tap to expand for the package being processed,
// download/install segments and the finished steps. Every number comes from
// the package manager (see RuntimeBridge runSupportInstall); without one the
// bar shows activity instead of a guess.
struct InstallProgressCard: View {
    @ObservedObject private var monitor = InstallMonitor.shared
    @State private var expanded = false
    @State private var showLog = false
    @State private var sweep = false
    private func clock(_ seconds: Double) -> String { String(format: "%d:%02d", Int(seconds) / 60, Int(seconds) % 60) }
    private func tint(_ state: InstallMonitor.State) -> Color { state.phase == "failed" ? .lrWarning : state.phase == "succeeded" ? .lrGood : .accentColor }

    @ViewBuilder private func ring(_ state: InstallMonitor.State) -> some View {
        ZStack {
            Circle().stroke(tint(state).opacity(0.18), lineWidth: 4)
            if state.phase == "succeeded" {
                Image(systemName: "checkmark").font(.system(size: 14, weight: .bold)).foregroundColor(.lrGood)
            } else if state.phase == "failed" {
                Image(systemName: "exclamationmark").font(.system(size: 15, weight: .bold)).foregroundColor(.lrWarning)
            } else if state.fraction >= 0 {
                Circle().trim(from: 0, to: max(0.02, state.fraction)).stroke(tint(state), style: StrokeStyle(lineWidth: 4, lineCap: .round))
                    .rotationEffect(.degrees(-90)).animation(.easeOut(duration: 0.4), value: state.fraction)
                Text("\(Int(state.fraction * 100))").font(.system(size: 11, weight: .semibold).monospacedDigit())
            } else {
                Circle().trim(from: 0, to: 0.28).stroke(tint(state), style: StrokeStyle(lineWidth: 4, lineCap: .round))
                    .rotationEffect(.degrees(sweep ? 360 : 0))
                    .animation(.linear(duration: 1).repeatForever(autoreverses: false), value: sweep)
                    .onAppear { sweep = true }
            }
        }
        .frame(width: 34, height: 34)
    }

    // Download and install are separate phases with their own real percentage;
    // two segments show which one is running instead of a bar that restarts.
    @ViewBuilder private func bar(_ state: InstallMonitor.State) -> some View {
        let downloading = state.kind == "download", installing = state.kind == "install"
        HStack(spacing: 4) {
            segment(fill: installing ? 1 : downloading ? state.fraction : -1, label: "Download", active: downloading, done: installing)
            segment(fill: installing ? state.fraction : downloading ? 0 : -1, label: "Install", active: installing, done: false)
        }
    }
    @ViewBuilder private func segment(fill: Double, label: String, active: Bool, done: Bool) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Capsule().fill(Color.primary.opacity(0.08))
                    if fill >= 0 {
                        Capsule().fill(Color.accentColor)
                            .frame(width: max(fill > 0 ? 6 : 0, geo.size.width * fill)).animation(.easeOut(duration: 0.4), value: fill)
                    }
                }
            }
            .frame(height: 6)
            HStack(spacing: 3) {
                if done { Image(systemName: "checkmark").font(.system(size: 9, weight: .bold)) }
                Text(label)
            }
            .font(.caption2.weight(active ? .semibold : .regular)).foregroundColor(active || done ? .primary : .secondary)
        }
    }

    var body: some View {
        if let state = monitor.state {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 12) {
                    ring(state)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(state.title).font(.subheadline.weight(.semibold)).lineLimit(1)
                        Text(state.phase == "succeeded" ? "Installation complete" : state.phase == "failed" ? "Stopped: \(state.stage)"
                             : (state.stage == state.title && !state.detail.isEmpty) ? state.detail : state.stage)
                            .font(.caption).foregroundColor(.secondary).lineLimit(expanded ? 3 : 1)
                    }
                    Spacer(minLength: 4)
                    Text(clock(state.elapsed)).font(.caption.monospacedDigit()).foregroundColor(.secondary).accessibilityLabel("Elapsed \(Int(state.elapsed)) seconds")
                    if state.phase != "succeeded" {
                        Image(systemName: "chevron.up").font(.caption.weight(.semibold)).foregroundColor(.secondary)
                            .rotationEffect(.degrees(expanded ? 180 : 0))
                    }
                }
                .contentShape(Rectangle())
                .onTapGesture { withAnimation(.spring(response: 0.35, dampingFraction: 0.85)) { expanded.toggle() } }

                if state.phase == "running" && expanded {
                    if state.fraction >= 0 && !state.kind.isEmpty { bar(state) }
                    if !state.detail.isEmpty {
                        Label(state.detail, systemImage: state.kind == "download" ? "arrow.down.circle" : "shippingbox")
                            .font(.caption.monospacedDigit()).foregroundColor(.secondary).lineLimit(2)
                    }
                    let finished = state.steps.dropLast()
                    if !finished.isEmpty {
                        VStack(alignment: .leading, spacing: 4) {
                            ForEach(Array(finished.suffix(4).enumerated()), id: \.offset) { _, step in
                                Label(step, systemImage: "checkmark.circle.fill").font(.caption2).foregroundColor(.secondary).lineLimit(1)
                                    .labelStyle(TintedIconLabel(tint: .lrGood))
                            }
                        }
                    }
                    Label("Keep LinuxRunner open until it finishes", systemImage: "iphone").font(.caption2).foregroundColor(.secondary)
                }
                if let error = state.error {
                    Text(error).font(.footnote).foregroundColor(.lrWarning).fixedSize(horizontal: false, vertical: true)
                    HStack(spacing: 16) {
                        if let log = state.log, !log.isEmpty { Button(showLog ? "Hide Details" : "Show Details") { showLog.toggle() } }
                        Button("Dismiss") { monitor.dismiss() }
                    }.font(.footnote.weight(.semibold))
                    if showLog, let log = state.log { ScrollView { Text(log).font(.caption2.monospaced()).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading) }.frame(maxHeight: 160) }
                }
            }
            .padding(.horizontal, 14).padding(.vertical, 12)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 20, style: .continuous).stroke(Color.primary.opacity(0.06)))
            .shadow(color: .black.opacity(0.25), radius: 16, y: 6)
            .padding(.horizontal, 14).padding(.bottom, 92)
            .accessibilityElement(children: .contain)
            .transition(.move(edge: .bottom).combined(with: .opacity))
            .onChange(of: state.phase) { phase in if phase == "failed" { expanded = true } }
        }
    }
}
private struct TintedIconLabel: LabelStyle {
    let tint: Color
    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 6) { configuration.icon.foregroundColor(tint); configuration.title }
    }
}

// MARK: - Task Manager
// Live guest processes from the runtime's own process table (LRRuntimeBridge
// taskSnapshot). CPU: change in each process's user+system time over the
// sampling interval, as a percentage of one CPU core (host-measured thread
// time). Memory: private anonymous guest pages per process (shared mappings
// are listed separately because every process mapping them would count them),
// plus the whole app's footprint as iOS accounts it. No value is estimated.
// Always dark, in the app's own colours (LR).
private enum TaskStyle {
    static let base = LR.background
    static let panel = LR.surface
    static let line = LR.raised
    static let text = Color.white
    static let dim = Color.secondary
    static let frost = Color.accentColor
    static let green = LR.good
    static let yellow = LR.warning
    static let red = LR.bad
}

private struct GuestProcess: Identifiable {
    let id: Int, ppid: Int, uid: Int, name: String, state: String, threads: Int
    let cpuMs: Int, privateKB: Int, sharedKB: Int, mappedKB: Int
    var cpuPercent: Double = 0
    init(_ d: [String: Any]) {
        id = d["pid"] as? Int ?? 0; ppid = d["ppid"] as? Int ?? 0; uid = d["uid"] as? Int ?? 0
        name = d["name"] as? String ?? "?"; state = d["state"] as? String ?? "?"; threads = d["threads"] as? Int ?? 0
        cpuMs = d["cpu_ms"] as? Int ?? 0; privateKB = d["anonymous_kb"] as? Int ?? 0
        sharedKB = d["shared_kb"] as? Int ?? 0; mappedKB = d["mapped_kb"] as? Int ?? 0
    }
    var stateName: String { ["R": "Running", "S": "Sleeping", "T": "Stopped", "Z": "Zombie"][state] ?? state }
}

@MainActor private final class TaskSampler: ObservableObject {
    @Published var processes: [GuestProcess] = []
    @Published var cpuHistory: [Double] = []
    @Published var memoryHistory: [Double] = []
    @Published var footprint: UInt64 = 0
    private var previous: [Int: Int] = [:]
    private var previousTime = Date()
    static let interval = 2.0
    func sample() {
        let now = Date(), elapsedMs = max(now.timeIntervalSince(previousTime) * 1000, 1)
        var list = LRRuntimeBridge.taskSnapshot().map(GuestProcess.init)
        for i in list.indices {
            if let before = previous[list[i].id] { list[i].cpuPercent = max(0, Double(list[i].cpuMs - before) / elapsedMs * 100) }
        }
        previous = Dictionary(uniqueKeysWithValues: list.map { ($0.id, $0.cpuMs) })
        previousTime = now
        processes = list
        footprint = LRRuntimeBridge.appFootprintBytes()
        cpuHistory = Array((cpuHistory + [list.reduce(0) { $0 + $1.cpuPercent }]).suffix(60))
        memoryHistory = Array((memoryHistory + [Double(list.reduce(0) { $0 + $1.privateKB }) / 1024]).suffix(60))
    }
}

/// Line chart with a soft gradient fill; scales to its own peak (minimum 1).
private struct AreaChart: View {
    let values: [Double]; let color: Color
    var body: some View {
        GeometryReader { geo in
            let top = max(values.max() ?? 1, 1)
            let points = values.enumerated().map { i, v in
                CGPoint(x: geo.size.width * CGFloat(i) / CGFloat(max(values.count - 1, 1)), y: geo.size.height * (1 - CGFloat(v / top)) )
            }
            ZStack {
                // Grid
                Path { p in for f in [0.25, 0.5, 0.75] { p.move(to: CGPoint(x: 0, y: geo.size.height * f)); p.addLine(to: CGPoint(x: geo.size.width, y: geo.size.height * f)) } }
                    .stroke(TaskStyle.line, style: StrokeStyle(lineWidth: 1, dash: [3, 4]))
                if points.count > 1 {
                    Path { p in
                        p.move(to: CGPoint(x: points[0].x, y: geo.size.height)); points.forEach { p.addLine(to: $0) }
                        p.addLine(to: CGPoint(x: points[points.count - 1].x, y: geo.size.height)); p.closeSubpath()
                    }.fill(LinearGradient(colors: [color.opacity(0.35), color.opacity(0.02)], startPoint: .top, endPoint: .bottom))
                    Path { p in p.move(to: points[0]); points.dropFirst().forEach { p.addLine(to: $0) } }
                        .stroke(color, style: StrokeStyle(lineWidth: 2, lineCap: .round, lineJoin: .round))
                    Circle().fill(color).frame(width: 7, height: 7).position(points[points.count - 1])
                }
            }
        }
    }
}

/// Circular gauge: fraction 0...1 of the ring, value text in the middle.
private struct RingGauge: View {
    let fraction: Double; let value: String; let label: String; let color: Color
    var body: some View {
        VStack(spacing: 8) {
            ZStack {
                Circle().stroke(TaskStyle.line, lineWidth: 10)
                Circle().trim(from: 0, to: CGFloat(min(max(fraction, 0), 1)))
                    .stroke(color, style: StrokeStyle(lineWidth: 10, lineCap: .round))
                    .rotationEffect(.degrees(-90))
                    .animation(.easeInOut(duration: 0.6), value: fraction)
                Text(value).font(.system(.title3, design: .rounded).weight(.bold)).foregroundColor(TaskStyle.text).minimumScaleFactor(0.6).padding(12)
            }
            .frame(width: 104, height: 104)
            Text(label).font(.caption).foregroundColor(TaskStyle.dim).multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity)
    }
}

/// Rounded tile identifying a process: a symbol for well-known programs,
/// otherwise its initial on a colour derived from the name.
private struct ProcessGlyph: View {
    let name: String
    private var symbol: String? {
        let n = name.lowercased()
        if ["bash", "sh", "zsh", "dash", "fish", "ash", "login", "su", "sudo"].contains(n) { return "terminal.fill" }
        if n.hasPrefix("xorg") || n.hasPrefix("xvfb") || n == "x11vnc" || n.hasPrefix("xwayland") { return "display" }
        if n.contains("firefox") || n.contains("chrom") || n.contains("browser") { return "globe" }
        if n.hasPrefix("python") || n.hasPrefix("node") || n.hasPrefix("ruby") || n.hasPrefix("perl") || n == "java" { return "chevron.left.forwardslash.chevron.right" }
        if n.contains("gnome-shell") || n.contains("kwin") || n.contains("plasma") || n.contains("openbox") || n.contains("xfwm") || n.contains("hyprland") || n.contains("wayfire") || n == "i3" { return "macwindow" }
        if n.contains("dbus") || n.contains("systemd") || n.contains("logind") { return "gearshape.2.fill" }
        if n.contains("pulse") || n.contains("pipewire") { return "speaker.wave.2.fill" }
        if n.contains("pcmanfm") || n.contains("nautilus") || n.contains("dolphin") || n.contains("thunar") { return "folder.fill" }
        if n == "apt" || n == "apt-get" || n == "dpkg" || n == "pacman" || n == "dnf" || n == "apk" { return "shippingbox.fill" }
        return nil
    }
    private var color: Color {
        let palette: [Color] = [TaskStyle.frost, TaskStyle.green, Color(red: 0.75, green: 0.45, blue: 1), Color(red: 1, green: 0.6, blue: 0.25), Color(red: 1, green: 0.4, blue: 0.55), Color(red: 0.3, green: 0.8, blue: 0.85)]
        return palette[name.unicodeScalars.reduce(0) { ($0 &* 31 &+ Int($1.value)) & 0xffff } % palette.count]
    }
    var body: some View {
        RoundedRectangle(cornerRadius: 10, style: .continuous)
            .fill(color.opacity(0.18))
            .frame(width: 38, height: 38)
            .overlay(Group {
                if let symbol { Image(systemName: symbol).font(.system(size: 16, weight: .semibold)) }
                else { Text(String(name.prefix(1)).uppercased()).font(.system(size: 17, weight: .bold, design: .rounded)) }
            }.foregroundColor(color))
    }
}

struct TaskManagerView: View {
    @Environment(\.dismiss) private var dismiss
    @StateObject private var sampler = TaskSampler()
    @State private var tab = 0
    @State private var search = ""
    @State private var sort = 0   // 0 CPU, 1 memory, 2 PID, 3 name
    @State private var selected: GuestProcess?
    private let timer = Timer.publish(every: TaskSampler.interval, on: .main, in: .common).autoconnect()
    private let cores = Double(max(Int(ProcessInfo.processInfo.environment["LINUXRUNNER_CPU_CORES"] ?? "") ?? 4, 1))

    private let distribution = EnvironmentCatalog.activeName()

    private var shown: [GuestProcess] {
        let filtered = search.isEmpty ? sampler.processes : sampler.processes.filter { $0.name.localizedCaseInsensitiveContains(search) || String($0.id) == search }
        switch sort {
        case 1: return filtered.sorted { $0.privateKB > $1.privateKB }
        case 2: return filtered.sorted { $0.id < $1.id }
        case 3: return filtered.sorted { $0.name.lowercased() < $1.name.lowercased() }
        default: return filtered.sorted { $0.cpuPercent > $1.cpuPercent }
        }
    }
    private var totalCPU: Double { sampler.cpuHistory.last ?? 0 }
    private var privateKB: Double { Double(sampler.processes.reduce(0) { $0 + $1.privateKB }) }
    private var memoryLimitKB: Double {
        let configured = Double(ProcessInfo.processInfo.environment["LINUXRUNNER_MEMORY_MB"] ?? "") ?? 0
        return (configured > 0 ? configured : 4096) * 1024
    }

    var body: some View {
        NavigationView {
            ZStack {
                TaskStyle.base.ignoresSafeArea()
                VStack(spacing: 12) {
                    tabBar
                    switch tab {
                    case 1: processList
                    case 2: performance
                    default: overview
                    }
                }.padding(.top, 8)
            }
            .navigationTitle("Task Manager").navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
        }
        .navigationViewStyle(.stack)
        .preferredColorScheme(.dark)
        .onAppear { sampler.sample() }
        .onReceive(timer) { _ in sampler.sample() }
        .sheet(item: $selected) { ProcessDetailView(process: $0, sampler: sampler) }
    }

    private var tabBar: some View {
        HStack(spacing: 6) {
            ForEach(Array(["Overview", "Processes", "Performance"].enumerated()), id: \.offset) { index, title in
                Button { withAnimation(.easeInOut(duration: 0.2)) { tab = index } } label: {
                    Text(title).font(.subheadline.weight(.semibold))
                        .foregroundColor(tab == index ? LR.onAccent : TaskStyle.dim)
                        .frame(maxWidth: .infinity).padding(.vertical, 9)
                        .background(Capsule().fill(tab == index ? TaskStyle.frost : Color.clear))
                }.buttonStyle(.plain)
            }
        }
        .padding(4).background(Capsule().fill(TaskStyle.panel)).padding(.horizontal)
    }

    private func card<Content: View>(_ title: String, systemImage: String? = nil, @ViewBuilder _ content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 6) {
                if let systemImage { Image(systemName: systemImage).font(.caption.weight(.bold)).foregroundColor(TaskStyle.frost) }
                Text(title.uppercased()).font(.caption2.weight(.semibold)).foregroundColor(TaskStyle.dim)
            }
            content()
        }
        .frame(maxWidth: .infinity, alignment: .leading).padding(16)
        .background(RoundedRectangle(cornerRadius: 20, style: .continuous).fill(TaskStyle.panel))
    }
    private func tile(_ value: String, _ label: String, _ systemImage: String, _ color: Color) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Image(systemName: systemImage).font(.system(size: 15, weight: .semibold)).foregroundColor(color)
                .frame(width: 30, height: 30).background(Circle().fill(color.opacity(0.16)))
            Text(value).font(.system(.title3, design: .rounded).weight(.bold)).foregroundColor(TaskStyle.text).lineLimit(1).minimumScaleFactor(0.6)
            Text(label).font(.caption).foregroundColor(TaskStyle.dim).lineLimit(2)
        }
        .frame(maxWidth: .infinity, alignment: .leading).padding(14)
        .background(RoundedRectangle(cornerRadius: 20, style: .continuous).fill(TaskStyle.panel))
    }
    private static func bytes(_ kb: Double) -> String { kb >= 1024 * 1024 ? String(format: "%.1f GB", kb / 1048576) : kb >= 1024 ? String(format: "%.0f MB", kb / 1024) : String(format: "%.0f KB", kb) }

    private var overview: some View {
        let execution = LRRuntimeBridge.executionBackendStatus()
        let jit = (execution["active"] as? String) == "jit"
        let gpu = LRRuntimeBridge.gpuStatus() as? [String: Any] ?? [:]
        return ScrollView { VStack(spacing: 12) {
            card("Linux right now", systemImage: "waveform.path.ecg") {
                HStack {
                    RingGauge(fraction: totalCPU / (cores * 100), value: String(format: "%.0f%%", totalCPU), label: String(format: "CPU · %.0f cores = %.0f%%", cores, cores * 100), color: TaskStyle.frost)
                    RingGauge(fraction: privateKB / memoryLimitKB, value: Self.bytes(privateKB), label: "Memory · of \(Self.bytes(memoryLimitKB))", color: TaskStyle.green)
                }
            }
            LazyVGrid(columns: [GridItem(.flexible(), spacing: 12), GridItem(.flexible(), spacing: 12)], spacing: 12) {
                tile("\(sampler.processes.count)", "Processes", "square.stack.3d.up.fill", TaskStyle.frost)
                tile("\(sampler.processes.reduce(0) { $0 + $1.threads })", "Threads", "point.3.connected.trianglepath.dotted", Color(red: 0.75, green: 0.45, blue: 1))
                tile(sampler.footprint > 0 ? Self.bytes(Double(sampler.footprint) / 1024) : "—", "App memory (iOS)", "memorychip", TaskStyle.frost)
                tile((gpu["device"] as? Bool ?? false) ? "Metal GPU" : "Software", "Graphics", "cube.transparent.fill", (gpu["device"] as? Bool ?? false) ? TaskStyle.green : TaskStyle.dim)
            }
            card("Top processes", systemImage: "flame.fill") {
                ForEach(sampler.processes.sorted { $0.cpuPercent > $1.cpuPercent }.prefix(4)) { p in
                    Button { selected = p } label: { processRow(p, compact: true) }.buttonStyle(.plain)
                }
                if sampler.processes.isEmpty { Text("Linux is not running.").font(.callout).foregroundColor(TaskStyle.dim) }
            }
            card("LinuxRunner", systemImage: "cpu") {
                row("Distribution", distribution)
                row("Execution", (LRRuntimeBridge.jitStatusReport() as? [String: Any])?["state"] as? String ?? (jit ? "JIT" : "Interpreter"))
                row("Renderer", gpu["active"] as? String ?? "Software")
            }
        }.padding(.horizontal).padding(.bottom, 16) }
    }
    private func row(_ label: String, _ value: String) -> some View {
        HStack { Text(label).foregroundColor(TaskStyle.dim); Spacer(); Text(value).foregroundColor(TaskStyle.text).lineLimit(1) }.font(.callout)
    }

    private func processRow(_ p: GuestProcess, compact: Bool = false) -> some View {
        HStack(spacing: 12) {
            ProcessGlyph(name: p.name)
            VStack(alignment: .leading, spacing: 3) {
                Text(p.name).foregroundColor(TaskStyle.text).font(.body.weight(.medium)).lineLimit(1)
                if !compact { Text("PID \(p.id) · \(p.stateName) · \(p.threads) thread\(p.threads == 1 ? "" : "s")").font(.caption).foregroundColor(TaskStyle.dim) }
                GeometryReader { geo in
                    ZStack(alignment: .leading) {
                        Capsule().fill(TaskStyle.line)
                        Capsule().fill(p.cpuPercent > 50 ? TaskStyle.yellow : TaskStyle.frost)
                            .frame(width: geo.size.width * CGFloat(min(p.cpuPercent / 100, 1)))
                    }
                }.frame(height: 4)
            }
            Spacer(minLength: 8)
            VStack(alignment: .trailing, spacing: 3) {
                Text(String(format: "%.1f%%", p.cpuPercent)).foregroundColor(p.cpuPercent > 50 ? TaskStyle.yellow : TaskStyle.frost).font(.callout.monospacedDigit().weight(.semibold))
                Text(Self.bytes(Double(p.privateKB))).font(.caption.monospacedDigit()).foregroundColor(TaskStyle.dim)
            }
        }
        .padding(.vertical, compact ? 2 : 4)
        .contentShape(Rectangle())
    }

    private var processList: some View {
        VStack(spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass").foregroundColor(TaskStyle.dim)
                TextField("Search name or PID", text: $search).foregroundColor(TaskStyle.text).autocapitalization(.none).disableAutocorrection(true)
                if !search.isEmpty { Button { search = "" } label: { Image(systemName: "xmark.circle.fill").foregroundColor(TaskStyle.dim) } }
            }
            .padding(10).background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(TaskStyle.panel)).padding(.horizontal)
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(Array(["CPU", "Memory", "PID", "Name"].enumerated()), id: \.offset) { index, title in
                        Button { sort = index } label: {
                            Text(title).font(.caption.weight(.semibold)).padding(.horizontal, 12).padding(.vertical, 6)
                                .foregroundColor(sort == index ? LR.onAccent : TaskStyle.text)
                                .background(Capsule().fill(sort == index ? TaskStyle.frost : TaskStyle.panel))
                        }.buttonStyle(.plain)
                    }
                    Text("\(shown.count) of \(sampler.processes.count)").font(.caption).foregroundColor(TaskStyle.dim).padding(.leading, 4)
                }.padding(.horizontal)
            }
            List(shown) { p in
                Button { selected = p } label: { processRow(p) }
                    .listRowBackground(TaskStyle.panel)
            }
            .listStyle(.insetGrouped).modifier(LRListBackground())
        }
    }

    private var performance: some View {
        ScrollView { VStack(spacing: 12) {
            card("CPU · last 2 minutes", systemImage: "cpu") {
                HStack(alignment: .firstTextBaseline) {
                    Text(String(format: "%.0f%%", totalCPU)).font(.system(.largeTitle, design: .rounded).weight(.bold)).foregroundColor(TaskStyle.frost)
                    Spacer()
                    Text(String(format: "peak %.0f%%", sampler.cpuHistory.max() ?? 0)).font(.caption).foregroundColor(TaskStyle.dim)
                }
                AreaChart(values: sampler.cpuHistory, color: TaskStyle.frost).frame(height: 120)
                Text(String(format: "100%% = one core · %.0f guest cores", cores)).font(.caption).foregroundColor(TaskStyle.dim)
            }
            card("Memory · last 2 minutes", systemImage: "memorychip") {
                HStack(alignment: .firstTextBaseline) {
                    Text(String(format: "%.0f MB", sampler.memoryHistory.last ?? 0)).font(.system(.largeTitle, design: .rounded).weight(.bold)).foregroundColor(TaskStyle.green)
                    Spacer()
                    Text(String(format: "peak %.0f MB", sampler.memoryHistory.max() ?? 0)).font(.caption).foregroundColor(TaskStyle.dim)
                }
                AreaChart(values: sampler.memoryHistory, color: TaskStyle.green).frame(height: 120)
                Text("Private guest memory (shared mappings counted separately)").font(.caption).foregroundColor(TaskStyle.dim)
            }
            card("Notes", systemImage: "info.circle") {
                Text("GPU utilisation cannot be measured through public iOS APIs and is not shown. Values refresh every \(Int(TaskSampler.interval)) seconds.").font(.caption).foregroundColor(TaskStyle.dim)
            }
        }.padding(.horizontal).padding(.bottom, 16) }
    }
}

private struct DetailRow: View {   // LabeledContent needs iOS 16
    let label: String, value: String
    init(_ label: String, value: String) { self.label = label; self.value = value }
    var body: some View { HStack { Text(label); Spacer(); Text(value).foregroundColor(.secondary) } }
}

private struct ProcessDetailView: View {
    let process: GuestProcess
    @ObservedObject var sampler: TaskSampler
    @Environment(\.dismiss) private var dismiss
    @State private var confirm: Bool?   // false: terminate, true: force
    @State private var result: String?
    var body: some View {
        NavigationView {
            LRList {
                Section("Process") {
                    DetailRow("Name", value: process.name); DetailRow("PID", value: "\(process.id)")
                    DetailRow("Parent PID", value: "\(process.ppid)"); DetailRow("User ID", value: "\(process.uid)")
                    DetailRow("State", value: process.stateName); DetailRow("Threads", value: "\(process.threads)")
                }
                Section("Resources") {
                    DetailRow("CPU now", value: String(format: "%.1f%% of a core", process.cpuPercent))
                    DetailRow("CPU time", value: String(format: "%.1f s", Double(process.cpuMs) / 1000))
                    DetailRow("Private memory", value: "\(process.privateKB / 1024) MB")
                    DetailRow("Shared mappings", value: "\(process.sharedKB / 1024) MB")
                    DetailRow("Mapped address space", value: "\(process.mappedKB / 1024) MB")
                }
                Section {
                    Button("End Process (SIGTERM)") { confirm = false }.disabled(process.id <= 1)
                    Button("Force Kill (SIGKILL)", role: .destructive) { confirm = true }.disabled(process.id <= 1)
                    if let result { Text(result).font(.caption).foregroundColor(.secondary) }
                } footer: { Text(process.id <= 1 ? "PID 1 runs the Linux session and cannot be ended here." : "Ending a desktop component (window manager, panel, compositor) can close the desktop session.") }
            }
            .navigationTitle(process.name).navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
            .confirmationDialog(confirm == true ? "Force kill \(process.name)?" : "End \(process.name)?", isPresented: Binding(get: { confirm != nil }, set: { if !$0 { confirm = nil } }), titleVisibility: .visible) {
                Button(confirm == true ? "Force Kill" : "End Process", role: .destructive) {
                    let force = confirm == true
                    result = LRRuntimeBridge.terminateProcess(Int32(process.id), force: force) ? (force ? "SIGKILL sent." : "SIGTERM sent.") : "The process has already exited."
                    sampler.sample()
                }
            } message: { Text(confirm == true ? "The process stops immediately without saving." : "The process is asked to quit and may save its state.") }
        }
    }
}


/// Safe mode / stopped-Linux card on the home screen. A failed distribution
/// start never locks the user out: Settings and environments stay reachable,
/// Linux starts only when the user asks, and diagnostics are one tap away.
private struct RecoveryCard: View {
    let reason: String
    let halted: Bool
    let canStart: Bool
    let environments: [(String, String)]
    let next: String?
    let start: () -> Void
    let choose: (String) -> Void
    let manage: AnyView?   // the environment's page: Continue Setup / Repair, Delete (each confirmed there)
    let showDiagnostics: () -> Void
    let dismiss: () -> Void
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Label(halted ? "Linux stopped" : "Safe Mode", systemImage: halted ? "exclamationmark.octagon.fill" : "lifepreserver.fill")
                .font(.headline).foregroundColor(halted ? .lrBad : .lrWarning)
            Text(reason).font(.subheadline)
            Text(halted
                 ? "LinuxRunner stays open and your files are kept. Close and reopen LinuxRunner to start Linux again. If Linux stopped while starting, the next launch opens in Safe Mode so you can choose another environment first."
                 : "Linux was not started automatically so you can choose what to do. Your files are kept.")
                .font(.footnote).foregroundColor(.secondary)
            if environments.count > 1 {
                Menu {
                    ForEach(environments, id: \.1) { item in
                        Button { choose(item.1) } label: { Label(item.0, systemImage: next == item.1 ? "checkmark" : "circle") }
                    }
                } label: {
                    Label("Start with: " + (environments.first { $0.1 == next }?.0 ?? "current"), systemImage: "arrow.triangle.swap").font(.subheadline)
                }
            }
            if let manage = manage {
                NavigationLink(destination: manage) { Label("Repair or Reset This Environment", systemImage: "wrench.and.screwdriver").font(.subheadline) }
            }
            HStack(spacing: 10) {
                if canStart && !halted {
                    Button(action: start) { Label("Start Linux", systemImage: "play.fill") }.buttonStyle(.lrPrimary)
                }
                Button(action: showDiagnostics) { Label("Diagnostics", systemImage: "stethoscope") }.buttonStyle(.lrSecondary)
                Spacer()
                if !halted { Button("Dismiss", action: dismiss).font(.footnote) }
            }
        }
        .padding(14).frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill((halted ? LR.bad : LR.warning).opacity(0.12)))
        .accessibilityIdentifier("RecoveryCard")
    }
}
