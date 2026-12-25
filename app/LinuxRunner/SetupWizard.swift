import SwiftUI
import UniformTypeIdentifiers

// Guided setup: Welcome → Distribution → Install Linux → (restart into it) →
// Account → Desktop → Finish → Open Desktop. Uses the verified installers, the
// native account setup (password hashed in the app; tools installed if absent)
// and the same desktop-profile repair as Open Desktop. It opens by itself only
// when no Linux environment exists; existing environments, homes and accounts
// are never modified, and an existing account can be used as it is.
enum SetupStep: String { case welcome, distribution, install, relaunch, account, desktop, done }

struct SetupWizardView: View {
    @ObservedObject var manager: EnvironmentManager
    var openDesktop: () -> Void
    @Environment(\.dismiss) private var dismiss
    @AppStorage("LinuxRunnerSetup.step") private var stepRaw = SetupStep.welcome.rawValue
    @AppStorage("LinuxRunnerSetup.distribution") private var distribution = "debian"
    @AppStorage("LinuxRunnerSetup.root") private var setupRoot = ""
    @StateObject private var debian = DebianInstaller()
    @StateObject private var arch = ArchInstaller()
    @StateObject private var fedora = FedoraInstaller()
    @StateObject private var kali = KaliInstaller()
    @StateObject private var ubuntu = UbuntuInstaller()
    @StateObject private var voidInstaller = VoidInstaller()
    @StateObject private var nixosInstaller = ImageDistroInstaller(.nixos)
    @StateObject private var manjaroInstaller = ImageDistroInstaller(.manjaro)
    @StateObject private var opensuseInstaller = ImageDistroInstaller(.opensuse)
    @StateObject private var gentooInstaller = ImageDistroInstaller(.gentoo)
    private var imageInstaller: ImageDistroInstaller? { ["nixos": nixosInstaller, "manjaro": manjaroInstaller, "opensuse": opensuseInstaller, "gentoo": gentooInstaller][distribution] }
    @StateObject private var steamos = SteamOSInstaller()
    @State private var steamOSImporter = false
    @State private var username = ""
    @State private var password = ""
    @State private var confirmation = ""
    @State private var administrator = true
    @State private var working: String?
    @State private var problem: String?
    @State private var desktopReady = false
    /// The user goes on without a desktop (or the distribution has none).
    @AppStorage("LinuxRunnerSetup.terminalOnly") private var terminalOnly = false
    @State private var extraDesktops: Set<String> = []
    @State private var chosenDesktop = "linuxrunner"
    private var step: SetupStep { SetupStep(rawValue: stepRaw) ?? .welcome }
    /// Any installer at work: setup must not be closed or a second one started.
    private var installing: Bool {
        debian.running || arch.running || fedora.running || kali.running || ubuntu.running || voidInstaller.running || steamos.running
            || nixosInstaller.running || manjaroInstaller.running || opensuseInstaller.running || gentooInstaller.running || manager.busy
    }

    var body: some View {
        NavigationView {
            LRForm { content }
                .navigationTitle(title)
                .toolbar { ToolbarItem(placement: .cancellationAction) { Button(step == .done ? "Close" : "Later") { dismiss() }.disabled(working != nil || installing) } }
        }
        .navigationViewStyle(.stack)
        .overlay(alignment: .bottom) { InstallProgressCard() }
        .interactiveDismissDisabled(working != nil || installing)
        .onAppear(perform: resume)
        .fileImporter(isPresented: $steamOSImporter, allowedContentTypes: [.data], allowsMultipleSelection: false) { result in
            switch result {
            case .success(let urls): if let source = urls.first { installSteamOS(from: source) }
            case .failure(let error): problem = error.localizedDescription
            }
        }
    }

    private var title: String {
        switch step {
        case .welcome: return "Welcome"; case .distribution: return "Choose Linux"; case .install: return "Install Linux"
        case .relaunch: return "Restart LinuxRunner"; case .account: return "Your Account"; case .desktop: return "Desktop"; case .done: return "Ready"
        }
    }

