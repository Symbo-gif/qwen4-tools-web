# Where the pieces are. For each one: the parameter, else the environment variable, else what is found
# in this folder. Dot-source it; it only defines variables and functions.
$QwenRoot = Split-Path -Parent $PSScriptRoot

function Resolve-QwenServer([string]$Path) {
    if (-not $Path) { $Path = $env:QWEN4_LLAMA_SERVER }
    if (-not $Path) {
        # newest build under llama.cpp\ (highest b<number> in the folder name), then whatever is on PATH
        $found = Get-ChildItem -LiteralPath (Join-Path $QwenRoot 'llama.cpp') -Directory -ErrorAction SilentlyContinue |
            ForEach-Object { Join-Path $_.FullName 'llama-server.exe' } | Where-Object { Test-Path -LiteralPath $_ } |
            Sort-Object { if ((Split-Path (Split-Path $_) -Leaf) -match '(?<![a-z])b(\d+)') { [long]$Matches[1] } else { 0 } }, { $_ } | Select-Object -Last 1
        $Path = if ($found) { $found } else { (Get-Command llama-server.exe -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1).Source }
    }
    if (-not $Path -or -not (Test-Path -LiteralPath $Path -PathType Leaf)) {
        throw "llama-server.exe not found$(if ($Path) { ": $Path" }). Unpack a llama.cpp release into $QwenRoot\llama.cpp\<build>\, or set QWEN4_LLAMA_SERVER."
    }
    (Get-Item -LiteralPath $Path).FullName
}

function Resolve-QwenModel([string]$Path, [string]$Quant) {
    if (-not $Path) { $Path = $env:QWEN4_MODEL }
    if ($Path) {
        if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { throw "Model file not found: $Path" }
        return (Get-Item -LiteralPath $Path).FullName
    }
    $dir = Join-Path $QwenRoot 'models'
    $all = @(Get-ChildItem -LiteralPath $dir -Filter *.gguf -File -Recurse -ErrorAction SilentlyContinue | Where-Object Name -notlike 'mmproj*' | Sort-Object FullName)
    if ($Quant) { $all = @($all | Where-Object Name -like "*$Quant*") }
    if ($all.Count -gt 1) { $preferred = @($all | Where-Object Name -like '*IQ4_XS*'); if ($preferred.Count -eq 1) { $all = $preferred } }
    if ($all.Count -eq 1) { return $all[0].FullName }
    if (-not $all) { throw "No model found$(if ($Quant) { " for -Quant $Quant" }). Put the .gguf file under $dir, or set QWEN4_MODEL to its path." }
    throw "More than one model under $dir. Choose with -Quant or -ModelPath, or set QWEN4_MODEL."
}

function Resolve-QwenProjector([string]$Model) {
    if ($env:QWEN4_MMPROJ) { $found = $env:QWEN4_MMPROJ }
    else { $found = (Get-ChildItem -LiteralPath (Split-Path -Parent $Model) -Filter 'mmproj*.gguf' -File -ErrorAction SilentlyContinue | Select-Object -First 1).FullName }
    if (-not $found -or -not (Test-Path -LiteralPath $found -PathType Leaf)) { throw '-Vision needs the image projector (mmproj*.gguf) next to the model, or QWEN4_MMPROJ.' }
    $found
}

function Resolve-QwenPython {
    # QWEN4_PYTHON, else the first python.exe on PATH that answers as 3.12 or newer. The Microsoft Store
    # placeholder fails that test, so Store and install-manager Pythons next to it can be used.
    $candidates = @(if ($env:QWEN4_PYTHON) { $env:QWEN4_PYTHON }
        else { Get-Command python.exe -CommandType Application -All -ErrorAction SilentlyContinue | ForEach-Object Source })
    $auto = $env:PYTHON_MANAGER_AUTOMATIC_INSTALL
    try {
        $env:PYTHON_MANAGER_AUTOMATIC_INSTALL = 'false'      # a check must never download Python
        foreach ($c in $candidates) {
            if (-not (Test-Path -LiteralPath $c -PathType Leaf)) { continue }
            $full = (Get-Item -LiteralPath $c).FullName
            try { & $full -c 'import sys; sys.exit(0 if sys.version_info >= (3, 12) else 1)' *> $null } catch { continue }
            if ($LASTEXITCODE -eq 0) { return $full }
        }
    }
    finally { $env:PYTHON_MANAGER_AUTOMATIC_INSTALL = $auto }
    if ($env:QWEN4_PYTHON) { throw "QWEN4_PYTHON is not a working Python 3.12 or newer: $env:QWEN4_PYTHON" }
    throw 'Python 3.12 or newer was not found. Install it, or set QWEN4_PYTHON to the full path of python.exe.'
}

function Get-QwenPortHolder([int]$Port) {
    # The processes listening on this local TCP port; nothing when it is free. Needs no administrator rights.
    $ids = @(Get-NetTCPConnection -LocalPort $Port -State Listen -ErrorAction SilentlyContinue | ForEach-Object OwningProcess | Sort-Object -Unique)
    if ($ids) { Get-Process -Id $ids -ErrorAction SilentlyContinue }
}

function Get-QwenFreeVramMiB {
    # -1 when there is no NVIDIA tool to ask
    if (-not (Get-Command nvidia-smi -CommandType Application -ErrorAction SilentlyContinue)) { return -1 }
    $gpu = (@(nvidia-smi --query-gpu=memory.used,memory.total --format=csv,noheader,nounits)[0]) -split ','
    [int]$gpu[1] - [int]$gpu[0]
}
