#Requires -Version 7.3

<#
.SYNOPSIS
  Puts a shortcut for this project on your desktop. Run it again after moving the folder.
    .\install-shortcut.ps1              # create or update
    .\install-shortcut.ps1 -Remove
#>
param([switch]$Remove, [string]$Folder = [Environment]::GetFolderPath('Desktop'))
$ErrorActionPreference = 'Stop'
$link = Join-Path $Folder 'Qwen4 Tools + Web.lnk'
if ($Remove) { Remove-Item -LiteralPath $link -ErrorAction SilentlyContinue; Write-Host "Removed $link"; return }
$s = (New-Object -ComObject WScript.Shell).CreateShortcut($link)
$s.TargetPath = (Get-Process -Id $PID).Path
$s.Arguments = "-NoLogo -NoProfile -File `"$PSScriptRoot\qwen4-shortcut.ps1`""
$s.WorkingDirectory = $PSScriptRoot
$s.IconLocation = "$PSScriptRoot\assets\icon.ico,0"
$s.Save()
Write-Host "Created $link"
