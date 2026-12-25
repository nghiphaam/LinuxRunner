# Graphics and Runtime Performance

## Enable the Metal GPU

Open **Settings → Graphics → Linux GPU Device → GPU → Metal GPU · Experimental**. Fully close LinuxRunner from the app switcher and reopen it, then check **Active renderer** and its reason on the same page. Build 900's **Automatic** GPU selection uses software. **Software Rendering** remains available for compatibility.

This virtual GPU path uses **guest Mesa/virgl → virglrenderer → ANGLE → Metal**. The separate **Linux Applications → Renderer** picker and a Metal framebuffer presenter are different mechanisms; neither alone confirms this GPU device is active. Even an active device does not guarantee every application/API uses it.

## Physical iPhone — Maintainer Report

The maintainer reports this result from physical-device Hyprland testing:

| Item | Reported value |
| --- | --- |
| Hardware | iPhone 16 Pro |
| OS | iOS 27.2 |
| Software rendering | Approximately 10 FPS |
| Metal rendering | Approximately 55–60 FPS |
| Test scope | Hyprland; detailed scene, distribution/package versions and duration not supplied |
| Measurement method | Counter/instrument not specified; informal observation supplied by the maintainer |

Reported on 2026-11-01. The maintainer reports that other desktops can achieve higher frame rates; no additional desktop-specific figures were supplied. No raw trace or paired-run dataset was supplied. Treat this as an owner-reported physical-device result, not an independently reproduced controlled benchmark. The owner separately confirms both the Hyprland and FreeCAD captures used the GPU. Do not substitute the development-host method below for this phone observation.

## Development-Host Hyprland Measurement

**Hardware/environment:** Apple M1 development host, macOS 27, LinuxRunner ARM64 runtime; Arch Linux ARM with Hyprland 0.57. Recorded release-candidate source: `4c1e31d5`.

**Workload:** continuously scrolling foot terminal, 960 × 540 output. **Method:** virtual-KMS page-flip count divided by 60 seconds, two alternating software/accelerated rounds on the same host/runtime. This measures compositor output updates, not a game's FPS or final phone/receiver scanout.

| Renderer | Round 1 | Round 2 | Mean |
| --- | --- | --- | --- |
| llvmpipe / software KMS | 4.1 FPS | 4.0 FPS | 4.05 FPS |
| Mesa virgl / virglrenderer / ANGLE / Metal | 55.6 FPS | 55.3 FPS | 55.45 FPS |

The ratio of means is **13.7×** for this workload. **These are not physical-iPhone measurements.** The owner confirms the supplied Hyprland and FreeCAD images used GPU acceleration; the images are separate from the benchmark. Hardware, desktop, graphics API, workload and presentation path affect real performance.

The earlier 4.5 → 49.9 FPS development-host result used an earlier candidate; it is superseded here by the later alternating measurement. It was not an iPhone result either.

## Interpreter and Optional JIT

Measured on **2026-11-01**, on the same Apple M1/macOS 27 host and Debian 13/LXQt filesystem fixture, comparing:

- Build 899 source `a1632e5a`, interpreter, Meson debugoptimized with JIT disabled.
- The current release-cycle interpreter, debugoptimized, JIT disabled.
- The same release-cycle runtime with JIT enabled (JIT code version 14).

The engineering record names the latter two as current main rather than recording an exact hash. Measurements preceded the final vector-RBIT and proc-stat-lock fixes; those fixes did not touch the measured paths. This provenance limits exact reproduction of the recorded comparison.

**Method:** three rounds, runtime order alternating within each round; medians and min–max below. Microbenchmarks report **ns/iteration**; macro workloads (`python_start` onward) report **wall-clock ms**. Output checksums were identical. Recorded correctness gates (`jit_fault_registers_contract`, `precise_fault_pc_contract`, `jit_smoke`) passed on each compared runtime. These are existing engineering results, not tests rerun during documentation preparation.

The microbenchmark source is retained at [interp_bench.c](../tests/linuxrunner/bench/interp_bench.c). The original orchestration scripts and fixture configuration are not a self-contained public benchmark kit; do not treat this table as a one-command reproducibility claim. Ratios are Build 899 time / candidate time; above 1 means faster.

