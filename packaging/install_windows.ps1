param(
  [Parameter(Mandatory = $true)]
  [string]$ZipPath,
  [string]$InstallDirectory = "$env:LOCALAPPDATA\Programs\ARCHIVE7"
)

$ErrorActionPreference = 'Stop'
$InstallDirectory = [System.IO.Path]::GetFullPath($InstallDirectory)
$ZipPath = (Resolve-Path -LiteralPath $ZipPath).Path
$HashPath = "$ZipPath.sha256"
if (-not (Test-Path -LiteralPath $HashPath)) {
  throw 'Missing SHA-256 sidecar. Refusing to install an unverified package.'
}
$Expected = (Get-Content -LiteralPath $HashPath -Raw).Trim().Split(' ')[0].ToLowerInvariant()
$Actual = (Get-FileHash -LiteralPath $ZipPath -Algorithm SHA256).Hash.ToLowerInvariant()
if ($Expected -ne $Actual) { throw 'Windows package SHA-256 mismatch.' }

$Entries = & tar -tf $ZipPath
if ($LASTEXITCODE -ne 0) { throw 'Unable to list Windows package entries.' }
foreach ($Entry in $Entries) {
  $Normalized = $Entry.Replace('\', '/')
  if ($Normalized.StartsWith('/') -or
      $Normalized -match '^[A-Za-z]:' -or
      ($Normalized.Split('/') -contains '..')) {
    throw "Unsafe package entry: $Entry"
  }
}

$InstallPrefix = [System.IO.Path]::GetFullPath($InstallDirectory).TrimEnd('\') + '\'
$Running = @(Get-CimInstance Win32_Process | Where-Object {
  $_.Name -eq 'archive7.exe' -and
  $_.ExecutablePath -and
  $_.ExecutablePath.StartsWith($InstallPrefix, [System.StringComparison]::OrdinalIgnoreCase)
})
foreach ($Item in $Running) {
  Stop-Process -Id $Item.ProcessId -Force -ErrorAction SilentlyContinue
  Wait-Process -Id $Item.ProcessId -Timeout 10 -ErrorAction SilentlyContinue
  if (Get-Process -Id $Item.ProcessId -ErrorAction SilentlyContinue) {
    throw "ARCHIVE 7 process did not exit: $($Item.ProcessId)"
  }
}

function Stop-OwnedSidecars {
  $ToolsBin = [System.IO.Path]::GetFullPath((Join-Path $InstallDirectory 'resources/tools/bin')).TrimEnd('\') + '\'
  $Owned = @(Get-CimInstance Win32_Process | Where-Object {
    $_.ExecutablePath -and
    $_.ExecutablePath.StartsWith($ToolsBin, [System.StringComparison]::OrdinalIgnoreCase)
  })
  foreach ($Item in $Owned) {
    Stop-Process -Id $Item.ProcessId -Force -ErrorAction SilentlyContinue
    Wait-Process -Id $Item.ProcessId -Timeout 10 -ErrorAction SilentlyContinue
    if (Get-Process -Id $Item.ProcessId -ErrorAction SilentlyContinue) {
      throw "Owned sidecar did not exit: $($Item.ProcessId)"
    }
  }
}

function Test-InstalledBundle {
  return (Test-Path -LiteralPath (Join-Path $InstallDirectory 'archive7.exe') -PathType Leaf) -and
    (Test-Path -LiteralPath (Join-Path $InstallDirectory 'data/flutter_assets/AssetManifest.bin') -PathType Leaf)
}

$Stage = "$InstallDirectory.a7-stage-$(Get-Random)"
$Backup = "$InstallDirectory.a7-backup-$(Get-Random)"
$BackupCreated = $false
$InstallSucceeded = $false
New-Item -ItemType Directory -Path (Split-Path -Parent $InstallDirectory) -Force | Out-Null
New-Item -ItemType Directory -Path $Stage -Force | Out-Null
try {
  & tar -xf $ZipPath -C $Stage
  if ($LASTEXITCODE -ne 0) { throw 'Package extraction failed.' }
  if (-not (Test-Path -LiteralPath (Join-Path $Stage 'archive7.exe') -PathType Leaf) -or
      -not (Test-Path -LiteralPath (Join-Path $Stage 'data/flutter_assets/AssetManifest.bin') -PathType Leaf)) {
    throw 'Package does not contain a complete ARCHIVE 7 Windows bundle.'
  }
  if (Test-Path -LiteralPath $InstallDirectory) {
    Stop-OwnedSidecars
    Move-Item -LiteralPath $InstallDirectory -Destination $Backup
    $BackupCreated = $true
  }
  try {
    Move-Item -LiteralPath $Stage -Destination $InstallDirectory
    if (-not (Test-InstalledBundle)) {
      throw 'Installed bundle validation failed.'
    }

    $ShortcutDirectory = Join-Path $env:APPDATA 'Microsoft/Windows/Start Menu/Programs'
    New-Item -ItemType Directory -Path $ShortcutDirectory -Force | Out-Null
    $Shortcut = Join-Path $ShortcutDirectory 'ARCHIVE 7.lnk'
    $Shell = New-Object -ComObject WScript.Shell
    $Link = $Shell.CreateShortcut($Shortcut)
    $Link.TargetPath = Join-Path $InstallDirectory 'archive7.exe'
    $Link.WorkingDirectory = $InstallDirectory
    $Link.IconLocation = Join-Path $InstallDirectory 'archive7.exe,0'
    $Link.Description = 'ARCHIVE 7 跨平台归档工作台'
    $Link.Save()
    $InstallSucceeded = $true
  }
  catch {
    if ($BackupCreated) {
      try {
        if (Test-Path -LiteralPath $InstallDirectory) {
          $FailedDir = "$InstallDirectory.a7-failed-$(Get-Random)"
          Move-Item -LiteralPath $InstallDirectory -Destination $FailedDir
          Write-Warning "Partial install preserved at: $FailedDir"
        }
        if (-not (Test-Path -LiteralPath $InstallDirectory)) {
          Move-Item -LiteralPath $Backup -Destination $InstallDirectory
        }
        if (-not (Test-InstalledBundle)) {
          throw 'Restored backup validation failed.'
        }
      }
      catch {
        Write-Warning "Automatic rollback failed; previous version backup preserved at: $Backup"
      }
    }
    throw
  }
  Write-Host "Installed: $InstallDirectory"
  Write-Host "Start Menu shortcut: $Shortcut"
  if (Test-Path $Backup) { Write-Host "Previous version backup: $Backup" }
}
finally {
  if (-not $InstallSucceeded -and (Test-Path -LiteralPath $Stage)) {
    Remove-Item -LiteralPath $Stage -Recurse -Force -ErrorAction SilentlyContinue
  }
}
