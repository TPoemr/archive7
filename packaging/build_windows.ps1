param(
  [ValidateSet('Release')]
  [string]$Configuration = 'Release',
  [bool]$RequireTools = $true,
  [string]$OutputDirectory = 'dist/windows',
  [string]$ManifestUrl = $env:A7_MANIFEST_URL,
  [string]$PresetMarketUrl = $env:A7_PRESET_MARKET_URL,
  [string]$ReleaseKeyId = $env:A7_RELEASE_KEY_ID,
  [string]$ReleasePublicKeyHex = $env:A7_RELEASE_PUBLIC_KEY_HEX,
  [switch]$RequireProductionConfig,
  [string]$CertificatePath = $env:A7_CERTIFICATE_PATH,
  [string]$CertificatePassword = $env:A7_CERTIFICATE_PASSWORD,
  [string]$TimestampUrl = $env:A7_TIMESTAMP_URL,
  [string]$SignToolPath = $env:A7_SIGNTOOL_PATH,
  [switch]$RequireSigning,
  [switch]$BuildInstaller
)

$ErrorActionPreference = 'Stop'

function Test-HttpsEndpoint([string]$Value) {
  $uri = $null
  return [Uri]::TryCreate($Value, [UriKind]::Absolute, [ref]$uri) -and
    $uri.Scheme -eq 'https' -and
    -not [string]::IsNullOrWhiteSpace($uri.Host) -and
    $uri.Host -notin @('127.0.0.1', 'localhost', '::1')
}

if ($RequireProductionConfig) {
  if (-not (Test-HttpsEndpoint $ManifestUrl) -or
      -not (Test-HttpsEndpoint $PresetMarketUrl) -or
      [string]::IsNullOrWhiteSpace($ReleaseKeyId) -or
      $ReleasePublicKeyHex -notmatch '^[0-9a-fA-F]{64}$') {
    throw 'Production release requires HTTPS manifest/market URLs, a key ID, and a 64-hex Ed25519 public key.'
  }
}

if ($CertificatePath) {
  if (-not (Test-Path -LiteralPath $CertificatePath)) {
    throw "Signing certificate not found: $CertificatePath"
  }
  if (-not $SignToolPath) {
    $SignToolPath = Get-ChildItem "$env:ProgramFiles(x86)\Windows Kits\10\bin\*\x64\signtool.exe" |
      Sort-Object FullName -Descending |
      Select-Object -First 1 -ExpandProperty FullName
  }
  if (-not $SignToolPath -or -not (Test-Path -LiteralPath $SignToolPath)) {
    throw 'signtool.exe was not found. Set A7_SIGNTOOL_PATH or install the Windows SDK.'
  }
}
elseif ($RequireSigning) {
  throw 'Authenticode signing is required but no certificate was configured.'
}