| workload | rel 899 median (min–max) | current interpreter | current JIT | interpreter vs 899 | JIT vs 899 | outputs |
|---|---|---|---|---|---|---|
| alu | 13.81 (11.42–14) | 11.53 (11.41–14.77) | 2.56 (2.56–3.03) | 1.20× | 5.39× | identical |
| branch | 17.82 (14.66–18.32) | 16.08 (14.49–26.06) | 4.26 (4.24–5.32) | 1.11× | 4.18× | identical |
| mem_seq | 230075 (200050–245550) | 212350 (187875–325625) | 176100 (175475–186325) | 1.08× | 1.31× | identical |
| mem_rand | 84.5 (72.99–114.4) | 77.37 (73.83–87.83) | 73.69 (72.75–128.1) | 1.09× | 1.15× | identical |
| call | 40.25 (39.16–58.96) | 39.4 (39.09–39.94) | 9.52 (9.17–10.61) | 1.02× | 4.23× | identical |
| indirect | 30.06 (27.44–42.53) | 27.41 (27.35–27.54) | 4.96 (4.79–5.31) | 1.10× | 6.06× | identical |
| float | 14.01 (12.13–21.39) | 12.17 (12.12–13.38) | 13.82 (13.43–14.15) | 1.15× | 1.01× | identical |
| neon | 21130 (19060–22520) | 16740 (16665–23455) | 13455 (12070–13720) | 1.26× | 1.57× | identical |
| string | 31292.5 (28340–32290) | 23645 (23470–27787.5) | 19545 (19055–19842.5) | 1.32× | 1.60× | identical |
| atomic | 58.27 (53.97–87.54) | 49.55 (49.3–76.27) | 57.05 (56.32–60.02) | 1.18× | 1.02× | identical |
| mutex | 133.8 (119.19–155.95) | 109.33 (106.82–136.67) | 122.88 (122.4–127.89) | 1.22× | 1.09× | identical |
| syscall | 166.21 (165.56–183.6) | 154.05 (142.42–177.62) | 173.54 (160.77–184.74) | 1.08× | 0.96× | identical |
| pingpong | 9113.6 (7804.4–13183.4) | 7627.6 (7197.2–11092.2) | 7808.8 (7399.8–9593) | 1.19× | 1.17× | identical |
| python_start | 171 (141–212) | 148 (135–207) | 198 (197–238) | 1.16× | 0.86× | identical |
| python_compute | 822 (668–987) | 830 (675–831) | 488 (475–596) | 0.99× | 1.68× | identical |
| python_json | 1163 (904–1198) | 1063 (916–1083) | 675 (673–861) | 1.09× | 1.72× | identical |
| gcc_compile | 5654 (4695–6770) | 4806 (4656–6134) | 4505 (4147–5638) | 1.18× | 1.26× | identical |
| perl_regex | 197 (180–253) | 178 (165–242) | 202 (199–265) | 1.11× | 0.98× | identical |
| gzip | 356 (337–617) | 351 (328–412) | 382 (339–517) | 1.01× | 0.93× | identical |
| xz | 696 (636–935) | 637 (632–785) | 677 (666–895) | 1.09× | 1.03× | identical |
| sort | 466 (454–583) | 465 (420–549) | 461 (453–520) | 1.00× | 1.01× | identical |
| sha256 | 15 (15–32) | 15 (14–16) | 23 (22–27) | 1.00× | 0.65× | identical |


## Interpret the Numbers Carefully

NEON and string microbenchmarks show interpreter improvements of about 1.26× and 1.32×. The JIT benefits some compute-heavy workloads, while translation overhead makes several short workloads slower: Python startup is 198 ms versus 171 ms for Build 899, and the short SHA-256 macro is 23 ms versus 15 ms. Not every workload improves.

Macro timings varied by up to approximately 47% on the busy host; differences below about 10% are not significant in this run. These results are not device benchmarks, universal speedups, battery measurements or network benchmarks. The phone result above is a separate maintainer report. No optional-JIT device benchmark is available in the reviewed evidence.

## Interpreter and JIT instruction counts (1.1.4)

How many host ARM64 instructions the busiest engine thread executes for the same work, before and after this release's engine changes. **Method:** the engine built for ARM64 Linux, run under QEMU 8.2 with an instruction-counting plugin, on an Ubuntu 26.04 ARM64 file system; one run each; outputs identical. Microbenchmarks are per iteration, programs in millions.

This is **not** a time measurement and not an iPhone result. Instructions differ in cost, and memory-bound work gains less than its count suggests. Repeated runs of the same engine differed by up to about 10% for Python start, `sort` and `perl`, and by under 1% for the others.

