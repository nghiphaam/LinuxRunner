# Building LinuxRunner

Most users install the IPA. These instructions build the **LinuxRunner** scheme in `iSH.xcodeproj`, preserving version **1.1.4**, build **920** and bundle identifier `dev.linuxrunner.app`.

## Tool Requirements

Use macOS with full Xcode and an iPhoneOS SDK, Git, Python 3, Meson, Ninja, CMake, pkg-config, `ld.lld` and system archive/signing tools on PATH. The retained Build 900 archive records iPhoneOS SDK **27.2**, ARM64 and minimum OS **15.0**. The deployment target is not broad device/older-OS qualification. The GPU dependency build additionally uses GN/depot_tools, rsync and ANGLE's downloaded toolchain inputs.

```sh
git clone https://github.com/mxhm11cr/LinuxRunner.git
cd LinuxRunner
scripts/fetch-submodules.sh
scripts/bootstrap-macos.sh
```

Once published, select the approved `v1.1.4` revision when reproducing this release. Until then the public repository may still contain the previous version; do not replace a newer local checkout with it. The inherited `deps/linux` gitlink is optional and not used to boot a kernel in the app.

## Interpreter / Software Variant

The source defaults have `LINUXRUNNER_JIT=NO` and `LINUXRUNNER_VIRGL=NO`:

```sh
scripts/build-ipa.sh --unsigned
python3 scripts/verify-ipa.py build/releases
```

This builds a functional interpreter/software variant. It does not reproduce the Metal/JIT-capable Build 905 release binary.

## Metal / Optional-JIT Variant

The selected release IPA includes both compile-time capabilities. Runtime JIT permission remains optional and is checked separately.

Create a graphics dependency directory outside the repository's source files, and set `GPU_DEPS` to its absolute path. The directory must contain these repositories at the recorded revisions:

| Directory | Upstream | Revision |
| --- | --- | --- |
| `virglrenderer` | `https://gitlab.freedesktop.org/virgl/virglrenderer.git` | `e0a1caf3b147bb26dfe524dbb85ded1177e7e49e` |
| `libepoxy` | `https://github.com/anholt/libepoxy.git` | `d1f952c4565c389d82fd1657153e84e050f35b27` |
| `angle` | `https://chromium.googlesource.com/angle/angle` | `feebf60fe088ccec3a26a7419d6ac68edf542c7a` |
| `depot_tools` | `https://chromium.googlesource.com/chromium/tools/depot_tools.git` | `a20039648c0de69d8156906b18052bd47e9bf230` |

For fresh checkouts, fetch them at these revisions (about 6 GB of additional build inputs):

```sh
export GPU_DEPS="$(cd .. && pwd)/linuxrunner-gpu-deps"
scripts/fetch-gpu-deps.sh
export PATH="$GPU_DEPS/depot_tools:$PATH"
```

The script leaves out ANGLE's OpenCL, WebGPU and conformance-test sources, which this Metal-only build does not compile. Follow the retained ANGLE `doc/DevSetup.md` for platform prerequisites. Do not substitute current dependency revisions.

After preparing those source checkouts, from the LinuxRunner repository root:

```sh
scripts/build-gpu-deps.sh iphoneos
LINUXRUNNER_JIT=YES LINUXRUNNER_VIRGL=YES scripts/build-ipa.sh --unsigned
LINUXRUNNER_JIT=YES python3 scripts/verify-ipa.py build/releases
```

`GPU_DEPS` must already be exported. The script checks the recorded virglrenderer/ANGLE revisions but records rather than enforces libepoxy's current HEAD; explicitly check out the table's libepoxy revision. It applies the retained process-image patch to a copy on both iOS and macOS, where ANGLE is linked statically. The build disables ANGLE's WebGPU backend as well as its other non-Metal backends. Output includes `build/gpu/iphoneos/REVISIONS` and static libraries/headers.

