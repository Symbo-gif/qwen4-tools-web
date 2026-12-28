# Where the pieces are. For each one: the parameter, else the environment variable, else what is found
# in this folder. Dot-source it; it only defines variables and functions.
$QwenRoot = Split-Path -Parent $PSScriptRoot

function Resolve-QwenServer([string]$Path) {
    if (-not $Path) { $Path = $env:QWEN4_LLAMA_SERVER }
    if (-not $Path) {
        # newest build under llama.cpp\ (by folder name), then whatever is on PATH
        $found = Get-ChildItem -LiteralPath (Join-Path $QwenRoot 'llama.cpp') -Directory -ErrorAction SilentlyContinue |
            ForEach-Object { Join-Path $_.FullName 'llama-server.exe' } | Where-Object { Test-Path -LiteralPath $_ } | Sort-Object | Select-Object -Last 1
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
    $path = $env:QWEN4_PYTHON
    if (-not $path) {
        # skip the Microsoft Store placeholder that only opens the Store
        $path = (Get-Command python.exe -CommandType Application -ErrorAction SilentlyContinue | Where-Object Source -notlike '*\WindowsApps\*' | Select-Object -First 1).Source
    }
    if (-not $path -or -not (Test-Path -LiteralPath $path -PathType Leaf)) { throw 'Python 3.12 or newer was not found. Install it, or set QWEN4_PYTHON to python.exe.' }
    & $path -c 'import sys; sys.exit(0 if sys.version_info >= (3, 12) else 1)'
    if ($LASTEXITCODE -ne 0) { throw "Python 3.12 or newer is needed; $path is older." }
    $path
}

function Get-QwenFreeVramMiB {
    # -1 when there is no NVIDIA tool to ask
    if (-not (Get-Command nvidia-smi -CommandType Application -ErrorAction SilentlyContinue)) { return -1 }
    $gpu = (@(nvidia-smi --query-gpu=memory.used,memory.total --format=csv,noheader,nounits)[0]) -split ','
    [int]$gpu[1] - [int]$gpu[0]
}
