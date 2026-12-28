<p align="center"><img src="assets/icon.png" width="96" alt=""></p>

<h1 align="center">qwen4-tools-web</h1>

<p align="center">A local Qwen4 model that can run commands, edit files and read the web.</p>

<p align="center">
  <a href="https://github.com/Symbo-gif/qwen4-tools-web/actions/workflows/ci.yml"><img src="https://github.com/Symbo-gif/qwen4-tools-web/actions/workflows/ci.yml/badge.svg" alt="CI"></a>
  <a href="LICENSE"><img src="https://img.shields.io/badge/license-MIT-blue.svg" alt="MIT license"></a>
  <img src="https://img.shields.io/badge/platform-Windows-0078D4.svg" alt="Windows">
  <img src="https://img.shields.io/badge/PowerShell-7.3%2B-5391FE.svg" alt="PowerShell 7.3+">
</p>

> [!WARNING]
> In this mode the model can run any command and change any file **your Windows account can**. The
> workspace folder is where it starts, not a fence. Keep the permission prompts on, read commands before
> allowing them, and stop the server when you are not using it.

## What you get

| Tool | What it does |
|---|---|
| `exec_shell_command`, `background_task` | Runs a command in `cmd.exe` as you |
| `read_file`, `write_file`, `edit_file` | Reads and changes files |
| `grep_search`, `file_glob_search`, `get_info` | Searches files; reports OS and folder |
| `web_fetch` | Reads a public page or text file as text (no JavaScript) |
| `web_search` | Stack Overflow, GitHub, MDN, Wikipedia, Hacker News, npm, crates.io |

The file and shell tools are llama.cpp's built-in ones (marked experimental there). The web tools are
[`tools/web-mcp.py`](tools/web-mcp.py), a small MCP server with no dependencies.

> [!NOTE]
> The model tested here is a community **uncensored** build: it has no refusals trained into it. Treat
> what it writes, and what it is allowed to do, accordingly. Other Qwen4-35B-A3B GGUF files should work
> but have not been tried.

## Requirements