$OriginalRoot = Split-Path -Parent $PSScriptRoot
$Root = $OriginalRoot
$SubstDrive = $null
if ($Root -match '[^\x00-\x7F]') {
  $usedDrives = @((Get-PSDrive -PSProvider FileSystem).Name)
  foreach ($letter in 'ZYXWVUTSRQPONMLKJIHGFEDCBA'.ToCharArray()) {
    if ($usedDrives -notcontains [string]$letter) {
      $SubstDrive = "$letter`:"
      break
    }
  }
  if (-not $SubstDrive) { throw 'No free drive letter is available for the build path.' }
  $parent = Split-Path -Parent $OriginalRoot
  $leaf = Split-Path -Leaf $OriginalRoot
  & subst.exe $SubstDrive $parent
  if ($LASTEXITCODE -ne 0) { throw 'Failed to map an ASCII build path.' }
  $Root = Join-Path $SubstDrive $Leaf
}
$Packaging = Join-Path $Root 'packaging'
Push-Location $Root
try {
  flutter pub get --enforce-lockfile
  $ToolSource = Join-Path $Root '.cache/windows-tools/root'
  if ($RequireTools) {
    python (Join-Path $Packaging 'fetch_windows_tools.py')
    if ($LASTEXITCODE -ne 0) { throw 'Failed to assemble pinned Windows tools.' }
    python (Join-Path $Packaging 'fetch_windows_tools.py') --check
    if ($LASTEXITCODE -ne 0) { throw 'Windows tool verification failed.' }
  }

  $BuildArguments = @('build', 'windows', '--release')
  if ($ManifestUrl) { $BuildArguments += "--dart-define=A7_MANIFEST_URL=$ManifestUrl" }
  if ($PresetMarketUrl) { $BuildArguments += "--dart-define=A7_PRESET_MARKET_URL=$PresetMarketUrl" }
  if ($ReleaseKeyId) { $BuildArguments += "--dart-define=A7_RELEASE_KEY_ID=$ReleaseKeyId" }
  if ($ReleasePublicKeyHex) { $BuildArguments += "--dart-define=A7_RELEASE_PUBLIC_KEY_HEX=$ReleasePublicKeyHex" }
  & flutter @BuildArguments

  $Bundle = Join-Path $Root 'build/windows/x64/runner/Release'
  if (-not (Test-Path (Join-Path $Bundle 'archive7.exe'))) {
    throw 'Flutter Windows bundle was not produced.'
  }

  $Resources = Join-Path $Bundle 'resources'
  $Tools = Join-Path $Resources 'tools'
  if (Test-Path $Tools) { Remove-Item -LiteralPath $Tools -Recurse -Force }
  New-Item -ItemType Directory -Path $Tools -Force | Out-Null
  Copy-Item (Join-Path $Root 'linux/resources/archive7.png') (Join-Path $Resources 'archive7.png') -Force
  if (Test-Path $ToolSource) {
    Copy-Item -Path (Join-Path $ToolSource '*') -Destination $Tools -Recurse -Force
  }

  if ($CertificatePath) {
    $SignArguments = @('sign', '/fd', 'sha256', '/f', $CertificatePath)
    if ($CertificatePassword) { $SignArguments += @('/p', $CertificatePassword) }
    if ($TimestampUrl) { $SignArguments += @('/tr', $TimestampUrl, '/td', 'sha256') }
    $Binaries = Get-ChildItem -LiteralPath $Bundle -Recurse -File |
      Where-Object { $_.Extension -in @('.exe', '.dll') }
    foreach ($Binary in $Binaries) {
      & $SignToolPath @SignArguments $Binary.FullName
      if ($LASTEXITCODE -ne 0) { throw "Failed to sign $($Binary.FullName)" }
    }
  }

  $VersionLine = Select-String -Path (Join-Path $Root 'pubspec.yaml') -Pattern '^version:\s*([^+]+)' |
    Select-Object -First 1
  if (-not $VersionLine) { throw 'pubspec.yaml version is missing.' }
  $Version = $VersionLine.Matches[0].Groups[1].Value.Trim()
  $Output = Join-Path $Root $OutputDirectory
  New-Item -ItemType Directory -Path $Output -Force | Out-Null
  $Archive = Join-Path $Output "archive7-$Version-windows-x64.zip"
  if (Test-Path $Archive) { Remove-Item -LiteralPath $Archive -Force }
  $Tar = Join-Path $env:SystemRoot 'System32\tar.exe'
  & $Tar -a -cf $Archive -C $Bundle .
  if ($LASTEXITCODE -ne 0) { throw 'Failed to create Windows ZIP.' }
  $Hash = (Get-FileHash -LiteralPath $Archive -Algorithm SHA256).Hash.ToLowerInvariant()
  [System.IO.File]::WriteAllText(
    "$Archive.sha256",
    "$Hash  $(Split-Path $Archive -Leaf)`n",
    [System.Text.Encoding]::ASCII
  )
  Write-Host "Created: $Archive"
  Write-Host "SHA-256: $Hash"

  if ($BuildInstaller) {
    $Iscc = $env:A7_ISCC_PATH
    if (-not $Iscc) {
      $Iscc = Get-Command ISCC.exe -ErrorAction SilentlyContinue | Select-Object -ExpandProperty Source
    }
    if (-not $Iscc) {
      foreach ($Candidate in @(
        "$env:ProgramFiles(x86)\Inno Setup 7\ISCC.exe",
        "$env:ProgramFiles(x86)\Inno Setup 6\ISCC.exe"
      )) {
        if (Test-Path -LiteralPath $Candidate) { $Iscc = $Candidate; break }
      }
    }
    if (-not $Iscc) { throw 'Inno Setup compiler was not found. Set A7_ISCC_PATH.' }

    if ($CertificatePath) {
      $Command = '"' + $SignToolPath + '" sign /fd sha256 /f "' + $CertificatePath + '"'
      if ($CertificatePassword) { $Command += ' /p "' + $CertificatePassword + '"' }
      if ($TimestampUrl) { $Command += ' /tr "' + $TimestampUrl + '" /td sha256' }
      $env:A7_SIGNTOOL_COMMAND = $Command
    }
    else {
      Remove-Item Env:A7_SIGNTOOL_COMMAND -ErrorAction SilentlyContinue
    }

    & $Iscc (Join-Path $Packaging 'archive7.iss')
    if ($LASTEXITCODE -ne 0) { throw 'Failed to compile the Windows installer.' }
    $Setup = Join-Path $Output "archive7-$Version-windows-x64-setup.exe"
    $SetupHash = (Get-FileHash -LiteralPath $Setup -Algorithm SHA256).Hash.ToLowerInvariant()
    [System.IO.File]::WriteAllText(
      "$Setup.sha256",
      "$SetupHash  $(Split-Path $Setup -Leaf)`n",
      [System.Text.Encoding]::ASCII
    )
    Write-Host "Created: $Setup"
    Write-Host "SHA-256: $SetupHash"
  }
}
finally {
  Pop-Location
  if ($SubstDrive) { & subst.exe $SubstDrive /D }
}
