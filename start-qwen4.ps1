#Requires -Version 7.3

<#
.SYNOPSIS
  Start a Qwen4-35B-A3B model on llama.cpp, offline, with a GPU+CPU split sized for an 8 GB NVIDIA
  card and 32 GB of RAM. Serves OpenAI-style /v1/chat/completions and Anthropic-style /v1/messages
  on http://127.0.0.1:9931. Run it in PowerShell 7.3 or newer (pwsh).

.DESCRIPTION
  Placement: attention / router layers on the GPU, MoE experts in system RAM (-cmoe), plus a GPU
  cache of hot experts sized from the VRAM that is free at launch. The n-gram table stays on disk
  and is read on demand, so keep the model on an SSD.

  Offline: the server listens on 127.0.0.1 only, refuses API calls from web pages of other sites,
  and is started so that it cannot download anything:
    --offline            no model downloads (this flag does NOT cover picture links in requests)
    dead proxy variables any other fetch (e.g. an http picture link with -Vision) is sent to
                         127.0.0.1:9, where nothing listens, and fails
    -Extra allowlist     only tuning flags with checked values pass
    protected chat page  served from webui\ with a policy that stops it loading or contacting
                         anything but this PC; without that copy the chat page is switched off

.EXAMPLE
  .\start-qwen4.ps1                        # 64K context, auto-sized expert cache
  .\start-qwen4.ps1 -Quant Q4_K_P -Ctx 32768
  .\start-qwen4.ps1 -Vision                # also load the image projector (~1 GB more VRAM)
  .\start-qwen4.ps1 -Extra '--reasoning-effort','low'
#>
param(
    # part of the model file name, when you keep several (ignored with -ModelPath or QWEN4_MODEL)
    [string]$Quant,
    # context size in tokens
    [ValidateRange(4096, 1048576)] [int]$Ctx = 65536,
    # GPU expert cache in MiB: -1 = size from free VRAM, 0 = no GPU expert cache
    [ValidateRange(-1, 8192)] [int]$MoeCacheMiB = -1,
    # CPU threads: physical cores; more is slower
    [ValidateRange(1, 64)] [int]$Threads = 8,
    # port the server listens on
    [ValidateRange(1024, 65535)] [int]$Port = 9931,
    # also load the image projector, so that pictures can be sent
    [switch]$Vision,
    # extra tuning flags (allowlist in tools\offline-common.ps1), passed through
    [string[]]$Extra = @(),
    # serve llama.cpp's original, unprotected chat page (only to rebuild the protected copy)
    [switch]$BuiltInUi,
    # model file (default: QWEN4_MODEL, else the model under models\)
    [string]$ModelPath,
    # llama-server.exe (default: QWEN4_LLAMA_SERVER, else llama.cpp\<build>\llama-server.exe, else PATH)
    [string]$LlamaServer,
    # check files and settings and print the command line; no server start, and the port is not checked
    [switch]$DryRun
)
$ErrorActionPreference = 'Stop'
$PSNativeCommandArgumentPassing = 'Standard'     # each argument reaches llama-server exactly as one argument
. "$PSScriptRoot\tools\paths.ps1"
. "$PSScriptRoot\tools\offline-common.ps1"
$exe = Resolve-QwenServer $LlamaServer
$model = Resolve-QwenModel $ModelPath $Quant
if (-not (Test-Path -LiteralPath $exe)) { throw "llama-server not found: $exe" }
if (-not (Test-Path -LiteralPath $model)) { throw "Model file not found: $model" }

# ---------------------------------------------------------------------------------------------
# Offline guard 1: -Extra is an allowlist, and every value is checked for its kind (number, plain
# word, key, JSON), so nothing that looks like a flag, URL, path or quoted text can ride along.
# ---------------------------------------------------------------------------------------------
$extraClean = [Collections.Generic.List[string]]::new()
for ($i = 0; $i -lt $Extra.Count; $i++) {
    $raw = "$($Extra[$i])"
    $k = Get-OfflineFlagKind $raw
    if ($k.Kind -eq 'switch') { $extraClean.Add($k.Flag); continue }
    if ($k.Kind -in 'number', 'word', 'key', 'json') {
        if ($i + 1 -ge $Extra.Count) { throw "-Extra: $raw needs a value." }
        $val = "$($Extra[++$i])"
        $why = Test-OfflineValue $k.Kind $val
        if ($why) { throw "-Extra: value '$val' for $raw is not allowed: it $why." }
        $extraClean.Add($k.Flag); $extraClean.Add($val); continue
    }
    throw "-Extra: '$raw' is not on this offline launcher's allowlist (see tools\offline-common.ps1)."
}

# ---------------------------------------------------------------------------------------------
# Offline guard 2: llama.cpp reads config.ini from these places without being asked. A file there
# could switch on downloads, tunnels or tools, so refuse to start if one exists.
# ---------------------------------------------------------------------------------------------
$cfg = $OfflineConfigFiles | Where-Object { Test-Path -LiteralPath $_ }
if ($cfg) { throw "llama.cpp would load settings from: $($cfg -join ', '). Remove or rename the file(s); this launcher only runs with its own flags." }

