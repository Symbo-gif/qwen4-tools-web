# Changelog

All notable changes are listed here. The format follows [Keep a Changelog](https://keepachangelog.com/),
and versions follow [Semantic Versioning](https://semver.org/).

## [0.1.1] - 2026-12-28

### Upgrading

- **Rebuild the protected chat page once** (`tools\build-offline-webui.ps1`): its integrity check now covers every file, so a copy built by 0.1.0 stays switched off.

### Fixed

- More secret-looking variable names are hidden from the tools (plural `KEYS`, `AccountKey`, `SSHPASS`).
- The shortcut recognises its own server more reliably, asks before loading a second model, and no longer treats end of input as "yes".
- The launchers refuse to start when another program is already listening on their port.
- `Get-Help` now shows each script's help, with each description on the right parameter.
- The newest llama.cpp build is chosen by build number.
- Python installed with the Python install manager or from the Store is found.
- Running the tests no longer clears your `QWEN4_*` variables.

### Documentation

- The chat page's permission modes, including **Bypass permissions**.
- `-NoWeb` removes the web tools only: shell commands can still reach the network.
- Setup steps: disk space, requirements and the exact llama.cpp download.

## [0.1.0] - 2026-12-27

First public release.

[0.1.1]: https://github.com/Symbo-gif/qwen4-tools-web/releases/tag/v0.1.1
[0.1.0]: https://github.com/Symbo-gif/qwen4-tools-web/releases/tag/v0.1.0
