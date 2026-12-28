#Requires -Version 7.3

<#
.SYNOPSIS
  Start the model WITH coding tools and web access. This is the opposite of start-qwen4.ps1:
  the model can run commands, read and change files, and read the web.
    .\start-qwen4-tools.ps1                              # serves http://127.0.0.1:9932
    .\start-qwen4-tools.ps1 -Workspace D:\code\myproject
  Run it in PowerShell 7.3 or newer (pwsh). Read the risks in README.md first.

.DESCRIPTION
  Same model and GPU+CPU placement as the offline launcher, plus:
    --tools all            llama.cpp's built-in tools: exec_shell_command, read_file, write_file,
                           edit_file, grep_search, file_glob_search, get_info. They run as you, on
                           this PC, starting in -Workspace, and are NOT confined to that folder.
    --mcp-servers-config   starts tools\web-mcp.py: web_search and web_fetch (public sites only).
                           Leave out with -NoWeb (shell commands can still reach the network).
  Still true: listens on 127.0.0.1 only, refuses API calls from other websites, no model
  downloads, and the chat page is the protected copy (a reply cannot make the page load pictures
  or scripts from the internet). Web access happens in the server, through the tools.

  It uses port 9932, so its chats and tool permissions are kept apart from the offline setup on
  9931. Only one of the two can run at a time (the model needs most of the memory).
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
    # port the server listens on (9931 is refused: it belongs to the offline setup)
    [ValidateRange(1024, 65535)] [int]$Port = 9932,
    # folder the tools start in (default: workspace\, created if missing)
    [string]$Workspace,
    # also load the image projector, so that pictures can be sent
    [switch]$Vision,
    # coding tools only, no web_search / web_fetch
    [switch]$NoWeb,
    # let the tools see environment variables that look like keys or tokens
    [switch]$KeepSecrets,
    # extra tuning flags, same allowlist as the offline launcher
    [string[]]$Extra = @(),
    # model file (default: QWEN4_MODEL, else the model under models\)
    [string]$ModelPath,
    # llama-server.exe (default: QWEN4_LLAMA_SERVER, else llama.cpp\<build>\llama-server.exe, else PATH)
    [string]$LlamaServer,
    # run the launcher checks and print the command line; no server start, and the port is not checked
    [switch]$DryRun
)
$ErrorActionPreference = 'Stop'
$PSNativeCommandArgumentPassing = 'Standard'
. "$PSScriptRoot\tools\paths.ps1"
. "$PSScriptRoot\tools\offline-common.ps1"
$exe = Resolve-QwenServer $LlamaServer
$model = Resolve-QwenModel $ModelPath $Quant
$webTools = "$PSScriptRoot\tools\web-mcp.py"
$mcp = "$PSScriptRoot\logs\mcp-servers.json"                 # written below, just before the server starts
if (-not $PSBoundParameters.ContainsKey('Workspace')) { $Workspace = "$PSScriptRoot\workspace" }
if (-not (Test-Path -LiteralPath $exe)) { throw "llama-server not found: $exe" }
if (-not (Test-Path -LiteralPath $model)) { throw "Model file not found: $model" }
if ($Port -eq 9931) { throw 'Port 9931 belongs to the offline setup. Use another port (default 9932) so the two keep separate chats and permissions.' }

# Tuning flags only, values checked (same rules as the offline launcher). Tools, web and network
# settings are decided by this script, not by -Extra.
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
    throw "-Extra: '$raw' is not on the allowlist (see tools\offline-common.ps1)."
}
$cfg = $OfflineConfigFiles | Where-Object { Test-Path -LiteralPath $_ }
if ($cfg) { throw "llama.cpp would load settings from: $($cfg -join ', '). Remove or rename the file(s); this launcher only runs with its own flags." }

