#Requires -Version 7.3

<#
.SYNOPSIS
  What the desktop shortcuts run. Starts the model in one mode and opens its chat window.
    -Mode Tools     start-qwen4-tools.ps1  port 9932, coding tools + web access
    -Mode Offline   start-qwen4.ps1        port 9931, nothing leaves this PC
  This window is the server: closing it (or Ctrl+C) stops the model.
#>
param(
    [ValidateSet('Offline', 'Tools')] [string]$Mode = 'Tools',
    # start the server only
    [switch]$NoChatWindow,
    # ask nothing and do not wait for Enter at the end (for scripted use)
    [switch]$NoPause
)
$ErrorActionPreference = 'Stop'
$port = if ($Mode -eq 'Offline') { 9931 } else { 9932 }
$name = if ($Mode -eq 'Offline') { 'Qwen4 - OFFLINE' } else { 'Qwen4 - TOOLS + WEB' }
. "$PSScriptRoot\tools\paths.ps1"
$null = New-Item -ItemType Directory -Force "$PSScriptRoot\logs"
$chatLog = "$PSScriptRoot\logs\chat-window.log"
$chatScript = "$PSScriptRoot\chat-qwen4.ps1"
$job = $null; $pause = -not $NoPause
try {
    $Host.UI.RawUI.WindowTitle = $name
    Write-Host "== $name ==" -ForegroundColor Cyan
    if ($Mode -eq 'Offline') { Write-Host 'The model runs with no tools and no internet access.' }
    else { Write-Host 'The model can run commands, change files and read the web. The chat page asks before a tool runs, unless you allowed it.' -ForegroundColor Yellow }

    # Only this setup's servers are ours to stop: the one that would be started, and any build under llama.cpp\
    # here. Another program's llama-server is named and left alone.
    $exe = Resolve-QwenServer
    $isMine = { $_.Path -and ($_.Path -eq $exe -or $_.Path.StartsWith("$QwenRoot\llama.cpp\", [StringComparison]::OrdinalIgnoreCase)) }
    $all = @(Get-Process llama-server -ErrorAction SilentlyContinue)
    $mine = @($all | Where-Object $isMine)
    $mineIds = @($mine | ForEach-Object Id)                      # $mine.Id fails under Set-StrictMode when $mine is empty
    $unknown = @($all | Where-Object { -not $_.Path })           # started as administrator or by another account: cannot be identified from here
    $others = @($all | Where-Object { $_.Path -and $_.Id -notin $mineIds })
    if ($unknown) {
        Write-Host "A llama-server started as administrator or by another account is running (pid $($unknown.Id -join ', ')). It may be this setup's model, and two do not fit in memory. Close it in the window that started it first." -ForegroundColor Yellow
        if ($NoPause -or "$(Read-Host 'Start anyway? [y/N]')" -notmatch '^\s*y') { $pause = $false; return }
    }
    if ($others) { Write-Warning "Another program's llama-server is also running ($(($others | ForEach-Object { if ($_.Path) { $_.Path } else { "pid $($_.Id)" } } | Sort-Object -Unique) -join ', ')). It is left alone; if memory runs short, close that program." }
    # Anything else listening on this mode's port would answer the chat window in place of this model.
    $holders = @(Get-QwenPortHolder $port | Where-Object { $_.Id -notin $mineIds })
    if ($holders) { throw "Port $port is already in use by $(($holders | ForEach-Object { "$($_.ProcessName) (pid $($_.Id))" }) -join ', '). Close that program, then start this again." }
    $ports = @($mine | ForEach-Object { Get-NetTCPConnection -OwningProcess $_.Id -State Listen -ErrorAction SilentlyContinue | ForEach-Object LocalPort } | Sort-Object -Unique)
    # A server on the other mode's port is probably a second model, for example from another copy of these scripts.
    $otherPorts = @($others | ForEach-Object { Get-NetTCPConnection -OwningProcess $_.Id -State Listen -ErrorAction SilentlyContinue | ForEach-Object LocalPort })
    if ($ports -notcontains $port -and ($otherPorts -contains 9931 -or $otherPorts -contains 9932) -and -not $NoPause) {
        if ("$(Read-Host 'Another model server seems to be running. Start anyway? [y/N]')" -notmatch '^\s*y') { $pause = $false; return }
    }
    if ($mine) {
        if ($ports -contains $port) {
            Write-Host "Already running on port $port. Opening the chat window."
            $parents = @($mine | ForEach-Object { (Get-CimInstance Win32_Process -Filter "ProcessId=$($_.Id)").ParentProcessId })
            $shared = [bool]($parents | ForEach-Object { Get-CimInstance Win32_Process -Filter "ProcessId=$_" } | Where-Object CommandLine -like '*claude-qwen\worker-window.ps1*')   # the parent may have exited
            if ($shared) { Write-Host 'This model belongs to a claude-qwen4 session: it stops when Claude is closed, and answers wait while it works on an order.' -ForegroundColor Yellow }
            if (-not $NoChatWindow) { & $chatScript -Port $port }
            $pause = $false; Start-Sleep -Seconds $(if ($shared) { 12 } else { 3 }); return
        }
        $what = if ($ports -contains 9931) { 'The OFFLINE model' } elseif ($ports -contains 9932) { 'The TOOLS + WEB model' } elseif ($ports) { "This setup's model (port $($ports -join ', '))" } else { 'The model (still loading)' }
        Write-Host "$what is running. Only one fits in this PC's memory." -ForegroundColor Yellow
        if (-not $NoPause -and ($null -eq ($answer = Read-Host "Stop it and start $name instead? [Y/n]") -or $answer -match '^\s*n')) { $pause = $false; return }
        $mine | Stop-Process -Force
        foreach ($i in 1..40) { if (-not (Get-Process llama-server -ErrorAction SilentlyContinue | Where-Object $isMine)) { break }; Start-Sleep -Milliseconds 250 }
        Start-Sleep -Seconds 2      # let Windows hand the memory back
    }

    if (-not $NoChatWindow) {
        Write-Host 'The chat window opens as soon as the model has loaded (usually under 20 seconds).'
        $job = Start-ThreadJob -StreamingHost $Host -ArgumentList $port, $chatLog, $chatScript -ScriptBlock {
            param($port, $log, $chatScript)
            $up = $false
            foreach ($i in 1..600) {
                try { if ((Invoke-RestMethod "http://127.0.0.1:$port/health" -NoProxy -MaximumRedirection 0 -TimeoutSec 2).status -eq 'ok') { $up = $true; break } } catch { }
                Start-Sleep -Milliseconds 500
            }
            if (-not $up) { $m = "The model did not answer on port $port within 5 minutes, so no chat window was opened." }
            else {
                try {
                    $out = @(& $chatScript -Port $port *>&1)
                    $out | ForEach-Object { "$_" } >> $log
                    $warn = @($out | Where-Object { $_ -is [System.Management.Automation.WarningRecord] })
                    $warn | ForEach-Object { Write-Host "Chat window: $($_.Message)" -ForegroundColor Yellow }
                    $m = $null; if (-not $warn) { Write-Host 'Chat window opened.' -ForegroundColor Green }
                }
                catch { $m = "Could not open the chat window: $($_.Exception.Message) You can still open http://127.0.0.1:$port in a browser yourself." }
            }
            if ($m) { Write-Host $m -ForegroundColor Red; "$(Get-Date -Format s) $m" >> $log }
        }
    }
    if ($Mode -eq 'Offline') { & "$PSScriptRoot\start-qwen4.ps1" } else { & "$PSScriptRoot\start-qwen4-tools.ps1" }
    Write-Host "`nThe model has stopped." -ForegroundColor Cyan
}
catch { Write-Host "`nCould not start: $($_.Exception.Message)" -ForegroundColor Red }
finally {
    if ($job) { $job | Stop-Job -ErrorAction SilentlyContinue; $job | Remove-Job -Force -ErrorAction SilentlyContinue }
    if ($pause) { $null = Read-Host 'Press Enter to close this window' }
}
