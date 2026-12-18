# Terminal_Jailed

**English** | [简体中文](README.zh-CN.md)

A NewTerm-style jailbreak terminal app for iOS 18.0 and later (Full Bundle ID: `com.jbjf.terminal_jailed`, Light Bundle ID: `com.jbjf.terminal_jailed_light`).

![SSH interface](docs/ssh.png)

## Features

- **Complete a-Shell terminal runtime**: Ported from a-Shell 2.4.0 with `AShellBridge`, `TerminalSession` and `PeakShellCommands`. Bundles 528 a-Shell frameworks (Python 3.13, Perl, Node, FFmpeg, Vim, Helix `hx`, gitoxide `ein/gix`, Ruff, ImageMagick, OpenSSH client, curl, tar, jq, etc.) and a converted `/var/jb` jailbreak command set of 862 commands (`Frameworks/JB`).
- **On-device toolchain**: Appwright in-process Swift 6.4.2 compiler (`swift`/`swiftc`), Clang/LLVM 22, ld64.lld, embedded iPhoneOS 27.0 SDK (`ios27-sdk.zip`), `xcodebuild` / `xcrun`, `codesign` / `ldid` / `zsign` (ad-hoc signing), and WASM compilation sysroots.
- **Multi-window terminal**: Top window tab bar supports multiple independent terminal sessions running side by side, switching, closing and creating new windows; each window keeps its own cwd, history and output.
- **Full-screen interactive terminal**: Inline prompt/cursor, direct input, arrow-key history, Tab/Esc, hardware keyboard, streaming output, non-sticky scrollback, dismissible keyboard, paste option, input line stays above the keyboard, ⌃C interrupt and force-terminate of the current process.
- **Built-in micro root environment**: Opens in `~/Documents/root` by default; `usr/bin` collects symlinks to all executables, `bin`/`sbin`/`usr/sbin` point to `usr/bin`, with links to `usr/lib`, `usr/include`, `usr/share`, `Library` and `AppBundle`. Seven exploit-accessible directory shortcuts are created under `root`: `Applications`, `AppGroups`, `ContainersShared`, `Media`, `MobileLibrary`, `SystemData` and `SystemGroups`. Every new terminal shows a hint and runs `ls` automatically.
- **Exploit support**: Integrates `Hotd0g` (XPC sandbox escape) and `worse_query` (App Group extension) with four permission tiers (App read-only/read-write, escape read-only/full), defaulting to “Full Sandbox Escape”; includes status detection, root directory listing and operation logs.
- **SSH / SFTP server**: In-process libssh server, default port 2222, users `mobile` / `root` / `terminal_jailed`, default password `alpine`. Supports start/stop/restart, port and password changes, copy-address, with SFTP root at Documents. Starts automatically when the app launches.
- **File manager & 9 built-in viewers**: Defaults to `root`; single tap opens by file type, long press opens an “Open With” menu: text editor, Quick Look, media player, hex editor, Plist property-list editor, image viewer, SQLite3 editor, Web Viewer and ZIP browser.
- **Command catalog & env**: `env` / `env --dirs` / `printenv`, unlimited-duration `timeout`, no default terminal timeout, `which` command path lookup, and data-workspace shortcuts `AppBundle/{bin,Library/bin,...}`.

## Editions

| | Full (`com.jbjf.terminal_jailed`) | Light (`com.jbjf.terminal_jailed_light`) |
|---|---|---|
| Minimum iOS | iOS 18.0+ | iOS 18.0+ |
| Coexists with the other build | Yes | Yes |
| Key differences | Keeps every feature plus TeX Live 2025/2026 | Removes all TeX Live data and engines, the Python A interpreter slot, Node web-editor assets, and non-working `pandoc`/`dot` |
| IPA size | **3.50 GB** (3,497,212,953 bytes; split into two `<2 GiB` release parts) | **1.15 GB** (single file) |
| Python interpreter slots | 2 (`Python` + `pythonA`) | 1 (`AShellBridge` detects this and falls back automatically) |

What the Light edition removes (about 4.57 GB of raw app contents):
- `PkgSeed/Library/texlive` (TeX Live 2025, 2026 and texmf-local) plus 20 TeX engine/dependency frameworks (`xetex`, `luahbtex`, `luatex`, `pdftex`, `xdvipdfmx`, `euptex`, `bibtex`, `makeindex`, `kpathsea`, `ptexenc`, `texlua53` and their `A` slot counterparts); also removes `texmf.cnf`, the TeX command dictionaries, empty `bin` placeholders and `.pkg` receipts.
- 217 `PythonA*` frameworks and `pythonA.framework`.
- `PkgSeed/Library/node_modules` (`monaco-editor`, `ace`, `mermaid`, `katex` and other web-editor/Mermaid assets).
- `pandoc` and `dot` (both hit unsupported opcodes in the upstream WASM runtime) and the `pandoc` receipt.