    @ViewBuilder private var content: some View {
        switch step {
        case .welcome:
            Section {
                VStack(spacing: 14) {
                    LRIconTile(symbol: "terminal.fill", tint: .accentColor, size: 72)
                    Text("Linux on your \(UIDevice.current.userInterfaceIdiom == .pad ? "iPad" : "iPhone")").font(.title2.weight(.bold))
                    Text("Setup installs a Linux distribution, creates your account and adds a desktop. You can change all of it later.")
                        .font(.subheadline).foregroundStyle(.secondary).multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true)
                }.frame(maxWidth: .infinity).padding(.vertical, 20)
            } footer: {
                if !manager.environments.isEmpty { Text("Distributions you already installed keep their files and accounts.") }
            }
            mainButton("Continue") { stepRaw = SetupStep.distribution.rawValue }
        case .distribution:
            let installed = manager.environments.filter { ($0.flavor ?? $0.distributionID ?? "alpine") == distribution }
            Section { ForEach(CatalogDistribution.all.filter { !$0.experimental }) { distributionRow($0) } }
            Section { ForEach(CatalogDistribution.all.filter(\.experimental)) { distributionRow($0) } } header: { Text("Experimental") } footer: {
                Text("iOS has no Linux kernel to change: kernel modules, raw packet capture and monitor-mode Wi-Fi do not work in any distribution.")
            }
            if !installed.isEmpty {
                Section {
                    ForEach(installed) { environment in
                        Button { configureExisting(environment) } label: { Label("Set Up \(environment.name)", systemImage: "wrench.and.screwdriver") }
                    }
                } header: { Text("Already Installed") } footer: { Text("Uses the existing files and accounts. Changing distribution takes effect after LinuxRunner restarts.") }
            }
            mainButton(installed.isEmpty ? "Continue" : "Install Another") { stepRaw = SetupStep.install.rawValue }
        case .install: install
        case .relaunch:
            Section {
                VStack(spacing: 14) {
                    LRIconTile(symbol: "arrow.clockwise", tint: .accentColor, size: 64)
                    Text("Close and reopen LinuxRunner").font(.title3.weight(.semibold))
                    Text("Linux is installed. Swipe LinuxRunner away in the app switcher, then open it again. Setup continues with your account.")
                        .font(.subheadline).foregroundStyle(.secondary).multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true)
                }.frame(maxWidth: .infinity).padding(.vertical, 20)
            }
        case .account: account
        case .desktop: desktop
        case .done:
            Section {
                VStack(spacing: 14) {
                    LRIconTile(symbol: "checkmark", tint: .lrGood, size: 64)
                    Text("Linux is ready").font(.title3.weight(.semibold))
                    Text("Find more programs in the App Store on Home.").font(.subheadline).foregroundStyle(.secondary).multilineTextAlignment(.center)
                }.frame(maxWidth: .infinity).padding(.vertical, 20)
            }
            if terminalOnly { mainButton("Done") { finish() } }
            else { mainButton("Open Desktop", enabled: LRRuntimeBridge.isRunning()) { finish(); openDesktop() } }
        }
        if let working { Section { HStack(spacing: 12) { ProgressView(); Text(working) } } }
        if let problem { Section { Label(problem, systemImage: "exclamationmark.triangle.fill").font(.footnote).foregroundStyle(.lrWarning) } }
    }
    private func finish() { stepRaw = SetupStep.welcome.rawValue; setupRoot = ""; dismiss() }
    /// One clear next step per page, full width under the content.
    private func mainButton(_ title: String, enabled: Bool = true, action: @escaping () -> Void) -> some View {
        Section {
            Button(action: action) { Text(title).font(.headline).frame(maxWidth: .infinity, minHeight: 36) }
                .buttonStyle(.lrPrimary).disabled(!enabled)
                .listRowInsets(EdgeInsets()).listRowBackground(Color.clear)
        }
    }
    private func distributionRow(_ item: CatalogDistribution) -> some View {
        let selected = distribution == item.id
        return Button { distribution = item.id } label: {
            HStack(spacing: 12) {
                DistroBadge(distributionID: item.id, size: 38)
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(item.name).font(.subheadline.weight(.semibold)).foregroundColor(.primary).lineLimit(1).minimumScaleFactor(0.8)
                        if item.recommended { StatusChip(text: "Recommended", color: .accentColor).fixedSize() }
                    }
                    Text(item.detail).font(.caption).foregroundColor(.secondary).multilineTextAlignment(.leading).fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 4)
                Image(systemName: selected ? "checkmark.circle.fill" : "circle").font(.title3).foregroundColor(selected ? .accentColor : Color(.tertiaryLabel))
            }.contentShape(Rectangle())
        }
        .buttonStyle(.plain).accessibilityElement(children: .combine).accessibilityAddTraits(selected ? .isSelected : [])
    }

    @ViewBuilder private var install: some View {
        let free = (try? LRRuntimeBridge.managedStorageURL().resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]).volumeAvailableCapacityForImportantUsage) ?? 0
        let manifest = try? DebianManifest.load()
        let steamManifest = try? SteamOSManifest.load()
        let alpineBytes = Int64((try? Bundle.main.url(forResource: "root", withExtension: "tar.gz")?.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
        let download = distribution == "debian" ? (manifest?.downloadBytes ?? 0) : distribution == "fedora" ? FedoraImage.bytes : distribution == "kali" ? KaliImage.bytes : ["ubuntu", "pop", "zorin"].contains(distribution) ? UbuntuImage.base(for: UbuntuFlavor(rawValue: distribution)).bytes : distribution == "void" ? VoidImage.bytes : distribution == "nixos" ? ImageDistribution.nixos.bytes : distribution == "manjaro" ? ImageDistribution.manjaro.bytes : distribution == "opensuse" ? 41_000_000 : distribution == "gentoo" ? 247_000_000 : 0
        let installed = distribution == "debian" ? (manifest?.installedBytes ?? 0) : alpineBytes * 3
        Section("Storage") {
            row("Download", downloadText(download, steamManifest))
            row("Installed size", installedText(installed, steamManifest))
            row("Free space", ByteCountFormatter.string(fromByteCount: free, countStyle: .file))
        }
        if distribution == "debian" {
            installSection("Debian", debian.running, debian.message, debian.fraction, debian.failure, needs: max(Int64(1 << 30), download + installed), free: free,
                           note: "Official Debian packages, checked against Debian's signed index. The desktop and sound are added in a later step.") { debian.cancel() }
        } else if distribution == "arch" {
            installSection("Arch Linux ARM", arch.running, arch.message, arch.fraction, arch.failure, needs: 1_500_000_000, free: free,
                           note: "Official signed packages. Packages already downloaded are kept if you try again.") { arch.cancel() }
        } else if distribution == "fedora" {
            installSection("Fedora", fedora.running, fedora.message, fedora.fraction, fedora.failure, needs: 2_000_000_000, free: free,
                           note: "Fedora's official ARM64 image, checked against Fedora's signature. Sound is not tested on Fedora yet.") { fedora.cancel() }
        } else if distribution == "kali" {
            installSection("Kali Linux", kali.running, kali.message, kali.fraction, kali.failure, needs: 2_000_000_000, free: free,
                           note: "Kali's official ARM64 image (\(KaliImage.version)), checked against its published checksum. The preset passwords are locked; you create your own account next.") { kali.cancel() }
        } else if ["ubuntu", "pop", "zorin"].contains(distribution) {
            let flavor = UbuntuFlavor(rawValue: distribution)
            installSection(flavor?.name ?? "Ubuntu", ubuntu.running, ubuntu.message, ubuntu.fraction, ubuntu.failure, needs: 2_000_000_000, free: free,
                           note: flavor.map { "Ubuntu 24.04 from Canonical, checked against its signed checksum. \($0.vendor) is added with the desktop in a later step." }
                               ?? "Ubuntu \(UbuntuImage.resolute.version) LTS from Canonical, checked against its signed checksum.") { ubuntu.cancel() }
        } else if distribution == "void" {
            installSection("Void Linux", voidInstaller.running, voidInstaller.message, voidInstaller.fraction, voidInstaller.failure, needs: 1_500_000_000, free: free,
                           note: "Void's official ARM64 image (\(VoidImage.version)), checked against its signed checksum. The preset password is locked; you create your own account next.") { voidInstaller.cancel() }
        } else if let installer = imageInstaller {
            installSection(installer.image.name, installer.running, installer.message, installer.fraction, installer.failure, needs: installer.image.minimumFree, free: free,
                           note: installer.image.source + (distribution == "gentoo" ? " Terminal only; no desktop yet." : "")) { installer.cancel() }
        } else if distribution == "steamos" {
            Section {
                Text(steamos.message)
                if steamos.running {
                    ProgressView(value: steamos.fraction)
                    Button("Cancel Installation", role: .destructive) { steamos.cancel() }
                } else {
                    let required = steamManifest?.directRequiredFreeBytes(imagePresent: steamManifest.flatMap { SteamOSInstaller.downloadedImage($0) } != nil) ?? .max
                    Button(steamos.failure == nil ? "Install SteamOS" : "Try Again") { installSteamOSFromValve() }
                        .disabled(steamManifest?.supportsDirectInstall != true || free < required)
                    if free < required, required != .max {
                        Text("Needs " + ByteCountFormatter.string(fromByteCount: required, countStyle: .file) + " free while installing; about " + ByteCountFormatter.string(fromByteCount: steamManifest?.streamInstalledBytes ?? 0, countStyle: .file) + " stays in use afterwards.").foregroundStyle(.secondary)
                    }
                    if FileManager.default.fileExists(atPath: SteamOSInstaller.preparedArchiveURL.path) {
                        Button("Install Prepared SteamOS Archive") { installSteamOS(from: SteamOSInstaller.preparedArchiveURL) }
                            .disabled(steamManifest == nil || free < (steamManifest?.requiredFreeBytes ?? Int64.max))
                    }
                }
                if let failure = steamos.failure { Text(failure).foregroundStyle(.lrBad) }
                if steamManifest == nil { Text("This build has no supported SteamOS manifest.").foregroundStyle(.secondary) }
            } footer: { Text("Valve's own ARM64 recovery image, checked against its published checksum, with the Plasma desktop. Not an official SteamOS port; Steam games do not run. Keep LinuxRunner open while it installs.") }
        } else if distribution == "alpine" {
            if manager.busy { Section { HStack(spacing: 12) { ProgressView(); Text("Unpacking Alpine Linux…") } } }
            else {
                if let error = manager.error { Section { Label(error, systemImage: "exclamationmark.triangle.fill").font(.footnote).foregroundStyle(.lrWarning) } }
                mainButton("Install Alpine Linux") { startInstall() }
            }
        }
    }

    /// The same install page for every distribution: one button, then progress.
    @ViewBuilder private func installSection(_ name: String, _ running: Bool, _ message: String, _ fraction: Double, _ failure: String?,
                                             needs: Int64, free: Int64, note: String, cancel: @escaping () -> Void) -> some View {
        if running {
            Section {
                VStack(alignment: .leading, spacing: 10) {
                    HStack { Text("Installing \(name)").font(.headline); Spacer(); Text("\(Int(fraction * 100))%").font(.subheadline.monospacedDigit()).foregroundStyle(.secondary) }
                    ProgressView(value: min(max(fraction, 0), 1))
                    Text(message).font(.footnote).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }.padding(.vertical, 6)
                Button("Cancel", role: .destructive, action: cancel)
            } footer: { Text("Keep LinuxRunner open until it finishes.") }
        } else {
            if let failure { Section { Label(failure, systemImage: "exclamationmark.triangle.fill").font(.footnote).foregroundStyle(.lrWarning) } }
            Section {
                if free < needs {
                    Label("Not enough free space: \(ByteCountFormatter.string(fromByteCount: needs, countStyle: .file)) needed.", systemImage: "internaldrive").font(.footnote).foregroundStyle(.lrWarning)
                }
            } footer: { Text(note) }
            mainButton(failure == nil ? "Install \(name)" : "Try Again", enabled: free >= needs) { startInstall() }
        }
    }
    private func downloadText(_ bytes: Int64, _ steam: SteamOSManifest?) -> String {
        switch distribution {
        case "alpine": return "None, included in the app"
        case "arch": return "Shown when it starts"
        case "steamos":
            if steam.flatMap({ SteamOSInstaller.downloadedImage($0) }) != nil { return "Already downloaded" }
            return ByteCountFormatter.string(fromByteCount: steam?.source?.bytes ?? 0, countStyle: .file)
        default: return ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
        }
    }
    private func installedText(_ bytes: Int64, _ steam: SteamOSManifest?) -> String {
        switch distribution {
        case "debian", "alpine": return ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
        case "steamos": return ByteCountFormatter.string(fromByteCount: steam?.installedBytes ?? 0, countStyle: .file)
        case "nixos": return "About 1.1 GB"
        case "gentoo": return "About 1.5 GB"
        case "kali": return "About 0.9 GB"
        case "arch", "void", "opensuse": return "Needs 1.5 GB free"
        default: return "Needs 2 GB free"
        }
    }

    @ViewBuilder private var account: some View {
        if !LRRuntimeBridge.isRunning() || (!setupRoot.isEmpty && LRRuntimeBridge.activeRootName() != setupRoot) {
            Section { Text("Close LinuxRunner completely and open it again to continue.") }
        } else {
            let existing = LRRuntimeBridge.linuxAccounts().filter { $0["name"] != "root" && ($0["uid"].flatMap(Int.init) ?? 0) >= 1000 }
            if !existing.isEmpty {
                Section("Use an existing account") {
                    ForEach(existing, id: \.self) { account in Button(account["name"] ?? "") { useAccount(account["name"] ?? "") }.disabled(working != nil) }
                }
            }
            Section(existing.isEmpty ? "Create your account" : "Or create a new account") {
                TextField("Username", text: $username).textInputAutocapitalization(.never).autocorrectionDisabled().textContentType(.username)
                SecureField("Password", text: $password).textContentType(.newPassword)
                SecureField("Confirm password", text: $confirmation).textContentType(.newPassword)
                Toggle("Administrator (can use sudo)", isOn: $administrator)
                Button { createAccount() } label: { Text("Create Account").fontWeight(.semibold).frame(maxWidth: .infinity) }.disabled(working != nil || username.isEmpty || password.isEmpty || password != confirmation)
                if !confirmation.isEmpty && password != confirmation { Text("The passwords do not match.").font(.footnote).foregroundStyle(.lrWarning) }
            }
            Section { Text("Usernames use lowercase letters, digits, - and _. Linux stores only a hash of the password.").font(.footnote).foregroundStyle(.secondary) }
        }
    }

    @ViewBuilder private var desktop: some View {
        if LRRuntimeBridge.activeEnvironmentIsSteamOS() {
            Section {
                Label("SteamOS Plasma X11", systemImage: "desktopcomputer")
                Text("SteamOS comes with the Plasma desktop.")
                if desktopReady { Label("Desktop components checked", systemImage: "checkmark"); Button("Continue") { terminalOnly = false; stepRaw = SetupStep.done.rawValue } }
                else { Button("Check SteamOS Desktop") { prepareDesktop() }.disabled(working != nil) }
            }
        } else if DesktopCatalog.offered(DesktopCatalog.activeDistribution()).isEmpty {
            Section {
                Label("\(DesktopCatalog.distributionName(DesktopCatalog.activeDistribution())) is terminal only", systemImage: "terminal")
            } footer: { Text("No desktop works on it in LinuxRunner yet.") }
            mainButton("Continue") { terminalOnly = true; stepRaw = SetupStep.done.rawValue }
        } else {
        let distro = DesktopCatalog.activeDistribution()
        Section(header: Text("Choose a Desktop"), footer: Text("The first installation takes longer: it also adds what every desktop needs. You can add or switch desktops later in Settings.")) {
            // Only desktops this distribution can install and start are listed.
            ForEach(DesktopCatalog.options.filter { DesktopCatalog.unavailableReason($0.id, distro) == nil }) { option in desktopChoiceRow(option, distro: distro) }
        }
        .onAppear {
            // Each distribution's own desktop is the default: Kali's Xfce, Zorin Desktop on Zorin OS.
            if (distro == "kali" || distro == "void") && chosenDesktop == "linuxrunner" { chosenDesktop = "xfce" }
            if LRRuntimeBridge.activeFlavor() == "zorin" && chosenDesktop == "linuxrunner" { chosenDesktop = "gnome" }
            // Pop!_OS: Xfce until COSMIC's panel and dock are shown (COSMIC stays
            // selectable as experimental).
            if LRRuntimeBridge.activeFlavor() == "pop" && chosenDesktop == "linuxrunner" { chosenDesktop = "xfce" }
        }
        Section {
            let chosen = DesktopCatalog.option(chosenDesktop)
            if let working {
                HStack { ProgressView(); Text(working).font(.callout) }
            } else if desktopReady && DesktopCatalog.isInstalled(chosen.id) {
                Label("\(chosen.title) is installed and selected", systemImage: "checkmark.circle.fill")
                Button("Continue") { terminalOnly = false; stepRaw = SetupStep.done.rawValue }
            } else {
                Button(DesktopCatalog.isInstalled(chosen.id) && desktopReady ? "Use \(chosen.title)" : "Install \(chosen.title)") { installChosenDesktop() }
                    .disabled(DesktopCatalog.unavailableReason(chosen.id, distro) != nil)
                if problem != nil { Button("Retry") { installChosenDesktop() } }
                Button("Skip, Use the Terminal Only") { problem = nil; terminalOnly = true; stepRaw = SetupStep.done.rawValue }.foregroundColor(.secondary)
            }
        } footer: {
            if problem != nil { Text("Package Tools (in Distributions, under this distribution) can check and repair packages without deleting your files.") }
        }
        if distro == "kali" && desktopReady {
            Section(header: Text("Kali Tools (Optional)"), footer: Text("Kali's standard tools: about 1.5 GB to download, 6 GB installed. Monitor-mode Wi-Fi and raw packet capture do not work on iOS.")) {
                if LRRuntimeBridge.kaliToolsInstalled() || extraDesktops.contains("kali-tools") { Label("Kali standard tools installed", systemImage: "checkmark") }
                else {
                    Button("Install Kali Standard Tools") {
                        problem = nil; working = "Kali tools: starting"
                        LRRuntimeBridge.installKaliTools({ working = "Kali tools: \($0)" }) { error in
                            working = nil
                            if let error { problem = error.localizedDescription } else { extraDesktops.insert("kali-tools") }
                        }
                    }.disabled(working != nil)
                }
            }
        }
        }
    }

    @ViewBuilder private func desktopChoiceRow(_ option: DesktopOption, distro: String) -> some View {
        let reason = DesktopCatalog.unavailableReason(option.id, distro)
        let selected = chosenDesktop == option.id && reason == nil
        Button { if reason == nil { chosenDesktop = option.id; problem = nil } } label: {
            HStack(alignment: .top, spacing: 12) {
                DesktopBadge(desktopID: option.id, size: 40)
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        Text(option.title).foregroundStyle(reason == nil ? Color.primary : Color.secondary)
                        ForEach(option.badges(distro), id: \.self) { badge in
                            Text(badge).font(.caption2.weight(.semibold)).padding(.horizontal, 6).padding(.vertical, 2)
                                .background(Capsule().fill((badge == "Recommended" ? Color.accentColor : Color.secondary).opacity(0.15)))
                        }
                        if DesktopCatalog.isInstalled(option.id) && desktopReady { Text("Installed").font(.caption2).foregroundStyle(.lrGood) }
                    }
                    Text(option.detail).font(.caption).foregroundStyle(.secondary)
                    if let reason { Label(reason, systemImage: "info.circle").font(.caption).foregroundStyle(.lrWarning) }
                }
                Spacer(minLength: 4)
                Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                    .foregroundStyle(reason == nil ? Color.accentColor : Color.secondary).font(.title3)
            }
        }
        .disabled(working != nil || reason != nil)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityHint(reason ?? "Selects this desktop")
    }

    private func row(_ title: String, _ value: String) -> some View { HStack { Text(title); Spacer(); Text(value).foregroundStyle(.secondary) } }

    private func resume() {
        if step == .relaunch, LRRuntimeBridge.isRunning(), LRRuntimeBridge.activeRootName() == setupRoot { stepRaw = SetupStep.account.rawValue }
    }

    private func configureExisting(_ environment: LinuxEnvironment) {
        problem = nil; desktopReady = false
        setupRoot = environment.rootfsName
        distribution = environment.flavor ?? environment.distributionID ?? "alpine"
        LRRuntimeBridge.setNextRootName(environment.rootfsName)
        stepRaw = manager.active(environment) ? SetupStep.account.rawValue : SetupStep.relaunch.rawValue
    }

    private func startInstall() {
        guard !installing else { return }
        problem = nil
        let known = Set(manager.environments.map(\.rootfsName))
        let finish: (String) -> Void = { root in
            setupRoot = root; LRRuntimeBridge.setNextRootName(root)
            stepRaw = (LRRuntimeBridge.isRunning() && LRRuntimeBridge.activeRootName() == root) ? SetupStep.account.rawValue : SetupStep.relaunch.rawValue
        }
        if distribution == "debian" {
            debian.install { environment in manager.acceptInstalled(environment); finish(environment.rootfsName) }
        } else if distribution == "arch" {
            arch.install { environment in manager.acceptInstalled(environment); finish(environment.rootfsName) }
        } else if distribution == "fedora" {
            fedora.install { environment in manager.acceptInstalled(environment); finish(environment.rootfsName) }
        } else if distribution == "kali" {
            kali.install { environment in manager.acceptInstalled(environment); finish(environment.rootfsName) }
        } else if ["ubuntu", "pop", "zorin"].contains(distribution) {
            ubuntu.flavor = UbuntuFlavor(rawValue: distribution)
            ubuntu.install { environment in manager.acceptInstalled(environment); finish(environment.rootfsName) }
        } else if distribution == "void" {
            voidInstaller.install { environment in manager.acceptInstalled(environment); finish(environment.rootfsName) }
        } else if let installer = imageInstaller {
            installer.install { environment in manager.acceptInstalled(environment); finish(environment.rootfsName) }
        } else if distribution == "alpine" {
            manager.error = nil; manager.create(name: "Alpine Linux")
            Task { @MainActor in
                while manager.busy { try? await Task.sleep(nanoseconds: 300_000_000) }
                if let created = manager.environments.first(where: { !known.contains($0.rootfsName) }) { finish(created.rootfsName) }
            }
        } else { problem = "Choose a supported Linux distribution before installing." }
    }

    private func installSteamOSFromValve() {
        guard !installing else { return }
        problem = nil
        steamos.installFromValve { environment in
            manager.acceptInstalled(environment)
            setupRoot = environment.rootfsName
            LRRuntimeBridge.setNextRootName(environment.rootfsName)
            stepRaw = SetupStep.relaunch.rawValue
        }
    }

    private func installSteamOS(from source: URL) {
        guard !installing else { return }
        problem = nil
        steamos.install(source: source) { environment in
            manager.acceptInstalled(environment)
            setupRoot = environment.rootfsName
            LRRuntimeBridge.setNextRootName(environment.rootfsName)
            stepRaw = SetupStep.relaunch.rawValue
        }
    }

    private func createAccount() {
        problem = nil; working = "Preparing"
        LRRuntimeBridge.createLinuxUser(username, password: password, administrator: administrator, progress: { working = $0 }) { error in
            working = nil
            if let error { problem = error.localizedDescription; return }
            password = ""; confirmation = ""
            useAccount(username)
        }
    }

    private func useAccount(_ name: String) {
        do { try LRRuntimeBridge.setDefaultLinuxUser(name); problem = nil; stepRaw = SetupStep.desktop.rawValue }
        catch { problem = error.localizedDescription }
    }

    // Base components first (every desktop session uses them), then the chosen
    // desktop. Stages are numbered so progress is meaningful; failures keep the
    // log and leave the previous desktop selected.
    private func installChosenDesktop() {
        let option = DesktopCatalog.option(chosenDesktop)
        guard DesktopCatalog.unavailableReason(option.id, DesktopCatalog.activeDistribution()) == nil else { return }
        let needsExtra = option.id != "linuxrunner" && !DesktopCatalog.isInstalled(option.id)
        let total = needsExtra ? 2 : 1
        problem = nil; working = "Step 1 of \(total) · Desktop components: starting"
        LRRuntimeBridge.prepareDesktopProfile({ working = "Step 1 of \(total) · Desktop components: \($0)" }) { error in
            if let error { working = nil; problem = error.localizedDescription; return }
            desktopReady = true
            guard needsExtra, let install = DesktopCatalog.installer(option.id) else { selectDesktop(option.id); return }
            working = "Step 2 of 2 · \(option.title): starting"
            install({ working = "Step 2 of 2 · \(option.title): \($0)" }) { error in
                if let error { working = nil; problem = error.localizedDescription; return }
                selectDesktop(option.id)
            }
        }
    }

    // SteamOS: the image already contains Plasma; this only runs its
    // offline profile check (steamos-profile.sh) and selects Plasma.
    private func prepareDesktop() {
        problem = nil; working = "Checking the SteamOS desktop"
        LRRuntimeBridge.prepareDesktopProfile({ working = $0 }) { error in
            working = nil
            if let error { problem = error.localizedDescription } else { desktopReady = true; selectDesktop("plasma") }
        }
    }

    private func selectDesktop(_ id: String) {
        working = nil
        // Same per-environment choice as Settings › Desktop Environment.
        UserDefaults.standard.set(id, forKey: "LinuxRunnerDesktop.environment." + LRRuntimeBridge.activeRootName())
        extraDesktops.insert(id)
    }
}

