# Changelog

User-visible changes follow Added / Changed / Fixed / Known Issues.

## [Unreleased]

### Changed
- New colours, taken from the app icon: navy surfaces, sky blue only for what can be tapped or is selected, and readable text on every button (contrast 8:1 instead of 2.4:1). Light mode has its own darker blue. Every screen, the desktop's toolbar and the Task Manager use the same ones; Settings icons no longer come in ten colours.
- Home: the icon's cursor stands next to the name, lit while Linux runs and blinking while it starts.
- Setup: distributions and desktops are chosen from lists with their logos, every distribution installs with the same page (one button, then progress), and each step has one clear button. A desktop can be skipped.
- Linux Users: tap an account to make it the one terminals and desktops open as; its other actions are in its menu.
- Apps & Packages is now Package Tools, regrouped and in plain words. Installing apps is in the App Store, also from the distribution's page.
- Applications: a grid of app icons with category buttons, instead of menus.
- New Launcher: arguments are typed as in a terminal, not as JSON.
- Storage: sizes grouped by distribution, with the total and free space on top.
- Desktop Settings, Display and Gestures, Network, File Sharing, JIT, About and the log screens: shorter, regrouped, without internal terms; one accent colour.
- Modes: Show Log is available for every mode that is installed, also while it runs.
- Battery, idle: every sleeping Linux thread used to wake the processor once a second, and one waiting for a lock or on a socket 10 to 20 times a second, to see whether it had missed something. Wake-ups can no longer be missed, so they sleep. SSH Mode with an idle Python program (24 threads) went from 109 wake-ups a second to 2; see [docs/PERFORMANCE.md](docs/PERFORMANCE.md#battery).
- Battery, active: heavy functions of the Linux programs no longer run instruction by instruction. The elliptic curves, ChaCha20 and Poly1305 of an SSH connection, SHA-3 (post-quantum key exchange), copying and filling memory, and what starts every program (looking up symbols, relocations) are recognised by their code, and the app runs its own compiled version on the processor directly, with and without JIT. Together with the next point, logging in over SSH needs 65% fewer processor instructions without JIT and 58% fewer with it, downloading 76% and 58%, typing 26% and 37%; short commands 10 to 19%. Covers OpenSSH, OpenSSL and glibc of every distribution offered; a program that is not recognised runs as before.
- Battery, active: code that was decoded for one program is kept for the next from its first run on, up to 32 MB instead of 8 (less on devices with little memory, dropped under memory pressure).
- iOS Low Power Mode: Linux runs on the processor's efficient cores while it is on.
- Desktop: a picture that does not change is checked 30 times a second instead of 120 (60 for software desktops), and 5 times while the app is in the background.
- SSH Mode and `ssh`: with JIT, sending files with AES-GCM needs about a quarter of the processor instructions it did, and a third without JIT; ChaCha20 (the default of most clients) 16% and 38% fewer. Logging in needs 24% fewer in both modes. Counted with a real SSH client and the app's sshd in an emulator on a PC, not timed on an iPhone; see [docs/PERFORMANCE.md](docs/PERFORMANCE.md#ssh-and-terminal).
- Interpreter (no JIT): vector, cryptographic, multiply, bit-field, conditional and indexed load/store instructions run without decoding their operands again. General programs need 9 to 20% fewer processor instructions, typing over SSH 15%, Vim 14%.
- JIT: polynomial multiplication (PMULL), vector loads and stores with a register offset and LD1-LD4/ST1-ST4 are translated instead of being left to the interpreter.
- `/proc/cpuinfo` lists the same CPU features as programs are given at start (PMULL, SHA-1, SHA-2 and CRC32 were missing), so programs that read it use the fast code too.

### Fixed
- Modes: a running Code Server showed neither its address nor its password, and Plex no address.
- Setup could be closed, or a second installation started, while Void, NixOS, Manjaro, openSUSE or Gentoo was being installed.
- Setup could not be finished on Gentoo, which has no desktop: the only button was disabled.
- App Store on Void, openSUSE, NixOS and Gentoo: it named the wrong package manager and stayed empty. It now says that it does not work there and shows the terminal command.
- Desktop Settings named Void, NixOS, Manjaro, openSUSE and Gentoo "Alpine ARM64", and Task Manager and Linux Users showed an internal identifier instead of the distribution's name.
- Storage did not count the shared folder.
- Diagnostics always reported the interpreter, also with JIT active.
- A few icons that older iOS versions do not have are replaced.
- Ubuntu 26.04: `tail -f` never showed new lines, and `ls -l` in a directory with a named pipe never returned. File change notification (inotify) accepted watches but reported nothing; it is now implemented, so development servers, editors and `tail -f` on every distribution see changes made in Linux. Changes that iOS apps make in shared folders are still not reported.
- Ubuntu: `localhost` did not resolve, because Ubuntu's image has an empty `/etc/hosts`. The missing entries are added at the next start; existing lines stay.
- `ss`, `netstat`, `lscpu`, `vmstat` and `sysctl -a` showed nothing or failed. `/proc/net` lists the sockets of the Linux programs, with their process.
- `nice` and `renice` failed. The value is kept, inherited and shown; it does not change how iOS shares the processor.
- Programs were started with `NO_COLOR=1`, which switches colours off in many of them, and with `PYTHONDONTWRITEBYTECODE=1`, which made Python compile a program's own modules again at every start.
- `truncate()` failed for a relative path. Signalling a process group that does not exist released an internal lock twice.
- Terminal: programs that ask the terminal something got no answer. fish waited two seconds at every start and printed a warning; Vim did not learn what the terminal can do.
- Terminal: a drag scrolls in Vim, `less`, `tmux`, `htop` and other full-screen programs, and a tap is a click where the program uses the mouse. Both did nothing.
- Terminal: pasted text longer than 4 KB lost its end, and several pasted lines ran at once in shells and were reindented in editors (bracketed paste was missing). Ctrl-C stops a paste that is still being delivered.
- Terminal: web addresses open with a tap, also when they wrap over several rows.
- Terminal: emoji take two columns, as programs count them; the cursor was one column off after each.
- Terminal: Home and End work in programs that switch the arrow keys to application mode. Ctrl and Alt in the key bar apply to the arrow keys (Ctrl-← moves by a word), and Ctrl-/ and Ctrl-_ work. Hardware keyboards: F1 to F12, Home, End, Page Up, Page Down, Delete, Shift-Tab and arrows with Shift, Ctrl or Alt.
- Terminal: when iOS ended the terminal page's process to free memory, the terminal stayed blank although the shell was running. It now comes back with its latest output.
- Terminal: Backspace at a password prompt, in `cat` or `read` removed half of an accented letter. Ctrl-W works there too. New terminals always have a UTF-8 locale.
- Vietnamese and other accented typing in the terminal: Telex and VNI (and dead keys, autocorrect and dictation) change letters that were already typed, and the terminal ignored or garbled that. The terminal now keeps the text the keyboard is editing, sends the right Backspaces, and shows letters that are still being composed at the cursor.
- Terminal: with Fira Code, two thirds of the Vietnamese letters came from another font with another width, and marks ran into each other. They now come from JetBrains Mono at the same width.
- SSH Mode: accented letters showed as `??` and Backspace left half a letter when the client sent a language that is not installed, as phones and Macs do. Every connection now has a UTF-8 locale, with or without a login shell, and an unknown terminal type (Ghostty, kitty) falls back to xterm-256color.
- openSUSE, Kali and Manjaro: a login (`su -`, SSH) had no UTF-8 locale. Every distribution now gets one if it has none; a language you set yourself is kept.
- SSH Mode: with OpenSSH 10.4 and later (Arch, Kali, openSUSE, NixOS) every connection was closed at once, because the server insists on seccomp filters. They are now implemented for the actions it uses.
- SSH Mode can be installed on openSUSE and NixOS.
- openSUSE, Void, Gentoo and Manjaro: creating an administrator account stopped halfway and left it without a password. On Alpine it stopped before that.
- openSUSE: `sudo` asked for root's password, which nobody has set; it asks for your own.
- Manjaro: the root terminal did not open, because the image has no `login`; the first start skipped a step for lack of `sed`; there was no UTF-8 locale. The account step also installs what a terminal needs (`sed`, `tar`, `ps`, `less`, `nano`, …), and an upgrade to pacman 7 keeps downloads working.
- Kali: root's profile fixed the terminal at 80 columns, so long lines wrapped in the wrong place.
- Fedora: the machine identity stayed "uninitialized", which D-Bus does not accept.
- Gentoo: administrator accounts install `sudo` from Gentoo's binary packages.
- Arch: the first-start log reported failed install scripts for packages that have none.
- A program waiting in `accept()` could miss a signal and hang until somebody connected, so stopping a server sometimes did nothing.
- `signalfd` in `epoll` noticed a signal up to a second late, a closed terminal likewise.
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
