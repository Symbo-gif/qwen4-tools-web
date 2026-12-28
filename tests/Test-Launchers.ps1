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
$env:QWEN4_LLAMA_SERVER = "$tmp\b1\llama-server.exe"; $env:QWEN4_MODEL = "$tmp\test-IQ4_XS.gguf"
try {
    $ws = "$tmp\work space"
    $env:QWEN4_TEST_API_KEY = 'x'
    $out = & "$root\start-qwen4-tools.ps1" -DryRun -NoWeb -Workspace $ws *>&1 | Out-String
    Check 'tools dry run passes' ($out -match 'Dry run: launcher checks passed') $out
    Check 'tools server is bound to this PC only' ($out -match '--host 127\.0\.0\.1' -and $out -match '--port 9932') $out
    Check 'secret-looking variables are hidden from the tools' ($out -match 'QWEN4_TEST_API_KEY') $out
    Remove-Item Env:QWEN4_TEST_API_KEY
    $why = try { & "$root\start-qwen4-tools.ps1" -DryRun -NoWeb -Port 9931 *>&1 | Out-Null; 'accepted' } catch { $_.Exception.Message }
    Check 'the offline port is refused' ($why -match '9931') $why
}
finally {
    Remove-Item Env:QWEN4_LLAMA_SERVER, Env:QWEN4_MODEL -ErrorAction SilentlyContinue
    Remove-Item -Recurse -Force $tmp -ErrorAction SilentlyContinue
}
if ($script:bad) { Write-Host "`n$($script:bad) check(s) failed." -ForegroundColor Red; exit 1 }
Write-Host "`nAll checks passed."