- Windows 10 or 11 with [PowerShell 7.3+](https://learn.microsoft.com/powershell/scripting/install/installing-powershell-on-windows)
- NVIDIA GPU with 8 GB of VRAM and 32 GB of RAM (tested: RTX 4060 8 GB)
- About 45 GB of free disk space on an SSD for the IQ4_XS model (50 GB for Q4_K_P)
- [llama.cpp](https://github.com/ggml-org/llama.cpp/releases/tag/b13728), Windows x64 CUDA build (tested: **b13728**; the launcher uses `--moe-cache-mib`, a build without that flag will not work)
- A Qwen4-35B-A3B GGUF (tested: [this build](https://huggingface.co/HauhauCS/Qwen4-35B-A3B-Uncensored-HauhauCS-Aggressive), IQ4_XS and Q4_K_P)
- Python 3.12+ (for the web tools)
- Chrome (preferred) or Edge for the chat window
- [Git](https://git-scm.com/download/win), or download the repository as a ZIP from its **Code** button on GitHub

## Setup

```powershell
git clone https://github.com/Symbo-gif/qwen4-tools-web
cd qwen4-tools-web
```

1. **llama.cpp:** from [release b13728](https://github.com/ggml-org/llama.cpp/releases/tag/b13728) download
   `llama-b13728-bin-win-cuda-12.4-x64.zip` and `cudart-llama-bin-win-cuda-12.4-x64.zip` (the tested pair),
   and unpack both into `llama.cpp\b13728\` (name the folder after the build).
2. **Model:** put the `.gguf` file anywhere under `models\`. To use `-Vision`, also download
   `mmproj-Qwen4-35B-A3B-Uncensored-HauhauCS-Aggressive-f16.gguf` (about 0.9 GB) from the
   [model page](https://huggingface.co/HauhauCS/Qwen4-35B-A3B-Uncensored-HauhauCS-Aggressive) and put it in the same folder as the model.

Keep them elsewhere instead by setting `QWEN4_LLAMA_SERVER` and `QWEN4_MODEL` to their full paths.
The folder that holds `llama-server.exe` (also one found on PATH) must still be named after the build,
for example `b13728`, or the chat page stays off.
If you downloaded this repository as a ZIP, run `Get-ChildItem -Recurse *.ps1 | Unblock-File` once.

3. **Check**, then optionally add the desktop shortcut:

```powershell
.\start-qwen4-tools.ps1 -DryRun
```

```powershell
.\install-shortcut.ps1
```

4. **Build the protected chat page** (once per llama.cpp build). Start `.\start-qwen4.ps1 -BuiltInUi`,
   run `.\tools\build-offline-webui.ps1` in a second window, then stop the first server with Ctrl+C.
   If you built the page with an earlier version of these scripts, build it once more.

## Use

| What | Command |
|---|---|
| Start and open the chat | the **Qwen4 Tools + Web** shortcut, or `.\qwen4-shortcut.ps1` |
| Start the server only | `.\start-qwen4-tools.ps1` |
| Work in another folder | `.\start-qwen4-tools.ps1 -Workspace D:\code\myproject` |
| Without the web tools (shell commands can still reach the network) | `.\start-qwen4-tools.ps1 -NoWeb` |
| The same model with no tools and no internet | `.\qwen4-shortcut.ps1 -Mode Offline` |

The chat page has three permission modes. In **Auto** (the default) it asks before a tool runs, unless you
chose "Always allow" for it. One click can also always allow a whole group: all the built-in tools, or both web
tools. **Always ask** asks every time. **Bypass permissions** runs everything without asking: do not use it.
Think twice before allowing a whole group, or always allowing `exec_shell_command` or `web_fetch`.

### General web search

Public search pages turn automated requests away, and this project does not try to get around that. Out
of the box `web_search` uses developer APIs that need no account. For general search, save a
[Brave Search API](https://brave.com/search/api/) key as the only line of `tools\brave-search-key.txt`
(ignored by git). That path has not been tested with a real key.

## Safety measures

- The server listens on `127.0.0.1` only and refuses requests from other websites.
- `web_fetch` refuses this PC, private and link-local addresses, also after redirects and DNS changes.
  (Behind a configured proxy only the first check applies.)
- Environment variables that look like keys, tokens or passwords are not passed to the tools.
- The chat page is the protected copy, so a reply cannot make it load anything from the internet.

## Limits

- Any program on this PC can call the tools while the server runs, with no prompt: the prompts live in
  the chat page, not in the server.
- Secret detection goes by name and shape. `-KeepSecrets` turns it off.
- Shell commands stop after 10 seconds unless the model asks for up to 60 or uses a background task.
- One web call is answered within 24 seconds and reads at most 3 MB.

## Performance

Measured on an RTX 4060 8 GB with 32 GB of RAM, build b13728, IQ4_XS, 64K context:

| | |
|---|---|
| Generation | about 31 tokens/s with a 1 GB GPU expert cache, 37 with 2 GB |
| Prompt reading | about 950 tokens/s |

The attention layers run on the GPU and the MoE experts stay in system RAM. Your numbers will differ.

## Help and contributing

[Wiki](https://github.com/Symbo-gif/qwen4-tools-web/wiki) · [Discussions](https://github.com/Symbo-gif/qwen4-tools-web/discussions) · [Contributing](CONTRIBUTING.md) · [Security](SECURITY.md) · [Changelog](CHANGELOG.md)

## Related projects

- [qwen4-offline](https://github.com/Symbo-gif/qwen4-offline): The model with no tools and no internet
- [claude-qwen4](https://github.com/Symbo-gif/claude-qwen4): Claude Code plans and reviews, the local model writes the code

## License and trademarks

[MIT](LICENSE). The model, llama.cpp and other software you download have their own licenses.

This is an independent community project. It is not affiliated with or endorsed by Alibaba (Qwen), ggml-org (llama.cpp), Brave or the model publisher. Product names
are used only to say what works together.