`scripts/prune_light.py` implements the pruning; `scripts/make_light.sh` builds the Light app from an APFS clone of the Full app, changes the Bundle ID, re-signs and packages the IPA.

## Project structure

```
Terminal_Jailed/
  Terminal_Jailed/            Swift / Objective-C sources, resources and lproj
    AppState.swift            Multi-window / SSH / exploit state
    MicroEnvironment.swift    root micro-environment, command & dependency links
    NativeSystemCommands.swift Native uname / sw_vers / hostname / whoami / id
    Workspace/                AShellBridge, TerminalSession, TerminalPackages, SSH, toolchain, etc.
    Workspace/PeakSSHServer.m Built-in SSH/SFTP server (libssh)
    Views/                    Terminal, file manager, SSH and exploit UI
    Exploits/                 Hotd0g / worse_query integration and LICENSE files
    Resources/bari_py/        BariStore pairing module
  scripts/
    assemble_sign.sh          Assemble Full app; sign nested binaries and main executable
    make_light.sh             Build Light app and package its IPA
    prune_light.py            Light-edition pruning logic
    fetch_runtime.sh          Verify and extract bundled runtime assets (runtime/AShellRuntime.tar.gz.part*)
    pack_ipa.py               Generic .app → IPA packer (keeps symlinks/permissions)
  runtime/                    Bundled AShellRuntime archive parts (<100 MiB each) + SHA256SUMS
  docs/ssh.png                SSH screen screenshot
  vendor/                     libssh headers/dylib and openssl.framework
  project.yml / Terminal_Jailed.xcodeproj
```

## Build & signing

