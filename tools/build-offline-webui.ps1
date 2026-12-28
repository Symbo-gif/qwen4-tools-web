#Requires -Version 7.0

<#
.SYNOPSIS
  Makes the protected copy of llama-server's built-in chat page ("Llama Chat") in webui\<build>.

.DESCRIPTION
  The built-in page has no Content-Security-Policy, so a picture link in a model reply (or a HEIC
  photo, the Hugging Face / MCP features) makes the browser contact other hosts. llama-server has
  no option to add that header, but it can serve the page from a folder (--path). This script
  copies every file of the page from a server that is running with -BuiltInUi and changes the copy:
    - index.html gets a policy that allows scripts, pictures, fonts, frames and web connections
      from this PC only, refuses to run inside another site's frame, and drops ?q= / ?load= links
      (they would let another site make the page send a prompt)
    - "Preview code" shows model-written HTML without running its scripts (unless -PreviewScripts)
    - the caching service worker is replaced by one that clears old cached copies, so a browser
      cannot keep showing the unprotected page
  start-qwen4.ps1 serves the copy only while its hash matches the one recorded here.

  After installing a different llama.cpp build:
    .\start-qwen4.ps1 -BuiltInUi      (in another window; serves the original page, do not chat in it)
    .\tools\build-offline-webui.ps1
    then stop the server and start it normally.
#>
param(
    # port of the server that is running with -BuiltInUi
    [ValidateRange(1024, 65535)] [int]$Port = 9931,
    # where to put the copy (default: webui\ in this repository)
    [string]$OutRoot,
    # keep scripts running in "Preview code" (only safe in the chat-qwen4.ps1 window)
    [switch]$PreviewScripts
)
$ErrorActionPreference = 'Stop'
. "$PSScriptRoot\paths.ps1"
. "$PSScriptRoot\offline-common.ps1"
if (-not $OutRoot) { $OutRoot = "$QwenRoot\webui" }
$base = "http://127.0.0.1:$Port"
$utf8 = [Text.UTF8Encoding]::new($false)
function Get-Bytes($rel) { (Invoke-WebRequest "$base/$rel" -NoProxy -MaximumRedirection 0 -TimeoutSec 60).RawContentStream.ToArray() }
function Get-Text($rel) { [Text.Encoding]::UTF8.GetString((Get-Bytes $rel)) }

