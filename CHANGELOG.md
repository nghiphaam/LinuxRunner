# Changelog

User-visible changes follow Added / Changed / Fixed / Known Issues.

## [Unreleased]

### Changed
- SSH Mode and `ssh`: with JIT, sending files with AES-GCM needs about a quarter of the processor instructions it did, and a third without JIT; ChaCha20 (the default of most clients) 16% and 38% fewer. Logging in needs 24% fewer in both modes. Counted with a real SSH client and the app's sshd in an emulator on a PC, not timed on an iPhone; see [docs/PERFORMANCE.md](docs/PERFORMANCE.md#ssh-and-terminal).
- Interpreter (no JIT): vector, cryptographic, multiply, bit-field, conditional and indexed load/store instructions run without decoding their operands again. General programs need 9 to 20% fewer processor instructions, typing over SSH 15%, Vim 14%.
- JIT: polynomial multiplication (PMULL), vector loads and stores with a register offset and LD1-LD4/ST1-ST4 are translated instead of being left to the interpreter.
- `/proc/cpuinfo` lists the same CPU features as programs are given at start (PMULL, SHA-1, SHA-2 and CRC32 were missing), so programs that read it use the fast code too.

### Fixed
- Interpreter: CMTST on one 64-bit lane and the scalar shifts SRSHR, URSHR, SRSRA and URSRA ended the program with an illegal instruction.

## [1.1.4] — 2026-12-23 (Build 920)