| Workload | Interpreter before | after | | JIT before | after | |
| --- | --- | --- | --- | --- | --- | --- |
| Integer arithmetic | 147 | 131 | −11% | 16 | 16 | −0% |
| Sequential memory | 3,808,973 | 3,088,754 | −19% | 2,504,587 | 1,454,728 | −42% |
| Function calls | 387 | 342 | −12% | 177 | 133 | −25% |
| Indirect calls | 288 | 183 | −36% | 96 | 74 | −23% |
| Floating point | 168 | 155 | −7% | 32 | 27 | −15% |
| Vector (NEON) | 345,830 | 183,490 | −47% | 75,668 | 40,833 | −46% |
| memcpy/strlen | 452,751 | 393,752 | −13% | 207,903 | 129,704 | −38% |
| String search | 5,444 | 4,667 | −14% | 1,985 | 1,361 | −31% |
| Atomics | 741 | 652 | −12% | 435 | 287 | −34% |
| Mutex | 1,903 | 1,607 | −16% | 1,297 | 633 | −51% |
| System call | 5,646 | 3,793 | −33% | 3,526 | 2,602 | −26% |
| `python_start` | 1,952 | 1,689 | −13% | 1,700 | 1,101 | −35% |
| `python_compute` | 2,589 | 2,129 | −18% | 2,083 | 1,209 | −42% |
| `python_json` | 11,329 | 9,355 | −17% | 7,354 | 4,414 | −40% |
| `sh_loop` | 5,978 | 4,717 | −21% | 3,326 | 1,921 | −42% |
| `sha256` | 1,086 | 932 | −14% | 631 | 387 | −39% |
| `gzip` | 919 | 786 | −14% | 501 | 281 | −44% |
| `xz` | 1,155 | 965 | −16% | 608 | 361 | −41% |
| `sort` | 281 | 232 | −18% | 263 | 171 | −35% |
| `perl_regex` | 690 | 588 | −15% | 525 | 377 | −28% |
| `gcc` | 2,054 | 1,684 | −18% | 1,972 | 982 | −50% |

Starting programs, counted over all engine threads (million instructions; every engine started from the same copy of the environment, the cost of starting Linux itself subtracted):

| Workload | Interpreter before | after | | JIT before | after | |
| --- | --- | --- | --- | --- | --- | --- |
| One start of `/bin/true` from a shell | 15.3 | 7.1 | −54% | 33.5 | 7.3 | −78% |
| Eight pipelines of five programs | 3,249 | 2,058 | −37% | 5,856 | 1,889 | −68% |
| `find`, `ls -lR`, `grep -r`, `tar` over `/usr/share` | 3,295 | 2,767 | −16% | 2,706 | 1,724 | −36% |

What changed:

- **Starting programs:** every process used to decode its own copy of the same shell, loader and C library code. Code that is decoded a second time anywhere is now kept (up to 8 MB, `ISH_TEMPLATE_KB=n`, 0: off; dropped under memory pressure) and copied, after comparing it with the instructions the new process really has at that address. When a process ends, its translated code is freed as a whole.
- **System calls:** three locks fewer per call when no signal is waiting and no old code has to be freed.
- **File names and attributes:** the environment's database is written back when it was idle for two seconds and when it is opened. Every lookup had to search a log that could grow to 64 MB. With a 10 MB log, starting Linux went from 138 to 51 million instructions.
- **Memory access:** the lookup that turns a guest address into a host address is 14 instructions instead of 19 in the interpreter and 15 instead of 20 in the JIT, where a second access near the first through the same register needs 5. An entry records which state of the address space it belongs to, so mapping memory no longer empties the whole table.
- **Interpreter:** guest registers come first in the CPU state, which removes an address calculation from almost every operation; operands are loaded with fewer instructions; indirect branches stay in the engine's fast path in JIT-capable builds too; vector shifts and table lookups use vector instructions instead of C loops.
- **JIT:** blocks are translated after 32 runs (`ISH_JIT_TIER=n`, 0: at once); vector registers stay in host registers within a block; registers are no longer saved before every memory access; flags nobody reads are not saved; a memory access may follow other work in a block without ending the translation.

## SSH and terminal

**Method:** as above (host instruction counts in QEMU, two CPU cores), but with the app's SSH Mode command (`sshd -D -e -p 2222`, OpenSSH 10.2 of Ubuntu 26.04 with an Ed25519 key) in Linux and an OpenSSH client outside it, so only the work the phone does is counted. Millions of instructions; starting sshd, and for the interactive rows opening the shell, is subtracted. These are counts, not times, and not from an iPhone.