# VRAM the server needs before any expert cache (MiB), measured on an RTX 4060 8 GB.
$base = 2700 + [int]($Ctx * 10.7 / 1024)            # non-expert weights + compute buffers + q8_0 KV cache
if ($model -match 'Q4_K_P') { $base += 600 }
if ($Vision) { $base += 950 }
$free = Get-QwenFreeVramMiB
if ($free -lt 0) { Write-Warning 'nvidia-smi was not found, so free VRAM is unknown and no GPU expert cache is used. This setup is made for an NVIDIA GPU.' }
if ($MoeCacheMiB -lt 0) {
    # keep 1200 MiB spare: past ~7.7 GB Windows silently spills into shared memory and speed collapses
    $MoeCacheMiB = [Math]::Min(2048, [Math]::Max(0, $free - $base - 1200))
    if ($MoeCacheMiB -lt 512) { $MoeCacheMiB = 0 }
}
$freeRam = [math]::Round((Get-CimInstance Win32_OperatingSystem).FreePhysicalMemory / 1MB, 1)
Write-Host "VRAM free $free MiB, server base ~$base MiB, expert cache $MoeCacheMiB MiB | free RAM $freeRam GB"
if ($free -lt $base + 400) { Write-Warning "Little free VRAM: close GPU-heavy apps or lower -Ctx, otherwise expect a large slowdown." }
$needRam = if ($model -match 'Q4_K_P') { 21 } else { 18 }
if ($freeRam -lt $needRam) { Write-Warning "This model wants about $needRam GB of free RAM; only $freeRam GB is free. It will still run, but Windows will page model weights in and out." }

$a = @('-m', $model, '--alias', 'qwen4-local', '--host', '127.0.0.1', '--port', "$Port",
    '--offline', '--cors-origins', 'localhost',
    '-c', "$Ctx", '-np', '1',
    '-ngl', 'all', '-cmoe',
    '-t', "$Threads", '-fa', 'on', '-ctk', 'q8_0', '-ctv', 'q8_0',
    '--temp', '1.0', '--top-p', '0.95', '--top-k', '20', '--min-p', '0')
if ($MoeCacheMiB -gt 0) { $a += @('--moe-cache-mib', "$MoeCacheMiB", '-b', '2048', '-ub', '2048') }
if ($Vision) { $a += @('--mmproj', (Resolve-QwenProjector $model)) }

# ---------------------------------------------------------------------------------------------
# Offline guard 3: the chat page. llama.cpp's own page loads whatever a reply links to. Serve the
# protected copy made by tools\build-offline-webui.ps1, and only if its files are exactly the
# ones that script wrote (hash recorded next to the folder). No copy = no chat page.
# ---------------------------------------------------------------------------------------------
$webui = Join-Path "$PSScriptRoot\webui" (Split-Path (Split-Path $exe) -Leaf)
$uiOffByUser = ($extraClean -ccontains '--no-ui') -or ($extraClean -ccontains '--no-webui')
if ($BuiltInUi) {
    Write-Warning "-BuiltInUi: serving llama.cpp's ORIGINAL chat page. A picture link in a reply would be fetched from the internet. Use this only to run tools\build-offline-webui.ps1, and do not chat in it."
}
elseif (-not $uiOffByUser) {
    $want = if (Test-Path -LiteralPath "$webui.sha256") { (Get-Content -Raw -LiteralPath "$webui.sha256").Trim() } else { $null }
    $have = Get-OfflineFileHash $webui
    if ($want -and $have -and $want -eq $have) { $a += @('--path', $webui) }
    else {
        $a += '--no-ui'
        Write-Warning "No intact protected chat page in $webui, so the chat page is switched off (the API still works). To build it: start once with -BuiltInUi, run tools\build-offline-webui.ps1, then start normally."
    }
}
$a += $extraClean

$shown = @($a); for ($i = 0; $i -lt $shown.Count - 1; $i++) { if ($shown[$i] -ceq '--api-key') { $shown[$i + 1] = '***' } }
Write-Host "llama-server $($shown -join ' ')" -ForegroundColor DarkGray
if ($DryRun) { Write-Host "Dry run: launcher checks passed, server not started."; return }

# llama.cpp can listen on a port that is already taken, and then either program may get the requests.
$holders = @(Get-QwenPortHolder $Port)
if ($holders) { throw "Port $Port is already in use by $(($holders | ForEach-Object { "$($_.ProcessName) (pid $($_.Id))" }) -join ', '). Close that program, or choose another port with -Port." }

Write-Host "Offline-only. API: http://127.0.0.1:$Port/v1  (model name: qwen4-local)   Chat window: .\chat-qwen4.ps1   Ctrl+C to stop" -ForegroundColor Green
if ($Vision) { Write-Host "Vision: attach pictures or send them as base64. http(s) picture links are not fetched in this setup." -ForegroundColor Yellow }

# ---------------------------------------------------------------------------------------------
# Offline guard 4: the server's environment. Remove every variable llama.cpp reads for settings,
# tokens, endpoints, caches and plug-ins, and point its HTTP client at a proxy address where nothing
# listens, so any fetch it still attempts fails on this PC. The caller's environment is put back
# when the server stops.
# ---------------------------------------------------------------------------------------------
$saved = @{}
try {
    foreach ($v in @(Get-ChildItem Env: | Where-Object { $_.Name -match $OfflineEnvScrub })) { $saved[$v.Name] = $v.Value; Remove-Item -LiteralPath "Env:$($v.Name)" }
    foreach ($n in 'HTTP_PROXY', 'HTTPS_PROXY', 'ALL_PROXY') { Set-Item -LiteralPath "Env:$n" -Value $OfflineDeadProxy }
    & $exe @a
}
finally {
    foreach ($n in 'HTTP_PROXY', 'HTTPS_PROXY', 'ALL_PROXY') { Remove-Item -LiteralPath "Env:$n" -ErrorAction SilentlyContinue }
    foreach ($k in $saved.Keys) { Set-Item -LiteralPath "Env:$k" -Value $saved[$k] }
}