For native Apple Silicon GPU qualification, run `scripts/build-gpu-deps.sh macosx`.
The archive helper supports both ANGLE's iOS framework and macOS dylib link
rules. `tests/linuxrunner/gpu/run-virgl-sampler-probe.sh` then builds the
current host renderer and checks sampler submission prerequisites. The build
adds a private, validated transparent-zero border operation using Metal's
clamp-to-zero; it does not advertise the full GLES border-color extension.
The probe checks supported samplers and explicit rejection of nonzero borders.
These checks alone do not qualify a SteamOS desktop; see
the GPU compatibility contract.

This preparation re-audited the retained archive; it did not perform a clean rebuild of all graphics dependencies. Clean-checkout qualification of the additional dependency/source bundle remains a release review item. The app's linker must keep dynamically resolved EGL exports: the verified IPA retains 44 EGL exports, including `eglGetProcAddress` and `eglGetCurrentDisplay`.

## Packaging and Signing

Default output is `build/releases/LinuxRunner.ipa` with the retained archive, symbols, checksum and verification reports. `RELEASE_DIR` and `ARTIFACT_NAME` choose other destinations/names; use the same artifact name when verifying. For the retained release filename use `ARTIFACT_NAME=LinuxRunner-1.1.0-build900`.

Unsigned mode adds an ad-hoc signature without Apple provisioning. A compatible installation method must provide device authorization. For your own signing, configure an Apple team in Xcode and use `TEAM_ID=YOUR_TEAM_ID scripts/build-ipa.sh`, adding the variant variables above if desired. Never commit certificates, keys or provisioning profiles. Optional App Group access uses `group.dev.linuxrunner.app`; a private-container fallback exists.

Alpine 3.24.2 is checksum-pinned. `ROOTFS_CACHE` can provide the cached archive; validation still applies. `verify-ipa.py` checks package identity, rootfs hash, the generated GUI resource manifest, source fingerprint, device Mach-O dependencies, IPA/archive identity and matching symbols. Set `LINUXRUNNER_VERIFY_SOURCE_TREE` and `LINUXRUNNER_EXPECTED_SOURCE_COMMIT` when checking a retained artifact against its source.

## Building on GitHub

The **Build IPA** workflow (`.github/workflows/build-ipa.yml`) runs these same scripts on GitHub's `xcode-27` runner and verifies the result:

| Trigger | Result |
| --- | --- |
| Push to `main`/`master`, or a pull request | Unsigned IPA under the run's **Artifacts** |
| Tag `v<version>` equal to `MARKETING_VERSION` | The same, and a draft release for you to check and publish |
| **Actions → Build IPA → Run workflow** | The full variant (JIT and Metal) or the interpreter variant |

The first full build compiles ANGLE and can take several hours in total; the result is cached until its inputs change or GitHub drops an unused cache. GitHub is often short of Macs and then cancels a run after about 15 minutes, before its first step, with "The job was not acquired by Runner of type hosted"; **Retry Build IPA** starts such a run again, up to 12 attempts. These IPAs have no Vulkan: the patched Mesa revision that `scripts/gpu/build-ios-venus.sh` needs is not recorded in the repository. No Apple account or secret is used. In private repositories macOS minutes are billed.

## Guest Helpers and Runtime Tests

Guest helpers in `GUISupport.bundle` are not all rebuilt by an ordinary app build. Their sources/recipes are mapped in [bundled-guest-source-map.json](../licenses/bundled-guest-source-map.json). Preserve matching source and notices for the bundled rootfs, terminal renderer and graphics dependencies.

The freestanding capture cleanup launcher is reproducible with
`CAPTURE_LD=/path/to/ld.lld scripts/build-capture-shm-guard.sh`. Regenerate the
GUI resource manifest afterward. See capture cleanup for
its ARM64 host contract and physical-device qualification.

```sh
meson setup build/host -Dengine=asbestos -Dguest_arch=arm64 -Djit=false -Djit_emit=false -Dcli_aot=
ninja -C build/host ish
python3 scripts/generate-gui-support-manifest.py --check
```

Use disposable fixtures for mutating tests. [Architecture](ARCHITECTURE.md) · [Third-party notices](../THIRD_PARTY_NOTICES.md)

For the optional local SteamFrame image exporter and prepared ARM64 installer,
see [SteamOS userspace experiment](STEAMOS.md). The archive is supplied
separately from the IPA and must match the bundled manifest.
