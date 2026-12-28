#Requires -Version 7.0

<#
.SYNOPSIS
  Opens the local Qwen4 chat page in its own browser window whose pages cannot reach the internet.
    .\chat-qwen4.ps1            (start the server first: .\start-qwen4.ps1)
  Run it in PowerShell 7 (pwsh).

.DESCRIPTION
  The chat page shows whatever the model writes. The copy served by start-qwen4.ps1 already
  stops pictures, scripts and web requests to other hosts, but a page policy cannot stop
  everything a browser does: clicking a link opens that site, and HTML shown with "Preview code"
  can make the browser look up or connect to hosts named in it.

  This script opens the page in a separate Chrome (or Edge) window with its own profile in
  chat-profile\ next to this script, where every web request that is not for 127.0.0.1 goes to 127.0.0.1:9
  (nothing listens there), other host names are not looked up, and WebRTC may only use that
  dead proxy. The chat keeps working; what a page tries to send off the PC fails.
  Your chats are stored in that profile folder, not in your normal browser.

  Checked with Chrome 159 on 2026-12-27. Browser switches change between versions; the WebRTC
  one already did once. Close all chat windows before changing this script: a window that is
  already open keeps the settings it was started with.
#>
param(
    # port of the local server
    [ValidateRange(1024, 65535)] [int]$Port = 9931,
    # auto = Chrome if installed, else Edge
    [ValidateSet('auto', 'chrome', 'edge')] [string]$Browser = 'auto',
    # browser profile folder (default: chat-profile\ next to this script)
    [string]$ProfileDir,
    # only print the browser arguments
    [switch]$PrintArgs
)
$ErrorActionPreference = 'Stop'
if (-not $ProfileDir) { $ProfileDir = "$PSScriptRoot\chat-profile" }
if ($ProfileDir -match '["\r\n]') { throw '-ProfileDir must not contain quotes or line breaks.' }
$ProfileDir = [IO.Path]::GetFullPath($ProfileDir).TrimEnd('\')    # a trailing backslash would swallow the closing quote
$proxyFlag = '--proxy-server=http://127.0.0.1:9'
$lockdown = @(
    $proxyFlag,                                                     # every web request except 127.0.0.1 goes to a dead port
    '--proxy-bypass-list="<-loopback>;127.0.0.1"',                  # ...and only 127.0.0.1 is exempt (not localhost names, link-local, ::1)
    '--host-resolver-rules="MAP * ~NOTFOUND , EXCLUDE 127.0.0.1"',  # no DNS lookups for any name
    '--webrtc-ip-handling-policy=disable_non_proxied_udp',          # WebRTC may not send UDP directly (current switch name)
    '--force-webrtc-ip-handling-policy=disable_non_proxied_udp',    # same, older switch name
    '--disable-background-networking', '--disable-component-update', '--disable-sync', '--disable-domain-reliability',
    '--disable-client-side-phishing-detection', '--disable-extensions', '--no-pings',
    '--no-first-run', '--no-default-browser-check',
    "--user-data-dir=`"$ProfileDir`""                              # last, so a quoting problem cannot hide the flags above
)
if ($PrintArgs) { return $lockdown }

$chrome = "$env:ProgramFiles\Google\Chrome\Application\chrome.exe", "${env:ProgramFiles(x86)}\Google\Chrome\Application\chrome.exe", "$env:LOCALAPPDATA\Google\Chrome\Application\chrome.exe"
$edge = "${env:ProgramFiles(x86)}\Microsoft\Edge\Application\msedge.exe", "$env:ProgramFiles\Microsoft\Edge\Application\msedge.exe"
$candidates = switch ($Browser) { 'chrome' { $chrome } 'edge' { $edge } default { $chrome + $edge } }
$exe = $candidates | Where-Object { Test-Path -LiteralPath $_ } | Select-Object -First 1
if (-not $exe) { throw "Could not find a browser for -Browser $Browser (looked for Chrome and Edge in their usual folders)." }
if ($exe -like '*msedge.exe') { Write-Warning "Using Edge. Pages are blocked from the internet, but Edge itself was seen opening a connection to Microsoft with these settings (Chrome did not), and the WebRTC switch was only checked in Chrome." }

function Get-ProfileBrowsers {
    Get-CimInstance Win32_Process -Filter "Name='chrome.exe' OR Name='msedge.exe'" |
        Where-Object { $_.CommandLine -and $_.CommandLine -notmatch '--type=' -and $_.CommandLine.Contains($ProfileDir, [StringComparison]::OrdinalIgnoreCase) }
}
function Test-Unlocked($p) { -not $p.CommandLine.Contains($proxyFlag) -or -not $p.CommandLine.Contains(' --webrtc-ip-handling-policy=disable_non_proxied_udp') -or $p.CommandLine -notmatch '--host-resolver-rules=' -or $p.CommandLine -notmatch '--proxy-bypass-list=' }
# A browser already open on this profile keeps ITS settings and ignores ours.
$open = @(Get-ProfileBrowsers)
if ($open | Where-Object { Test-Unlocked $_ }) {
    throw "The chat profile $ProfileDir is already open in a browser that was not started with the current offline settings. Close all its windows and run this again."
}

try { $t = [Net.Sockets.TcpClient]::new(); $t.Connect('127.0.0.1', $Port); $t.Dispose() }
catch { Write-Warning "Nothing is answering on 127.0.0.1:$Port yet. Start the model with start-qwen4.ps1; the window will show an error until it is up." }

Start-Process -FilePath $exe -ArgumentList ($lockdown + "--app=http://127.0.0.1:$Port/")

# Confirm the window really got the lockdown settings.
$ok = $false
foreach ($try in 1..20) { Start-Sleep -Milliseconds 250; $now = @(Get-ProfileBrowsers); if ($now) { $ok = -not ($now | Where-Object { Test-Unlocked $_ }); break } }
if (-not $now) { Write-Warning "Could not find the browser process to confirm its settings. If no window opened, check that $exe starts normally." }
elseif (-not $ok) { throw "The browser started WITHOUT the offline settings. Close that window and do not use it; report the -ProfileDir value you used." }
else { Write-Host "Opened the chat window for port $Port in a browser window whose pages cannot reach the internet ($([IO.Path]::GetFileNameWithoutExtension($exe)), profile $ProfileDir)." }