Requirements: iOS 18.0+ device (the app's minimum deployment target is iOS 18.0); macOS + Xcode 27 (iPhoneOS 27.0 SDK), `xcodegen`, Python 3, `zip`/`codesign`.

The complete runtime directory `AShellRuntime/` (a-Shell 2.4.0 `Frameworks/` + `root/`, PkgSeed packages including TeX Live 2025/2026, the converted `/var/jb` commands, Swift runtime, embedded iPhoneOS SDK, etc.) is committed directly in this repository as split archive files under `runtime/` (`AShellRuntime.tar.gz.part01`, `part02`, … each `< 100 MiB`) together with `runtime/SHA256SUMS`. Verify and extract it into the repository root with:

```bash
./scripts/fetch_runtime.sh          # verify SHA-256 of all parts, extract ./AShellRuntime
# or: ./scripts/fetch_runtime.sh --archive-dir /path/to/runtime
```

`AShellRuntime/` is ignored by git. Build scripts use `$ASHELL_RUNTIME` if set, otherwise `./AShellRuntime` if present, otherwise the legacy path `/Volumes/COW/model/AShellRuntime`. Signing keychain, provisioning profile and entitlements are not included; supply your own or override the variables below:

| Variable | Purpose |
|---|---|
| `ASHELL_RUNTIME` | Runtime directory (`Frameworks/` and `root/`); defaults to `./AShellRuntime` when present |
| `SIGN_KEYCHAIN` | Keychain-db holding the signing identity (default `/tmp/fast_sign.keychain-db`; restored automatically from `../certs/sign_work.keychain-db` if missing) |
| `SIGN_IDENTITY` | Signing identity SHA-1 or name |
| `PROVISIONING_PROFILE` | `.mobileprovision` profile |
| `SIGN_ENTITLEMENTS` | Entitlements plist (default `/tmp/profile_ent.plist`; extracted from the profile automatically if missing) |
| `LIGHT_IPA` | Light IPA output path (default `build/Terminal_Jailed-light.ipa`) |
| `SKIP_IPA=1` | Build the Light app only, without packaging an IPA |

```bash
# 0. Fetch the runtime assets into ./AShellRuntime (one-time; parts verified by SHA-256)
./scripts/fetch_runtime.sh

# 1. Generate the project and build (or use the bundled Terminal_Jailed.xcodeproj)
xcodegen generate
xcodebuild -project Terminal_Jailed.xcodeproj -scheme Terminal_Jailed \
  -configuration Release -sdk iphoneos -destination 'generic/platform=iOS' \
  -derivedDataPath build CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO build

# 2. Assemble and sign the Full app → build/Assembled/Terminal_Jailed.app
./scripts/assemble_sign.sh

# 3. Package the Full IPA
python3 scripts/pack_ipa.py build/Assembled/Terminal_Jailed.app build/Terminal_Jailed-full.ipa

# 4. Build, sign and package the Light app → build/Assembled_light/Terminal_Jailed.app + build/Terminal_Jailed-light.ipa
./scripts/make_light.sh
```

Notes:
- On first run, `assemble_sign.sh` APFS-clones the runtime, signs every nested Mach-O/framework and writes a `.nested_signed` marker. Incremental runs overlay the Xcode product and re-sign `vendor/libssh/libssh.4.dylib` and `vendor/openssl.framework` every time (avoiding `libssh is not linked in this build` at SSH startup), then re-sign the main binary and embed the provisioning profile.
- `make_light.sh` clones the Full app at `build/Assembled/Terminal_Jailed.app` with APFS clone (never modifying the Full app), sets `CFBundleIdentifier` in Info.plist to `com.jbjf.terminal_jailed_light`, and signs the main binary with that identifier.
- For automated testing/screenshots, launch with `TERMINAL_JAILED_TAB=ssh|files|exploits|terminal` in the environment to pick the initial tab:
  `xcrun devicectl device process launch --device <UDID> --terminate-existing -e '{"TERMINAL_JAILED_TAB":"ssh"}' com.jbjf.terminal_jailed_light`.

Install and launch on a device:

```bash
xcrun devicectl device install app --device <UDID> build/Assembled/Terminal_Jailed.app
xcrun devicectl device process launch --device <UDID> --terminate-existing com.jbjf.terminal_jailed
xcrun devicectl device install app --device <UDID> build/Assembled_light/Terminal_Jailed.app
xcrun devicectl device process launch --device <UDID> --terminate-existing com.jbjf.terminal_jailed_light
```

## Release (v1.0.0)

Release assets (https://github.com/jbjfnb666/Terminal_Jailed/releases/tag/v1.0.0):
- `Terminal_Jailed-light.ipa` — single-file Light IPA, 1,154,152,838 bytes (~1.1 GB); SHA-256 `dc6920c046415319a159ca1a28e689676b45a4719aec3b5b43d4cf2d629daa3a`.
- `Terminal_Jailed-full.ipa.part1` — Full IPA part 1, 1,900,000,000 bytes; SHA-256 `b28984846315eaee0347f7284d595488d51811c42fc36efe70a10a2857753d55`.
- `Terminal_Jailed-full.ipa.part2` — Full IPA part 2, 1,597,212,953 bytes; SHA-256 `60fede5dae4899da3859c811127b79b3321dd88ecf7c7ee121380ad0587df569`.
- `merge-full-ipa.sh` / `merge-full-ipa.bat` — merge scripts for macOS/Linux and Windows. After downloading both parts, run the script to verify both SHA-256 checksums and merge them into `Terminal_Jailed-full.ipa`.

The Full IPA is 3,497,212,953 bytes (~3.50 GB) and is split into two parts because GitHub Release assets are limited to 2 GiB each. The `merge-full-ipa.sh` / `merge-full-ipa.bat` files at the repository root are identical to the release assets.

> The IPAs are ad-hoc signed with a development profile restricted to the build device UDID; install on other devices by re-signing with TrollStore / AltStore / your own certificate. The Light and Full editions use different Bundle IDs and can be installed side by side.

## Known limitations

- The non-jailbroken sandbox forbids `fork`/`ptrace`/executing external Mach-O binaries: commands relying on them (daemon-style jailbreak commands, lldb/debugserver attaching to other processes, etc.) exit with explicit errors.
- Interactive full-screen programs are limited in the built-in line-oriented terminal/SSH; `pandoc` and `dot` WASM builds hit exception-handling opcodes unsupported by the current a-Shell 2.4.0 WASM runtime (removed from the Light edition).
- Signing credentials are not included in this repository (supply your own keychain/provisioning profile via environment variables). The complete runtime assets are committed under `runtime/`; third-party runtime components embedded in the Full IPA are governed by their respective licenses—see [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md).

## License

Project source code is distributed as declared in this repository. Bundled or linked third-party components (a-Shell runtime, Appwright AGPL-3.0, Hotd0g GPL-3.0, worse_query GPL-3.0, BariStore MIT, libssh LGPL-2.1, OpenSSL, etc.) remain under their respective licenses—see `THIRD_PARTY_NOTICES.md` and the `LICENSE-*` files in the source tree. Builds that embed Appwright-derived code must comply with AGPL-3.0.