| Over SSH | No JIT: 1.1.4 | now | JIT: 1.1.4 | now |
| --- | --- | --- | --- | --- |
| Log in and run `true` | 1845 | 1406 | 1147 | 868 |
| Open an interactive Bash | 2237 | 1780 | 1531 | 1253 |
| Type 200 characters | 206 | 175 | 163 | 154 |
| `ls -la /usr/lib \| tail -3`, 10 times | 2221 | 2035 | 1911 | 1884 |
| Print 40,000 lines | 239 | 187 | 147 | 162 |
| Vim: open a file, 20 pages down | 2539 | 2173 | 1163 | 1150 |
| Download 16 MB, ChaCha20-Poly1305 | 6473 | 4035 | 2212 | 1869 |
| Download 16 MB, AES-128-GCM | 6587 | 2297 | 5662 | 1459 |

Printing costs 15 million more once with JIT, for translating cipher code that used to be left to the interpreter; printing eight times as much costs the same as before (573 and 575). Starting programs (the `ls` row: Ubuntu 26.04's `ls` is a 10 MB Rust program) has hardly changed and is now the largest cost of ordinary terminal work.

What changed:

- **PMULL** was computed one bit at a time in C, about 900 instructions for each; it is one instruction now. AES-GCM needs three or four for every 16 bytes.
- **`gadgets-aarch64/native.S`:** the host is ARM64 too, so 622 integer vector and cryptographic instructions, every shift by an immediate, and LD1-LD4/ST1-ST4 run as themselves on the guest's registers. Which registers, width and shift is settled when code is decoded. The list is generated by `scripts/gen-native-ops.py`; instructions that depend on FPCR or set FPSR are not in it.
- **Conditional instructions** (CSEL, CCMP and their relatives) let the host evaluate the condition instead of jumping through a table.
- **LDR followed by CBZ/CBNZ** continues directly in the next block, as other branches did.
- **JIT:** translates PMULL, vector loads and stores with a register offset, LD1-LD4/ST1-ST4, LD1R and everything else in the list above.

Without JIT, choosing AES-GCM makes a large difference. In `~/.ssh/config` on the computer you connect from:

```
Host iphone
    HostName 192.168.1.20
    Port 2222
    User your-linux-user
    Ciphers aes128-gcm@openssh.com,chacha20-poly1305@openssh.com
    ControlMaster auto
    ControlPath ~/.ssh/cm-%r@%h:%p
    ControlPersist 10m
```

`ControlMaster` reuses one login for further connections (Windows' OpenSSH client does not support it).

**Correctness:** `tests/linuxrunner/native_ops_oracle.c` runs each of these instructions, every shift amount, page-crossing accesses and register aliasing, and prints a hash for each: all 8,759 lines are the same as from the reference CPU in the interpreter, the JIT, and the JIT with position-independent code. Random programs: 20,526 runs without a difference. SSH: files compared after both directions with five ciphers, rsync, sftp and six sessions at once.

General programs, percent fewer instructions than 1.1.4 without JIT: shell loop 14, Python 10, JSON in Python 11, gzip 20, xz 17, sha256sum 18, Perl regex 9, gcc 11. With JIT they are within 4% of 1.1.4.

## Battery

**Idle.** Counted with the engine built for Linux and run in QEMU: context switches of all its threads in 20 to 30 seconds while nothing happens. Ubuntu 26.04 with SSH Mode running and a Python program with 15 threads that wait for locks, sockets, pipes, `epoll` and a child process (24 engine threads).

| | Before | After |
| --- | --- | --- |
| Wake-ups a second | 108.8 | 1.6 to 1.9 |
| Processor time a second | 7.5 ms | under 0.1 ms |

A phone's processor can only sleep deeply between wake-ups, so this matters more than the time itself. **The effect on battery life has not been measured on an iPhone.**

Sleeping threads used to look again after 50 ms (sockets), 100 ms (futexes) or a second (`poll`, `wait`, pipes), because a signal could arrive just before the thread slept and be lost. Now a thread publishes what it is about to sleep on before it looks at its signals for the last time, signals hold the lock of what they wake, a poll keeps the notification until it is collected, and a signal just before the host's `poll()` jumps out of it. The second look remains as a safety net after 0.05 to 1 s, then at doubling intervals up to 10 s. Descriptors that do not announce changes themselves (the clipboard, GPU buffers, nested `epoll`) are still asked once a second. `tests/linuxrunner/sleep_wakeup_contract.c` aims signals at the moment of falling asleep in twelve system calls; the slowest took 13 ms in QEMU.

**Active.** Million host instructions, as in the sections above, engine of the previous version against this one:

| | JIT before | after | | No JIT before | after | |
| --- | --- | --- | --- | --- | --- | --- |
| Log in over SSH and run `true` | 865 | 359 | −58% | 1403 | 485 | −65% |
| Open an interactive shell over SSH | 1268 | 669 | −47% | 1786 | 802 | −55% |
| Type 200 characters over SSH | 140 | 88 | −37% | 172 | 128 | −26% |
| Download 16 MB over SSH | 1834 | 772 | −58% | 3998 | 947 | −76% |
| `ls -la /usr/lib \| tail -3`, 10 times over SSH | 1879 | 1696 | −10% | 2035 | 1801 | −12% |
| `ls`, `grep`, `awk`, `ps`, `find`, `python3`, `bash` and others, three rounds | 5217 | 4215 | −19% | 5962 | 5077 | −15% |

- **Host functions (`asbestos/host_functions.c`, `ISH_HOST_FUNCTIONS=0`: off).** A third of a login was one function, X25519 in OpenSSH's portable C code: three million instructions that compute 32 bytes. When a program first comes to such a function, its instructions are compared with those of the functions looked at beforehand (`host_functions_table.h`: 150 builds from Alpine, Arch, Debian, Fedora, Gentoo, Kali, Manjaro, NixOS, openSUSE, Ubuntu and Void). If they are the same, the engine runs its own version, compiled for the phone's processor, and returns to the caller. Nothing of it is stored between runs. If memory is missing or anything else is unusual, it changes nothing and the guest's own code runs. Copies up to about 100 bytes stay with the guest, which is as quick for them.
- **How a function gets into the table (`tools/host_functions/find.py`).** The tool calls every function of a library in an emulator and accepts it only if it leaves the same memory as the engine's version; names play no part. After that each was compared on more inputs, 13,000 calls in all, without a difference; 470,000 symbols resolved by the loaders of eight distributions were the same with and without; and signatures made with it were verified without it, and the reverse, on nine. A distribution's update that changes one of these functions makes that program run as before until the tool has seen it.
- **Decoded code is kept (`ISH_TEMPLATE_KB`)** from its first use when it comes from a program or library file, in half the space per block, up to 32 MB (1/192 of the memory, at least 8 MB). The table had 49,000 places, fewer than a few commands need, so entries were replaced before they were used again. Entries in use are now replaced last. Without this (8 MB, kept from the second use) the host functions alone give 61% and 50% for the login and 10 to 11% for the last row.
- **Blocks are cut from chunks** instead of being allocated and freed one by one with up to three allocations each; that was an eighth of the instructions of a short command.

## Vulkan submissions (1.1.4)

A Vulkan submission from Linux reaches the host through the thread that also runs OpenGL. It used to switch to OpenGL's host context, create an OpenGL fence and wait if two were still running. It now does none of that. Checked with a stand-in for the renderer that counts these calls (2000 of each before, 0 after, for 2000 submissions); **the effect on a real GPU has not been measured**. It matters most to compute programs that submit many small jobs, and not at all to one long job.

## Software desktop display path (1.1.4)

The app reads the picture from Xvfb's shared memory screen (`Xvfb -shmem`, `SharedScreen.h`) instead of decoding x11vnc's stream. x11vnc stays for input, cursor shape and clipboard and captures once a second while the app shows the picture itself.

**Method:** native x86-64 Ubuntu 26.04 with the app's own `session.sh`, 1024×768, Xfce, two CPU cores, one run each. "Linux CPU" is Xvfb plus x11vnc, which the iPhone emulates; "viewer" is native code (a C program with the app's decoder and reader). These are PC measurements, not iPhone ones: absolute times differ, the ratio of Linux work is what carries over.

| Workload | Linux CPU before | after | Pictures before | after | Viewer before | after |
| --- | --- | --- | --- | --- | --- | --- |
| Idle, 10 s | 220 ms | 70 ms | 6 | 1 | 7 ms | 84 ms |
| Terminal scrolling, 14 s | 1820 ms | 190 ms | 231 | 154 | 60 ms | 279 ms |
| Dragging a window, 12 s | 630 ms | 290 ms | 38 | 129 | 17 ms | 190 ms |

Key press to changed picture (`xterm`, 25 keys each, no iOS presentation): 48 ms mean before and 17 ms after at 8 keys a second; 64 ms and 23 ms with 0.7 s pauses.

Comparing one 1024×768 frame takes the viewer about 0.4 ms. It looks 60 times a second while something changes and 15 times a second otherwise.

Processes started by an open, idle desktop: about 150 in 20 s before, 15 after (`session-wait.c`).