$index = Get-Text ''
if ($index -match 'Content-Security-Policy') { throw "The server on port $Port is not serving llama.cpp's original page (it already has a policy). Start it with: .\start-qwen4.ps1 -BuiltInUi" }
$build = "$((Get-Text 'build.json' | ConvertFrom-Json).version)"
if ($build -cnotmatch '^[A-Za-z0-9][A-Za-z0-9_-]*(\.[A-Za-z0-9_-]+)*$') { throw "Unexpected build id '$build'." }
$OutRoot = [IO.Path]::GetFullPath($OutRoot).TrimEnd('\')
$out = Join-Path $OutRoot $build
if ((Split-Path ([IO.Path]::GetFullPath($out)) -Parent) -ne $OutRoot) { throw 'Refusing to write outside the output folder.' }
$folder = try { Split-Path (Split-Path (Resolve-QwenServer)) -Leaf } catch { $null }
if ($folder -and $folder -ne $build) { Write-Warning "The server reports build '$build' but llama-server.exe is in a folder called '$folder'. start-qwen4.ps1 looks for webui\<that folder name>: name the llama.cpp folder '$build'." }
$tmp = "$out.tmp"
if (Test-Path -LiteralPath $tmp) { Remove-Item -Recurse -Force -LiteralPath $tmp }
New-Item -ItemType Directory -Force $tmp | Out-Null

# Every file of the page is listed in its service worker; add the few it leaves out.
$sw = Get-Text 'service-worker.js'
$files = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
foreach ($m in [regex]::Matches($sw, 'path:`([^`]+)`')) { $null = $files.Add($m.Groups[1].Value) }
if ($files.Count -lt 50) { throw "Could not read the page's file list from service-worker.js (found $($files.Count) entries)." }
foreach ($f in 'manifest.webmanifest', '_app/version.json', 'build.json', 'config.json') { $null = $files.Add($f) }
foreach ($m in [regex]::Matches($index, '(?:src|href)\s*=\s*"\.?/?([^"#?:]+)"')) { $null = $files.Add($m.Groups[1].Value) }
foreach ($n in 'sw.js', 'service-worker.js', 'index.html') { $null = $files.Remove($n) }

$got = 0; $missing = @(); $scanned = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
$queue = [Collections.Generic.Queue[string]]::new([string[]]@($files))
while ($queue.Count) {
    $f = $queue.Dequeue()
    if ($f -cnotmatch '^[\w@+~-][\w.@+~-]*(/[\w@+~-][\w.@+~-]*)*$') { continue }       # plain relative names only: no .., no backslash, no drive
    if (-not $scanned.Add($f)) { continue }
    $dest = [IO.Path]::GetFullPath((Join-Path $tmp ($f -replace '/', '\')))
    if (-not $dest.StartsWith($tmp + '\', [StringComparison]::OrdinalIgnoreCase)) { continue }
    try { $bytes = Get-Bytes $f } catch { $missing += $f; continue }
    New-Item -ItemType Directory -Force (Split-Path $dest) | Out-Null
    [IO.File]::WriteAllBytes($dest, $bytes); $got++
    if ($f -match '\.(js|css)$') {
        # files that scripts refer to by absolute local path, e.g. /recommended-mcp/x.ico
        $text = [Text.Encoding]::UTF8.GetString($bytes)
        foreach ($m in [regex]::Matches($text, '[`"''](/(?:recommended-mcp|_app)/[\w./-]+\.\w{2,5})[`"'']')) { $queue.Enqueue($m.Groups[1].Value.TrimStart('/')) }
    }
}
if ($missing) { Remove-Item -Recurse -Force -LiteralPath $tmp; throw "Incomplete copy, nothing changed. The server did not provide: $($missing -join ', ')" }

# --- index.html: policy first in <head>, then a small guard that runs before the app ----------------------
$guard = @'
<script>
(function () {
  // Never run inside another page's frame.
  if (window.top !== window.self) { window.stop(); document.documentElement.textContent = "This chat page does not run inside another page."; throw new Error("framed"); }
  // Links such as ?q=... or #/?q=... would make the page send a prompt chosen by whoever made the link. Drop them.
  var drop = ["q", "load"], u = new URL(location.href), changed = false;
  drop.forEach(function (k) { if (u.searchParams.has(k)) { u.searchParams.delete(k); changed = true; } });
  var i = u.hash.indexOf("?");
  if (i >= 0) { var p = new URLSearchParams(u.hash.slice(i + 1)); drop.forEach(function (k) { if (p.has(k)) { p.delete(k); changed = true; } }); var s = p.toString(); u.hash = u.hash.slice(0, i) + (s ? "?" + s : ""); }
  if (changed) { history.replaceState(null, "", u); }
})();
</script>
'@
$meta = "<meta http-equiv=`"Content-Security-Policy`" content=`"$OfflineCsp`">"
$headAt = [regex]::Match($index, '<head(\s[^>]*)?>', 'IgnoreCase')
if (-not $headAt.Success) { throw 'index.html has no <head>; cannot add the policy.' }
$index = $index.Insert($headAt.Index + $headAt.Length, "`n`t`t$meta`n`t`t<!-- protected copy made by tools/build-offline-webui.ps1 from build $build -->`n$guard")
[IO.File]::WriteAllText((Join-Path $tmp 'index.html'), $index, $utf8)

# --- "Preview code": the page shows model-written HTML in a frame. Do not let that HTML run scripts. --------
$previewNote = 'left as shipped (scripts run in the preview)'
if (-not $PreviewScripts) {
    $needle = 'class="code-preview-iframe" sandbox="allow-scripts"'
    $hits = @(Get-ChildItem -LiteralPath $tmp -Recurse -Filter *.js | Where-Object { [IO.File]::ReadAllText($_.FullName).Contains($needle) })
    $count = ($hits | ForEach-Object { ([regex]::Matches([IO.File]::ReadAllText($_.FullName), [regex]::Escape($needle))).Count } | Measure-Object -Sum).Sum
    if ($count -ne 1) { Remove-Item -Recurse -Force -LiteralPath $tmp; throw "Expected the preview frame exactly once in the page's scripts, found $count. This build's page differs; nothing changed. (-PreviewScripts skips this step.)" }
    $t = [IO.File]::ReadAllText($hits[0].FullName).Replace($needle, 'class="code-preview-iframe" sandbox=""')
    [IO.File]::WriteAllText($hits[0].FullName, $t, $utf8)
    $previewNote = "scripts switched off in $($hits[0].Name)"
}

# --- Replacement service worker: keeps nothing, clears caches left by the original page, removes itself, and
#     reloads any tab the old worker was still feeding with the unprotected page. ----------------------------
$killSw = @'
// Protected copy: no caching. Clears anything the original page's service worker stored.
self.addEventListener('install', () => self.skipWaiting());
self.addEventListener('activate', (e) => e.waitUntil((async () => {
  for (const k of await caches.keys()) await caches.delete(k);
  await self.registration.unregister();
  for (const c of await self.clients.matchAll({ type: 'window' })) c.navigate(c.url);
})()));
'@
foreach ($n in 'service-worker.js', 'sw.js') { [IO.File]::WriteAllText((Join-Path $tmp $n), $killSw, $utf8) }

if (Test-Path -LiteralPath $out) { Remove-Item -Recurse -Force -LiteralPath $out }
Rename-Item -LiteralPath $tmp -NewName (Split-Path $out -Leaf)
[IO.File]::WriteAllText("$out.sha256", (Get-OfflineFileHash $out), $utf8)
"Copied $got files to $out ($([math]::Round((Get-ChildItem $out -Recurse -File | Measure-Object Length -Sum).Sum / 1MB, 1)) MB). Preview code: $previewNote."
"Now stop the server and start it normally."