### Added
- KDE Plasma and GNOME run on Wayland by default: Plasma on Debian and Ubuntu 26.04 (Arch and Fedora already did), GNOME on Ubuntu 26.04, Ubuntu 24.04 and Zorin OS. X11 applications open inside the desktop through Xwayland, and text copies and pastes both ways with iOS. Where the desktop still has an X11 session, it starts by itself if Wayland cannot, and `echo x11 > ~/.config/linuxrunner/session-type` keeps it. Other desktops stay on X11 · Experimental, tested on a PC, not yet on an iPhone.
- KDE Plasma on Ubuntu 26.04.
- GitHub Actions workflow that builds and verifies the unsigned IPA, and drafts a release for a version tag. See [docs/BUILDING.md](docs/BUILDING.md#building-on-github).
- Budgie 10.10 on Ubuntu 26.04 as a Wayland session: this version has no X11 session any more.
- Upgrade Ubuntu 24.04 LTS to 26.04 LTS in place: Distributions › Ubuntu › Upgrade. Everything is downloaded before anything changes, an interrupted upgrade continues where it stopped, and accounts, files and apps stay.
- A way back from that upgrade: before installing, a complete copy of Ubuntu 24.04 is kept (on APFS it takes extra space only as the two systems differ). Go Back exchanges the two systems, also after a failed upgrade or when Linux no longer starts; the other one becomes the kept copy, so nothing is lost. The upgrade also refuses to start on a half-installed system, with too little storage or on battery below 50%, and checks at the end that every account is still there.

### Changed
- Interpreter (no JIT): programs need 13 to 21% fewer processor instructions for the same work. JIT: 28 to 50% fewer. Counted with real Linux programs in an emulator on a PC, not timed on an iPhone; see [docs/PERFORMANCE.md](docs/PERFORMANCE.md).
- JIT: code is translated only after it has run 32 times. Short programs no longer pay for translating code they run once (Python start: a third of the translated code).
- Starting programs takes about half the processor instructions it did without JIT, and a fifth with JIT (code already decoded for one program is reused by the next). System calls need 26 to 33% fewer. Counted in the same way.
- Files: the database behind Linux file names and permissions no longer keeps a long log that every lookup has to search, also after a large installation or after iOS ended the app. An idle environment no longer wakes the processor 80 times a second to check it.
- Vulkan and Vulkan compute (Venus): submitting work no longer goes through OpenGL. Every submission used to add an OpenGL fence, and waited when two were still open. Buffers are attached to a GPU context once instead of on every submission, for OpenGL too. Not yet measured on a GPU.
- Software desktops are drawn from the display server's own memory instead of a VNC stream made in emulated code. In a PC test with the same Linux programs the display path used 9 times less Linux CPU time while a terminal scrolled, 2 times less while a window was dragged, showed 3 times as many pictures, and put a typed key on screen in 17 ms instead of 48. Works with and without JIT.
- An open desktop no longer starts several helper programs a second just to wait (about 150 in 20 seconds before, 15 now).
- Terminal: programs can hand over eight times more output before they have to wait, output is no longer compiled as JavaScript, and Ctrl-C is not held up by a backlog.
- Ubuntu installs 26.04 LTS (26.04.1) instead of 24.04. Pop!_OS 24.04 and Zorin OS 18 stay on the Ubuntu 24.04 base they are built for. Existing environments are not changed.
- Distributions: the button says Install, or Add Another for one you already have (also for the Alpine Linux that comes with the app). Home says "Desktop off" instead of "Stopped", which looked as if Linux had stopped. Storage lists the copy kept by the Ubuntu upgrade.
- Simpler interface: one accent colour, neutral icons, no gradients or glows. Home joins the preview and Open Desktop in one card; Distributions is a compact list with experimental ones in their own section.
- Faster installs: Debian packages download six at a time and system images in four parallel segments; fewer system calls while importing. The interface no longer redraws for every imported file or re-reads the environment list on each lookup.

### Fixed
- Programs that only know X11 opened behind GNOME on Ubuntu 26.04, not inside it.
- Interpreter: SRI, SLI, USRA and SSRA left old data in the upper half of the register in their 64-bit forms, and FMAXNMP, FMINNMP, URECPE and URSQRTE on vectors ended the program. Found by comparing random instruction sequences with a reference ARM64 emulator.
- Hard links lost their shared identity when an environment's database was rebuilt (after importing or copying one): the names pointed at different inode numbers.
- Debian could not be installed after Debian 13.8 (HTTP 404): the mirror deletes package files that a point release replaces. The manifest is now 13.8, and files missing from the mirror come from Debian's snapshot archive, checked against the same signed SHA-256.
- The engine builds on Linux hosts again.
- A desktop session whose stop file belonged to another user could leave its display server running.

Full notes: [docs/releases/v1.1.4.md](docs/releases/v1.1.4.md)

## [1.1.3] — 2026-11-29 (Build 915)

### Added
- Blender on the GPU: about 20 FPS measured on an iPhone 16 Pro (iOS 27.2); Blender performance work continues.
- Vulkan 1.4 and OpenGL 4.6 (Zink) on Arch Linux ARM, Manjaro, Fedora, openSUSE and NixOS · Experimental.
- Server Mode (24/7) with a burn-in-safe screensaver; Pi-hole; faster self-hosted services.
- New distributions · Experimental: NixOS, Manjaro ARM, openSUSE Tumbleweed and Gentoo.

### Changed
- Ubuntu, Pop!_OS, Zorin OS and Void Linux are no longer experimental.

### Fixed
- JIT: stale code after self-modifying code, a crash translating very large blocks.
- Linux-compatible netlink queries, capability-based user switching, empty /dev/shm at start.

Full notes: [docs/releases/v1.1.3.md](docs/releases/v1.1.3.md)

## [1.1.1] — 2026-11-08 (Build 905)

Full release notes: [docs/releases/v1.1.1.md](docs/releases/v1.1.1.md).

### Added

- Redesigned Distributions tab: installed cards with each distribution's own logo, an Add a Distribution grid (2 columns on iPhone, 4 on iPad) and a simpler detail screen.
- Redesigned Settings: header with version and active distribution, grouped categories (General, Desktop & Display, Graphics & Performance, Input & Controls, Linux Environment, Storage & Maintenance, Advanced, About) with colored icon rows. All existing settings and saved preferences are kept.
- Installation screensaver for OLED screens: after 3, 4 (default) or 5 minutes without a touch during an installation, a dim, slowly moving status on black. Any touch, completion or failure dismisses it; installations continue.
- SteamOS ARM64 (Experimental) in Setup and Distributions: **Install** downloads Valve's SteamFrame recovery image (3.8 GB, resumable) from Valve's server, checks its published SHA-256, unpacks only its root partition and reads that Btrfs filesystem natively (zstd, checksummed metadata), adding two pinned Arch Linux ARM display packages (x11vnc, libvncserver). No prepared archive or helper system is needed; the download is removed afterwards. Prepared archives (community PR #21) remain supported. Not official SteamOS support; Steam games are not supported.
- Termux-like terminal on iPhone: sharp text, true black, two-row key bar, clipboard. Live desktop preview on Home. Desktop control pill and compact landscape pill.

### Changed

- Home: Applications section removed; iPad quick tiles are wide cards.
- Plasma display bridge sends only changed screen tiles (about 7x less data per frame) and paces pointer motion to captured frames.
- Long installations (Kali tools) no longer stop after one hour; they fail only after 45 minutes without progress.
- Storage measurement pauses while a desktop is visible (community PR #18).
- Guarded shared-memory desktop capture for Arch and SteamOS with crash-safe cleanup (community PR #20).
- Interpreter memory: bounded translation cache on devices, released discarded pages, guest memory budget (community PR #26).

### Fixed

- Plasma panel clock (timerfd TFD_TIMER_CANCEL_ON_SET).
- Fedora desktop: empty Applications menu and blank panel icons; desktop start no longer repeats a 14-second package check.
- Home showed Stopped while the desktop was running.
- Blurry terminal text.
- Virtual display timing and vblank events (community PR #19).

### Known Issues

- SteamOS ARM64 is experimental and needs about 19.4 GB free while installing, 8.9 GB afterwards.
- KDE Plasma menus update slowly (about 1 frame per second when hovering); Xfce and the LinuxRunner desktop are faster.
- Kali tool installation remains slow (about 50 ms per unpacked file).

## [1.1.0] — 2026-11-01 (Build 900)

### Added

- External desktop output with compatible wired/AirPlay receivers and an iPhone touchpad control surface.
- Metal-backed virtual GPU integration through Mesa/virgl, virglrenderer and ANGLE.
- LXQt, Arch Enlightenment, Wayfire and experimental Arch Hyprland desktop selection/installation.
- Optional iOS ARM64 JIT build and execution-status/activation controls, with interpreter fallback.
- Host network diagnostics, Linux interface/address/route compatibility and per-environment file sharing.

### Changed

- ARM64 NEON comparisons/pairwise operations, exclusive stores, memory dispatch and dirty-page filtering.
- JIT register checkpoint handling and ARMv8 AES/SHA translation; validated PMULL, SHA1/SHA2 and CRC32 capability reporting.
- Desktop controls, landscape 960 × 540 defaults, resolution preferences and reconnection behavior.
- Graphical application launch contexts and compatibility, including maintainer-tested Vesktop functionality.
- Documentation, requirements, installation and screenshots for the major release.

### Fixed

- Vector RBIT incorrectly behaving as NOT and JIT out-of-range LDUR guest-PC corruption.
- signalfd poll/epoll readiness, concurrent close and shared memfd mapping-growth cases covered by runtime contracts.
- Batched/malformed netlink route replies and fabricated/empty network reports.
- Wayland application launch context and Arch Wayfire GPU startup integration.
- Hyprland's duplicate pointer overlay and saved Fit preferences retaining an unwanted portrait size.
- Release stripping removing dynamically resolved EGL exports from the GPU-enabled executable.

### Known Issues

- Hyprland is experimental, requires at least 8 GB RAM and Arch, and can need Retry on first launch. Metal is recommended.
- Metal must be explicitly selected and followed by a full app restart. GPU/API coverage is incomplete.
- JIT activation is restricted by the host platform and can make short programs slower.
- Alpine desktop coverage is limited; Debian Enlightenment and Arch Plasma are not validated working paths.
- Bluetooth networking is unsupported. Receiver-specific external-output behavior and older OS compatibility vary.
- iOS termination ends Linux processes; demanding applications can exceed memory limits.

## [1.0.1] — 2026-10-27

### Added

- iPad desktop adaptations: window-aware initial display sizing, hardware-keyboard desktop shortcuts and larger viewer-frame support, alongside the shared touch/pointer interface. Tested on a physical iPad.
- Arch Linux ARM installation from signed packages, `pacman` integration and an experimental Openbox desktop with LXQt Panel and PCManFM-Qt.
- Telegram Desktop compatibility on Arch Linux ARM, tested by the maintainer with login, sending messages and calls on build 897.
- A unified **Set Up Linux…** workflow for new installations and configuration of existing environments.
- Arch package-state diagnostics and signed cached-package/ownership recovery through the package-management path and Repair Center.

### Changed

- Arch desktop defaults now use a named PCManFM-Qt profile and dedicated visible LXQt panel configuration while preserving existing user settings.
- Desktop readiness checks require usable component windows and a submitted viewer frame; startup diagnostics retain relevant Qt platform errors.
- IPA packaging now includes an ad-hoc signature and installer-friendly ZIP layout. Apple signing/provisioning is still required for ordinary device installation.
- Installation, distribution, compatibility and troubleshooting documentation now covers iPhone, iPad and all three distributions.

### Fixed

- Arch terminal compatibility for the termios2 operations required by its shell environment.
- Qt desktop/application launch context so managed launches inherit the active user's X11 display and authorization.
- Reopening a live desktop now reuses its existing session/viewer rather than rejecting re-entry.
- Invalid or obsolete Arch package-recovery state, including validated reconciliation of orphaned GCC ownership, without bypassing signature checks.
- Desktop panel/surface failure handling so a repeatedly crashing component does not falsely leave the desktop marked ready or end unrelated applications.
- ARM64 vDSO executable mapping and Linux filesystem/syscall compatibility gaps covered by the retained regression evidence.

### Known Issues

- Arch desktop and Metal acceleration remain experimental. Arch Plasma and Wayland sessions are unavailable; some Arch GTK/glycin applications encounter write-seal compatibility gaps.
- Application compatibility still depends on distribution, package version and device resources.
- Exact tested device/OS and artifact identities should accompany compatibility reports.
- An earlier iPhone 11/iOS 17 app-launch black-screen report remains unresolved.
- Demanding applications can be slow or exceed platform memory limits. Background suspension/termination can stop Linux processes.

## [1.0.0] — 2026-10-25

### Added

- First public release of the iPhone application, with ARM64 Linux instruction interpretation and a Linux userspace compatibility layer.
- Debian and Alpine environments, terminal, Linux accounts, package management and LinuxRunner Desktop.
- Experimental Debian KDE Plasma and Metal graphics support, with application compatibility limitations.
- Installation progress for account tools, desktop components and KDE Plasma, including measured percentages where available, actionable errors and retry.
- Keep Screen Awake During Operations, Settings icons and third-party font/terminal notices.

### Changed

- Account-tool preparation reuses recent package lists, retries outdated lists and checks installed tools before reporting success.
- Public versioning and LinuxRunner branding replaced the earlier internal version/name in user-facing release information.

### Fixed

- An account-tools preparation failure could appear to finish without effect when its installer had not started.

[1.0.1]: https://github.com/mxhm11cr/LinuxRunner/compare/v1.0.0...v1.0.1
[1.0.0]: https://github.com/mxhm11cr/LinuxRunner/releases/tag/v1.0.0
