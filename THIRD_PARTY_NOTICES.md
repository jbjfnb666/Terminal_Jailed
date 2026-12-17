# Third-Party Notices

Terminal_Jailed integrates or bundles the following third-party components. Refer to each upstream project for full license terms and source code.

| Component | License | Notes / Location |
|---|---|---|
| a-Shell 2.4.0 runtime (`AShellRuntime/`) | Upstream project license (BSD-3-Clause) | Embedded terminal runtime, commands and frameworks; prepared separately from `a-Shell_2.4.0.ipa`. Upstream: https://github.com/holzschu/a-shell |
| Appwright | AGPL-3.0 | In-process Swift toolchain integration (`PeakSwiftToolchain.dylib`, `ResourceDir`, `SwiftRuntime`); license, NOTICE and third-party license texts in `Licenses/Appwright/`. IPA builds embed Appwright-derived code; comply with AGPL-3.0 when redistributing. Upstream: https://github.com/blackpaw-studio/appwright |
| Hotd0g | GPL-3.0 | XPC sandbox-escape research integration; see `Terminal_Jailed/Exploits/LICENSE-hotd0g`. |
| worse_query | GPL-3.0 | App Group sandbox-escape research integration; see `Terminal_Jailed/Exploits/LICENSE-worse_query`. |
| BariStore | MIT | Python pairing / RemotePairing / RSD implementation under `Terminal_Jailed/Resources/bari_py/`; license in `Terminal_Jailed/Resources/bari_py/BARISTORE_LICENSE.txt`. |
| libssh | LGPL-2.1 | Built-in SSH/SFTP server; prebuilt dynamic library and headers under `vendor/libssh/`. |
| OpenSSL | OpenSSL License / SSLeay License | libssh dependency; prebuilt framework under `vendor/openssl.framework/`. |
| /var/jb jailbreak command set (`Frameworks/JB`) | Upstream licenses | Mach-O rewrites of Procursus/Dopamine and system commands, converted from the reference jailbroken device; license texts are retained alongside original packages. |
| Python 3.13 / Perl / Node.js / FFmpeg / Vim / Helix / gitoxide / Clang-LLVM / Swift / ImageMagick / Ruff | PSF, Artistic/GPL, MIT, LGPL/GPL, Vim, MPL-2.0, MIT/Apache-2.0, Apache-2.0 with LLVM exception, Apache-2.0, ImageMagick, MIT | Bundled inside `AShellRuntime/Frameworks` and `AShellRuntime/root`; see upstream projects for full terms. |
| TeX Live 2025 / 2026 | LPPL / GPL / other free licenses per package | Bundled only in the Full build under `PkgSeed/Library/texlive`; removed entirely from the Light build. |
| MetricMeasurement | Upstream license | Non-jailbroken process-metrics reference; see `Terminal_Jailed/SystemMetrics/README.md`. |

The Release IPAs are ad-hoc signed for a registered development device UDID. No third-party proprietary content is claimed as original work.
