#Requires -Version 7.3
# Checks that need no model and no GPU:  pwsh -NoProfile -File tests\Test-Launchers.ps1
$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
$script:bad = 0
function Check($name, $ok, $detail) { if ($ok) { Write-Host "PASS  $name" } else { Write-Host "FAIL  $name  $detail" -ForegroundColor Red; $script:bad++ } }

foreach ($f in Get-ChildItem $root -Recurse -Filter *.ps1) {
    $errors = $null
    [void][System.Management.Automation.Language.Parser]::ParseFile($f.FullName, [ref]$null, [ref]$errors)
    Check "parses: $($f.Name)" (-not $errors) ($errors | Select-Object -First 1)
}

. "$root\tools\offline-common.ps1"
Check 'tuning flag accepted' ((Get-OfflineFlagKind '--temp').Kind -eq 'number')
Check 'underscore spelling is the same flag' ((Get-OfflineFlagKind '--top_k').Kind -eq 'number')
foreach ($flag in '--tools', '--mcp-servers-config', '-hf', '--model-url', '--rpc') { Check "not allowed through -Extra: $flag" (-not (Get-OfflineFlagKind $flag).Kind) }
Check '--host is for the launcher only' ((Get-OfflineFlagKind '--host').Kind -eq 'launcher-value')
Check 'number check' ($null -eq (Test-OfflineValue 'number' '0.7') -and (Test-OfflineValue 'number' '1; calc'))
Check 'word check refuses paths' ([bool](Test-OfflineValue 'word' 'C:\x'))
Check 'json check refuses links' ([bool](Test-OfflineValue 'json' '{"a":"http://x"}'))

# A stand-in server and model, so the launcher checks can run without the real ones.
$tmp = Join-Path ([IO.Path]::GetTempPath()) "qwen4-test-$PID"
$null = New-Item -ItemType Directory -Force "$tmp\b1"
Set-Content "$tmp\b1\llama-server.exe" 'stand-in'; Set-Content "$tmp\test-IQ4_XS.gguf" 'stand-in'
$oldServer, $oldModel = $env:QWEN4_LLAMA_SERVER, $env:QWEN4_MODEL      # put back afterwards
$env:QWEN4_LLAMA_SERVER = "$tmp\b1\llama-server.exe"; $env:QWEN4_MODEL = "$tmp\test-IQ4_XS.gguf"
# Made-up secret names for the checks below; whatever they held before is put back.
$secrets = 'QWEN4_TEST_API_KEYS', 'QWEN4_TEST_AccountKey', 'SSHPASS', 'HF_QWEN4_TEST_TOKEN'
$before = @{}
try {
    $ws = "$tmp\work space"
    foreach ($n in @('QWEN4_TEST_API_KEY') + $secrets) { $before[$n] = [Environment]::GetEnvironmentVariable($n); Set-Item "Env:$n" 'x' }
    $out = & "$root\start-qwen4-tools.ps1" -DryRun -NoWeb -Workspace $ws *>&1 | Out-String
    Check 'tools dry run passes' ($out -match 'Dry run: launcher checks passed') $out
    Check 'tools server is bound to this PC only' ($out -match '--host 127\.0\.0\.1' -and $out -match '--port 9932') $out
    Check 'secret-looking variables are hidden from the tools' ($out -match 'QWEN4_TEST_API_KEY') $out
    foreach ($n in $secrets[0..2]) { Check "hidden from the tools: $n" ($out -match "Hidden from the tools.*\b$n\b") $out }
    Check 'a name llama.cpp reads is not said to be passed on by -KeepSecrets' ($out -notmatch 'HF_QWEN4_TEST_TOKEN') $out
    $why = try { & "$root\start-qwen4-tools.ps1" -DryRun -NoWeb -Port 9931 *>&1 | Out-Null; 'accepted' } catch { $_.Exception.Message }
    Check 'the offline port is refused' ($why -match '9931') $why

    # A temporary listener stands in for another server that already has the port.
    $listener = [Net.Sockets.TcpListener]::new([Net.IPAddress]::Loopback, 0); $listener.Start()
    try {
        foreach ($launcher in 'start-qwen4-tools.ps1', 'start-qwen4.ps1') {
            $options = if ($launcher -eq 'start-qwen4-tools.ps1') { @{ NoWeb = $true; Workspace = $ws } } else { @{} }
            $why = try { & "$root\$launcher" -Port $listener.LocalEndpoint.Port @options *>&1 | Out-Null; 'started' } catch { $_.Exception.Message }
            Check "no start on a port that is taken: $launcher" ($why -match 'already in use') $why
        }
    }
    finally { $listener.Stop() }
}
finally {
    # PowerShell 7.5 and newer would set an empty variable for $null, so one that did not exist is removed.
    foreach ($n in @($before.Keys)) { if ($null -eq $before[$n]) { Remove-Item "Env:$n" -ErrorAction SilentlyContinue } else { Set-Item "Env:$n" $before[$n] } }
    $env:QWEN4_LLAMA_SERVER = $oldServer; $env:QWEN4_MODEL = $oldModel
    Remove-Item -Recurse -Force $tmp -ErrorAction SilentlyContinue
}
if ($script:bad) { Write-Host "`n$($script:bad) check(s) failed." -ForegroundColor Red; exit 1 }
Write-Host "`nAll checks passed."