struct DesktopOption: Identifiable {
    let id: String
    let title: String
    let detail: String
    let experimental: Bool
    let lightweight: Bool
    func badges(_ distro: String) -> [String] {
        var b: [String] = []
        if id == "linuxrunner" { b.append("Recommended") }
        if lightweight { b.append("Lightweight") }
        if experimental { b.append("Experimental") }
        return b
    }
}

// What each distribution can actually install and start, matching
// desktop-profile.sh. Pickers list only the available ones.
enum DesktopCatalog {
    static var options: [DesktopOption] { [
        DesktopOption(id: "linuxrunner", title: "LinuxRunner Desktop", detail: "Openbox with a panel and file manager. Fastest start and lowest memory use; best for first-time Linux users.", experimental: false, lightweight: true),
        DesktopOption(id: "xfce", title: "Xfce", detail: "The Xfce desktop: panel, menu, Thunar file manager and settings. On Kali, Kali's own desktop with its menu, themes and wallpaper.", experimental: false, lightweight: true),
        DesktopOption(id: "lxqt", title: "LXQt", detail: "A light, traditional Qt desktop with a start menu, panel and file manager.", experimental: false, lightweight: true),
        DesktopOption(id: "i3", title: "i3", detail: "An X11 tiling window manager. Super+Enter opens a terminal; Super+D opens the application launcher.", experimental: true, lightweight: true),
        LRRuntimeBridge.activeFlavor() == "zorin"
            ? DesktopOption(id: "gnome", title: "Zorin Desktop", detail: "Zorin OS's own desktop: GNOME Shell with the Zorin menu, taskbar, desktop icons, tiling and Zorin themes. Requires a regular user and substantial memory.", experimental: true, lightweight: false)
            : DesktopOption(id: "gnome", title: "Ubuntu GNOME", detail: "Ubuntu's GNOME Shell on Wayland, with its dock, Yaru theme and wallpapers. Requires a regular user and substantial memory.", experimental: true, lightweight: false),
        DesktopOption(id: "wayfire", title: "Wayfire", detail: "A Wayland compositor with a panel and dock, running in the X display.", experimental: false, lightweight: false),
        DesktopOption(id: "enlightenment", title: "Enlightenment", detail: "A distinctive desktop with its own compositor; large download.", experimental: false, lightweight: false),
        DesktopOption(id: "plasma", title: "KDE Plasma", detail: "The full KDE desktop on Wayland, with Dolphin, Konsole and System Settings. Needs a regular user and the most memory.", experimental: true, lightweight: false),
        DesktopOption(id: "hyprland", title: "Hyprland", detail: "A tiling Wayland compositor with Waybar, for keyboard-driven use.", experimental: true, lightweight: false),
        DesktopOption(id: "mate", title: "MATE", detail: "A classic, traditional desktop (the continuation of GNOME 2): panel, menus and the Caja file manager. Light and familiar.", experimental: true, lightweight: true),
        DesktopOption(id: "cinnamon", title: "Cinnamon", detail: "Linux Mint's desktop: a Windows-like taskbar and menu. Composites on the GPU when Metal GPU is active.", experimental: true, lightweight: false),
        DesktopOption(id: "cosmic", title: "COSMIC", detail: "Pop!_OS's own desktop by System76, on the GPU. Experimental: the desktop and apps run, but the panel and dock are not shown yet.", experimental: true, lightweight: false),
        DesktopOption(id: "budgie", title: "Budgie", detail: "A modern, elegant desktop with a clean panel and the Raven side bar. Requires a regular user.", experimental: true, lightweight: false),
    ] }
    static func option(_ id: String) -> DesktopOption { options.first { $0.id == id } ?? options[0] }
    static func activeDistribution() -> String {
        if LRRuntimeBridge.activeEnvironmentIsKali() { return "kali" }
        if LRRuntimeBridge.activeEnvironmentIsUbuntu() { return "ubuntu" }
        if LRRuntimeBridge.activeEnvironmentIsDebian() { return "debian" }
        if LRRuntimeBridge.activeEnvironmentIsArch() { return "arch" }
        if LRRuntimeBridge.activeEnvironmentIsFedora() { return "fedora" }
        if LRRuntimeBridge.activeEnvironmentIsVoid() { return "void" }
        if let id = LRRuntimeBridge.activeDistributionID(), ["nixos", "manjaro", "opensuse", "gentoo"].contains(id) { return id }
        return "alpine"
    }
    static func distributionName(_ d: String) -> String {
        if d == "ubuntu", let flavor = LRRuntimeBridge.activeFlavor().flatMap(UbuntuFlavor.init(rawValue:)) { return flavor.name }
        switch d { case "debian": return "Debian"; case "ubuntu": return "Ubuntu"; case "arch": return "Arch Linux ARM"; case "fedora": return "Fedora"; case "kali": return "Kali Linux"; case "void": return "Void Linux"; case "nixos": return "NixOS"; case "manjaro": return "Manjaro ARM"; case "opensuse": return "openSUSE Tumbleweed"; case "gentoo": return "Gentoo"; default: return "Alpine Linux" }
    }
    /// The package manager's name, whether package-manager.sh can drive it (App
    /// Store, Package Tools), and how to install a package in the terminal.
    static func packages(_ d: String) -> (name: String, supported: Bool, install: String) {
        if LRRuntimeBridge.activeEnvironmentIsSteamOS() { return ("pacman", false, "") }
        switch d {
        case "debian", "ubuntu", "kali": return ("APT", true, "sudo apt install")
        case "arch", "manjaro": return ("pacman", true, "sudo pacman -S")
        case "fedora": return ("DNF", true, "sudo dnf install")
        case "void": return ("XBPS", false, "sudo xbps-install -S")
        case "opensuse": return ("Zypper", false, "sudo zypper install")
        case "nixos": return ("Nix", false, "nix-env -iA nixos.")
        case "gentoo": return ("Portage", false, "sudo emerge")
        default: return ("APK", true, "apk add")
        }
    }
    /// Desktops verified to install, start and take input in LinuxRunner on
    /// each distribution (Ubuntu-based flavors separately). Anything else is
    /// not offered, so nobody downloads a desktop that will not start.
    static let verified: [String: [String]] = [
        "debian": ["linuxrunner", "xfce", "lxqt", "i3", "wayfire", "plasma", "mate", "cinnamon", "budgie"],
        "ubuntu": ["linuxrunner", "gnome", "plasma", "xfce", "mate", "cinnamon", "budgie"],   // 26.04: GNOME, Plasma and Budgie are Wayland sessions (wayland-native.sh)
        "zorin": ["linuxrunner", "gnome"],
        "pop": ["linuxrunner", "xfce", "cosmic"],
        "kali": ["linuxrunner", "xfce"],
        "arch": ["linuxrunner", "lxqt", "i3", "enlightenment", "wayfire", "hyprland", "plasma", "xfce", "mate"],
        "fedora": ["linuxrunner", "plasma", "xfce", "mate", "i3"],
        "alpine": ["linuxrunner", "lxqt", "i3"],
        "void": ["linuxrunner", "xfce"],
        "nixos": ["linuxrunner", "xfce"],   // installed with Nix (nixos-profile.sh); GPU display on virgl verified on the Mac
        "opensuse": ["linuxrunner", "xfce"],   // software display (xvfb) on openSUSE so far
        "manjaro": ["linuxrunner", "xfce"],
        "gentoo": [],     // terminal only until Gentoo package names are added
    ]
    /// The distribution key for the table: Zorin OS and Pop!_OS have their own lists.
    static func catalogKey(_ d: String) -> String {
        if d == "ubuntu", let flavor = LRRuntimeBridge.activeFlavor(), verified[flavor] != nil { return flavor }
        return d
    }
    static func unavailableReason(_ id: String, _ d: String) -> String? {
        if id == "i3" && LRRuntimeBridge.activeEnvironmentIsSteamOS() { return "i3 installation is not available for this environment." }
        let key = catalogKey(d)
        if id == "plasma" && key == "ubuntu" && LRRuntimeBridge.activeUbuntuVersion()?.hasPrefix("24.04") == true { return "KDE Plasma needs Ubuntu 26.04. Upgrade under Distributions first." }
        if verified[key]?.contains(id) == true { return nil }
        switch (id, key) {
        case ("gnome", _): return "Ubuntu and Zorin OS offer a GNOME desktop."
        case ("cosmic", _): return "COSMIC is Pop!_OS's desktop; it is offered on Pop!_OS."
        case ("hyprland", _): return "Hyprland needs Arch Linux ARM, which packages it for this setup."
        case ("enlightenment", "debian"): return "Debian's Enlightenment session stops at its splash screen in LinuxRunner."
        case ("cinnamon", "alpine"), ("budgie", "alpine"): return "Alpine Linux does not package this desktop."
        default: return "Not yet verified on \(distributionName(d)) in LinuxRunner, so it is not offered."
        }
    }
    /// What pickers list: verified desktops, plus any already installed.
    static func offered(_ d: String) -> [DesktopOption] {
        options.filter { unavailableReason($0.id, d) == nil || ($0.id != "linuxrunner" && isInstalled($0.id)) }
    }
    static func isInstalled(_ id: String) -> Bool {
        switch id {
        case "xfce": return LRRuntimeBridge.xfceInstalled()
        case "lxqt": return LRRuntimeBridge.lxqtInstalled()
        case "i3": return LRRuntimeBridge.i3Installed()
        case "gnome": return LRRuntimeBridge.gnomeInstalled()
        case "enlightenment": return LRRuntimeBridge.enlightenmentInstalled()
        case "wayfire": return LRRuntimeBridge.wayfireInstalled()
        case "plasma": return LRRuntimeBridge.plasmaInstalled()
        case "hyprland": return LRRuntimeBridge.hyprlandInstalled()
        case "mate", "cinnamon", "budgie", "cosmic": return LRRuntimeBridge.desktopInstalled(id)
        default: return true // part of the desktop components
        }
    }
    static func installer(_ id: String) -> ((@escaping (String) -> Void, @escaping (Error?) -> Void) -> Void)? {
        switch id {
        case "xfce": return { LRRuntimeBridge.installXfce($0, completion: $1) }
        case "lxqt": return { LRRuntimeBridge.installLXQt($0, completion: $1) }
        case "i3": return { LRRuntimeBridge.installI3($0, completion: $1) }
        case "gnome": return { LRRuntimeBridge.installGnome($0, completion: $1) }
        case "enlightenment": return { LRRuntimeBridge.installEnlightenment($0, completion: $1) }
        case "wayfire": return { LRRuntimeBridge.installWayfire($0, completion: $1) }
        case "plasma": return { LRRuntimeBridge.installPlasma($0, completion: $1) }
        case "hyprland": return { LRRuntimeBridge.installHyprland($0, completion: $1) }
        case "mate", "cinnamon", "budgie", "cosmic": return { LRRuntimeBridge.installDesktop(id, progress: $0, completion: $1) }
        default: return nil
        }
    }
}


/// Install section for distributions that come from one official image.
