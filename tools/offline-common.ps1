# Shared by the launchers and the tools in this folder.
# One place for what the offline setup allows. Dot-source it; it only defines variables and functions.

# llama-server flags a user may add through -Extra, by the kind of value they take.
$OfflineNumberFlags = '-t --threads -tb --threads-batch -c --ctx-size -n --predict --n-predict -b --batch-size -ub --ubatch-size --keep ' +
    '-ncmoe --n-cpu-moe --moe-cache-mib --moe-cache-cpu-share -ncffn --n-cpu-ffn -lv --verbosity --log-verbosity -s --seed ' +
    '--temp --temperature --top-k --top-p --min-p --repeat-penalty --presence-penalty --frequency-penalty ' +
    '--spec-draft-n-max --spec-draft-n-min -ctxcp --ctx-checkpoints -cms --checkpoint-min-step -cram --cache-ram ' +
    '--cache-reuse -np --parallel -to --timeout --threads-http --reasoning-budget' -split ' '
$OfflineWordFlags = '-fa --flash-attn -ctk --cache-type-k -ctv --cache-type-v -lm --load-mode -lzm --lazy-mode --log-colors ' +
    '--spec-type --reasoning-format -rea --reasoning --reasoning-effort' -split ' '
$OfflineKeyFlags = @('--api-key')
$OfflineJsonFlags = @('--chat-template-kwargs')
$OfflineSwitches = '-cmoe --cpu-moe --moe-cache-fit -v --verbose --log-verbose --context-shift --no-context-shift --metrics --slots --no-slots ' +
    '--jinja --no-jinja --reasoning-preserve --no-reasoning-preserve --no-ui --no-webui --log-timestamps --no-log-timestamps ' +
    '--log-prefix --no-log-prefix -cb --cont-batching -nocb --no-cont-batching' -split ' '
# Flags only the launcher itself sets (never accepted from -Extra).
$OfflineLauncherValueFlags = '-m --alias --host --port --cors-origins -ngl --mmproj --path' -split ' '
$OfflineLauncherSwitches = @('--offline')

# llama.cpp reads these without being asked (the last one is moved into %APPDATA%\llama at start).
$OfflineConfigFiles = @("$env:APPDATA\llama\config.ini", "$env:APPDATA\llama.cpp\config.ini", "$env:ProgramData\llama\config.ini", "$env:ProgramData\llama.cpp\config.ini")

# Environment variables removed from the server's environment (settings, tokens, endpoints, caches, plug-in DLL path, proxies).
$OfflineEnvScrub = '^(LLAMA|GGML_|HF_|HUGGINGFACE_|MODEL_ENDPOINT$|XDG_CACHE_HOME$|MTMD_|NO_PROXY$|SSL_CERT_(FILE|DIR)$|CURL_CA_BUNDLE$|(HTTP|HTTPS|ALL)_PROXY$)'
$OfflineDeadProxy = 'http://127.0.0.1:9'

# Policy of the protected chat page: scripts, styles, pictures, fonts, frames and web connections from this PC only.
$OfflineCsp = "default-src 'self'; script-src 'self' 'unsafe-inline' 'unsafe-eval' 'wasm-unsafe-eval' blob:; style-src 'self' 'unsafe-inline'; " +
    "img-src 'self' data: blob:; media-src 'self' data: blob:; font-src 'self' data:; connect-src 'self' data: blob:; " +
    "worker-src 'self' blob:; frame-src 'self' data: blob:; child-src 'self' data: blob:; object-src 'none'; " +
    "form-action 'self'; base-uri 'self'; manifest-src 'self'"

function Get-OfflineFlagKind([string]$Flag) {
    # '--top_k' is the same flag as '--top-k' for llama.cpp; flags are case-sensitive.
    $f = if ($Flag.StartsWith('--')) { $Flag.Replace('_', '-') } else { $Flag }
    $kind = if ($OfflineSwitches -ccontains $f) { 'switch' } elseif ($OfflineNumberFlags -ccontains $f) { 'number' } elseif ($OfflineWordFlags -ccontains $f) { 'word' } `
        elseif ($OfflineKeyFlags -ccontains $f) { 'key' } elseif ($OfflineJsonFlags -ccontains $f) { 'json' } `
        elseif ($OfflineLauncherSwitches -ccontains $f) { 'launcher-switch' } elseif ($OfflineLauncherValueFlags -ccontains $f) { 'launcher-value' } else { $null }
    [pscustomobject]@{ Flag = $f; Kind = $kind }
}

function Test-OfflineValue([string]$Kind, [string]$Value) {
    # Returns $null when the value is acceptable for that kind of flag, otherwise the reason.
    switch ($Kind) {
        'number' { if ($Value -cnotmatch '^-?\d+(\.\d+)?$') { return 'must be a number' } }
        'word' { if ($Value -cnotmatch '^[A-Za-z0-9][A-Za-z0-9_+,.-]*$') { return 'must be a plain word' } }
        'key' { if ($Value -cnotmatch '^[A-Za-z0-9._~+=,-]{1,200}$') { return 'may only contain letters, digits and . _ ~ + = , -' } }
        'json' {
            if ($Value -match '://|\\\\|[\r\n\x00]') { return 'must not contain URLs or network paths' }
            try { $o = $Value | ConvertFrom-Json -ErrorAction Stop } catch { return 'must be a JSON object' }
            if ($Value.Trim() -notmatch '(?s)^\{.*\}$' -or $null -eq $o -or $o.GetType().Name -ne 'PSCustomObject') { return 'must be a JSON object' }
        }
    }
    $null
}

function Get-OfflineFileHash([string]$Folder) {
    # One hash over the name and content of every file in the chat page copy, so a changed, added or
    # removed file is noticed. $null when the folder is missing or is not a chat page.
    foreach ($n in 'index.html', 'service-worker.js', 'sw.js') { if (-not (Test-Path -LiteralPath (Join-Path $Folder $n) -PathType Leaf)) { return $null } }
    $root = (Get-Item -LiteralPath $Folder).FullName.TrimEnd('\')
    $sha = [Security.Cryptography.SHA256]::Create()
    $list = [string[]]@(foreach ($f in Get-ChildItem -LiteralPath $root -Recurse -File -Force) {
            "$($f.FullName.Substring($root.Length + 1))|$([BitConverter]::ToString($sha.ComputeHash([IO.File]::ReadAllBytes($f.FullName))))" })
    [Array]::Sort($list, [StringComparer]::Ordinal)
    ([BitConverter]::ToString($sha.ComputeHash([Text.Encoding]::UTF8.GetBytes($list -join "`n"))) -replace '-', '').ToLower()
}