if ([string]::IsNullOrWhiteSpace($Workspace)) { throw '-Workspace is empty. Give a folder, or leave the option out for the workspace folder next to this script.' }
if ($Workspace -match '["\r\n*?<>|]') { throw '-Workspace must not contain quotes, line breaks or the characters * ? < > |' }
if ($Workspace -match '^\s*[\\/]{2}') { throw '-Workspace must be a folder on a local drive, not a network (\\server\...) path: the command shell cannot start there.' }
# Resolve the way PowerShell does (relative to the folder you are in, ~ = your home folder).
$wsProvider = $null; $wsDrive = $null
try { $Workspace = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($Workspace, [ref]$wsProvider, [ref]$wsDrive).TrimEnd('\') }
catch { throw "-Workspace '$Workspace' is not a usable folder path (does the drive exist?)." }
if ($wsProvider.Name -ne 'FileSystem' -or $Workspace -match '^[\\/]{2}') { throw '-Workspace must be a folder on a local drive.' }
if ($Workspace -match '^[A-Za-z]:$') { throw '-Workspace must be a folder, not a whole drive.' }
if ([IO.Path]::GetFullPath($Workspace).TrimEnd('\') -ne $Workspace) { throw "-Workspace '$Workspace' is not a name Windows keeps as written (a part ends in a space or a dot, or has an extra colon)." }
for ($probe = $Workspace; $probe; $probe = Split-Path -Parent $probe) { if (Test-Path -LiteralPath $probe -PathType Leaf) { throw "-Workspace cannot be used: $probe is a file, not a folder." } }
if (-not $NoWeb) {
    if (-not (Test-Path -LiteralPath $webTools)) { throw "Web tools file not found: $webTools (start with -NoWeb to run without web access)." }
    $python = Resolve-QwenPython
}

$base = 2700 + [int]($Ctx * 10.7 / 1024)
if ($model -match 'Q4_K_P') { $base += 600 }
if ($Vision) { $base += 950 }
$free = Get-QwenFreeVramMiB
if ($free -lt 0) { Write-Warning 'nvidia-smi was not found, so free VRAM is unknown and no GPU expert cache is used. This setup is made for an NVIDIA GPU.' }
if ($MoeCacheMiB -lt 0) {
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
    '--temp', '1.0', '--top-p', '0.95', '--top-k', '20', '--min-p', '0',
    '--tools', 'all')
if (-not $NoWeb) { $a += @('--mcp-servers-config', $mcp) }
if ($MoeCacheMiB -gt 0) { $a += @('--moe-cache-mib', "$MoeCacheMiB", '-b', '2048', '-ub', '2048') }
if ($Vision) { $a += @('--mmproj', (Resolve-QwenProjector $model)) }

# Chat page: the protected copy, so that text the model read on the web cannot make the page itself
# fetch pictures or scripts (the usual way a hostile page gets data out of a chat).
$webui = Join-Path "$PSScriptRoot\webui" (Split-Path (Split-Path $exe) -Leaf)
if (-not (($extraClean -ccontains '--no-ui') -or ($extraClean -ccontains '--no-webui'))) {
    $want = if (Test-Path -LiteralPath "$webui.sha256") { (Get-Content -Raw -LiteralPath "$webui.sha256").Trim() } else { $null }
    $have = Get-OfflineFileHash $webui
    if ($want -and $have -and $want -eq $have) { $a += @('--path', $webui) }
    else { $a += '--no-ui'; Write-Warning "No intact protected chat page in $webui, so the chat page is switched off (the API still works). See README.md, 'Build the protected chat page'." }
}
$a += $extraClean

$shown = @($a); for ($i = 0; $i -lt $shown.Count - 1; $i++) { if ($shown[$i] -ceq '--api-key') { $shown[$i + 1] = '***' } }
Write-Host "llama-server $($shown -join ' ')" -ForegroundColor DarkGray
# Variables that look like keys, tokens or passwords are not passed on: every command the model runs
# could read them. (Not a wall: a command can still read your saved variables from the registry.)
$secretName = '^(CLAUDE|ANTHROPIC)|TOKEN|SECRET|PASSW|PASSPHRASE|CREDENTIAL|APIKEY|AUTHKEY|COOKIE|WEBHOOK|(^|_)DSN$|CONN(ECTION)?_?STR|(^|_)AUTH($|_)|(^|_)KEYS?($|_)|_(PAT|PASS|PWD)$|ACCOUNTKEY|SSHPASS'
$secretValue = '://[^/\s:@]+:[^/\s@]+@'       # an address with a user name and password in it, e.g. DATABASE_URL
$secretNames = @(if (-not $KeepSecrets) { Get-ChildItem Env: | Where-Object { $_.Name -ne 'SSH_AUTH_SOCK' -and ($_.Name -match $secretName -or $_.Value -match $secretValue) } | ForEach-Object Name })
Write-Host "Tools start in: $Workspace$(if (-not (Test-Path -LiteralPath $Workspace)) { '  (will be created)' })" -ForegroundColor Yellow
# Names that llama.cpp reads are removed with or without -KeepSecrets (below), so they are not listed here.
$listed = @($secretNames | Where-Object { $_ -notmatch $OfflineEnvScrub -or $_ -match 'PROXY|SSL_CERT|CURL_CA' })
if ($listed) { Write-Host "Hidden from the tools ($($listed.Count) variables that look like secrets; -KeepSecrets passes them on): $($listed -join ', ')" -ForegroundColor DarkGray }
if ($DryRun) { Write-Host "Dry run: launcher checks passed, server not started."; return }
# llama.cpp can listen on a port that is already taken, and then either program may get the requests.
$holders = @(Get-QwenPortHolder $Port)
if ($holders) { throw "Port $Port is already in use by $(($holders | ForEach-Object { "$($_.ProcessName) (pid $($_.Id))" }) -join ', '). Close that program, or choose another port with -Port." }

$null = New-Item -ItemType Directory -Force -Path $Workspace
if (-not $NoWeb) {
    $null = New-Item -ItemType Directory -Force -Path (Split-Path -Parent $mcp)
    @{ mcpServers = @{ web = @{ command = $python; args = @('-I', '-X', 'utf8', $webTools) } } } | ConvertTo-Json -Depth 5 | Set-Content -LiteralPath $mcp -Encoding utf8
}
Write-Host "TOOLS + WEB mode. The model can run commands and change files on this PC$(if (-not $NoWeb) { ' and read the web' })." -ForegroundColor Yellow
Write-Host "API: http://127.0.0.1:$Port/v1  (model name: qwen4-local)   Chat window: .\chat-qwen4.ps1 -Port $Port   Ctrl+C to stop" -ForegroundColor Green

# Environment: drop the variables llama.cpp reads for its own settings, tokens and plug-ins, so only
# the flags above apply. Proxy and certificate variables are left alone here (web access is wanted).
$saved = @{}; $here = Get-Location
try {
    foreach ($v in @(Get-ChildItem Env: | Where-Object { ($_.Name -match $OfflineEnvScrub -and $_.Name -notmatch 'PROXY|SSL_CERT|CURL_CA') -or $_.Name -in $secretNames })) { $saved[$v.Name] = $v.Value; Remove-Item -LiteralPath "Env:$($v.Name)" }
    Set-Location -LiteralPath $Workspace
    & $exe @a
}
finally {
    foreach ($k in $saved.Keys) { Set-Item -LiteralPath "Env:$k" -Value $saved[$k] }     # variables first: going back can fail
    try { Set-Location -LiteralPath $here -ErrorAction Stop } catch { Write-Warning "The folder this was started from is gone ($here); staying in $Workspace." }
}
