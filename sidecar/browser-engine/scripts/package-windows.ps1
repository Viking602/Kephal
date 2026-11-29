# Builds and packages the 100% Pure-Go (CGO_ENABLED=0, ZERO Rust, ZERO C compiler)
# Vortex Browser Engine with Spotify CEF 158.0.6 for Windows.
#
# Usage:
#   pwsh sidecar/browser-engine/scripts/package-windows.ps1 [-Arch amd64|arm64] [-Out <dir>]
param(
  [ValidateSet('amd64', 'arm64')][string]$Arch = 'amd64',
  [string]$Out
)
$ErrorActionPreference = 'Stop'
$Engine = Split-Path -Parent $PSScriptRoot
$Repo = Split-Path -Parent (Split-Path -Parent $Engine)
if (-not $Out) { $Out = Join-Path $Engine 'dist' }
New-Item -ItemType Directory -Force $Out | Out-Null

$CefVersion = '158.0.6+g23f1736+chromium-158.0.8127.89'
$ChromiumBuild = '158.0.8127.89'
$Targets = @{
  amd64 = @{ Platform = 'windows64'; Dir = 'cef_windows_x86_64'; Sha1 = '2abb78fcd3b07ea0fb2014e3867a0902f19f1731' }
  arm64 = @{ Platform = 'windowsarm64'; Dir = 'cef_windows_aarch64'; Sha1 = '59bd106c079ab46137d9e7b2ae0fe25181044e49' }
}
$T = $Targets[$Arch]

$proto = Get-Content -Raw (Join-Path $Repo 'internal\browser\protocol.go')
$Revision = [regex]::Match($proto, 'const EngineRevision = (\d+)').Groups[1].Value
if (-not $Revision) { throw 'EngineRevision not found in internal/browser/protocol.go' }
$Version = "$ChromiumBuild.$Revision"

$stage = Join-Path $Out "stage-cef-$Arch"
$bundle = Join-Path $stage 'Vortex Browser Engine'
Remove-Item -Recurse -Force $stage -ErrorAction SilentlyContinue
New-Item -ItemType Directory -Force $bundle | Out-Null

Push-Location $Engine
try {
  $env:GOOS = 'windows'
  $env:GOARCH = $Arch
  $env:CGO_ENABLED = '0'

  # Fetch & SHA-1 verify Spotify minimal CEF 158.0.6 distribution
  $cefCache = Join-Path $Engine '.cef-cache'
  $cefDir = Join-Path $cefCache "$ChromiumBuild\$($T.Dir)"
  $archiveName = "cef_binary_${CefVersion}_$($T.Platform)_minimal.tar.bz2"
  if (-not (Test-Path (Join-Path $cefDir 'libcef.dll'))) {
    New-Item -ItemType Directory -Force $cefCache | Out-Null
    $download = Join-Path $cefCache $archiveName
    if (-not (Test-Path $download)) {
      Write-Host "Downloading $archiveName"
      curl.exe -fL --retry 3 -o "$download.part" ('https://cef-builds.spotifycdn.com/' + [uri]::EscapeDataString($archiveName))
      if ($LASTEXITCODE -ne 0) { throw "Failed to download $archiveName" }
      Move-Item -Force "$download.part" $download
    }
    $sha1 = (Get-FileHash -Algorithm SHA1 $download).Hash.ToLower()
    if ($sha1 -ne $T.Sha1) {
      Remove-Item -Force $download
      throw "$archiveName SHA-1 mismatch: got $sha1, expected $($T.Sha1)"
    }
    $unpack = Join-Path $cefCache "unpack-$PID"
    New-Item -ItemType Directory -Force $unpack | Out-Null
    & "$env:SystemRoot\System32\tar.exe" -xf $download -C $unpack
    if ($LASTEXITCODE -ne 0) { throw "Failed to unpack $archiveName" }
    $root = Join-Path $unpack ($archiveName -replace '\.tar\.bz2$', '')
    Remove-Item -Recurse -Force $cefDir -ErrorAction SilentlyContinue
    New-Item -ItemType Directory -Force (Split-Path $cefDir) | Out-Null
    Move-Item (Join-Path $root 'Release') $cefDir
    Get-ChildItem (Join-Path $root 'Resources') | Move-Item -Destination $cefDir
    foreach ($name in 'CREDITS.html', 'LICENSE.txt') {
      if (Test-Path (Join-Path $root $name)) { Move-Item (Join-Path $root $name) $cefDir }
    }
    Remove-Item -Recurse -Force $unpack
  }

  Write-Host "Building 100% Pure-Go CEF 158 vortex-browser-engine ($Version, windows/$Arch, CGO_ENABLED=0)..."
  go build -trimpath -ldflags '-s -w -H=windowsgui' -o (Join-Path $bundle 'vortex-browser-engine.exe') ./cmd/vortex-browser-engine
  if ($LASTEXITCODE -ne 0) { throw 'go build failed' }

  New-Item -ItemType Directory -Force (Join-Path $bundle 'locales') | Out-Null
  $cefFiles = @('libcef.dll', 'chrome_elf.dll', 'd3dcompiler_47.dll', 'dxcompiler.dll', 'vk_swiftshader.dll', 'vk_swiftshader_icd.json', 'vulkan-1.dll', 'v8_context_snapshot.bin', 'icudtl.dat', 'resources.pak', 'chrome_100_percent.pak', 'chrome_200_percent.pak', 'CREDITS.html', 'LICENSE.txt')
  foreach ($f in $cefFiles) {
    $src = Join-Path $cefDir $f
    if (Test-Path $src) { Copy-Item $src $bundle }
  }
  if (Test-Path (Join-Path $cefDir 'locales')) {
    Copy-Item -Recurse -Force (Join-Path $cefDir 'locales\*') (Join-Path $bundle 'locales')
  }
} finally {
  Pop-Location
}

$zipName = "Vortex-Browser-Engine-$Version-windows-$Arch.zip"
$zipPath = Join-Path $Out $zipName
Remove-Item -Force $zipPath -ErrorAction SilentlyContinue
Compress-Archive -Path $bundle -DestinationPath $zipPath -CompressionLevel Optimal

$zipSha = (Get-FileHash -Algorithm SHA256 $zipPath).Hash.ToLower()
$zipSize = (Get-Item $zipPath).Length
$targetKey = "windows-$Arch"

$indexPath = Join-Path $Out 'index.json'
$targetsMap = @{}
if (Test-Path $indexPath) {
  $existing = Get-Content -Raw $indexPath | ConvertFrom-Json
  if ($existing.targets) {
    foreach ($prop in $existing.targets.PSObject.Properties) {
      $targetsMap[$prop.Name] = $prop.Value
    }
  }
}
$targetsMap[$targetKey] = @{
  url    = $zipName
  sha256 = $zipSha
  size   = $zipSize
  format = 'zip'
}
$indexJson = (@{ version = $Version; targets = $targetsMap } | ConvertTo-Json -Depth 6)
[IO.File]::WriteAllText($indexPath, $indexJson, [Text.UTF8Encoding]::new($false))
Write-Host "Packaged $zipPath ($zipSize bytes) sha256=$zipSha"
