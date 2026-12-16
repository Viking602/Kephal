param(
    [switch]$Dev,
    [switch]$SkipBrowserBundle,
    [switch]$KeepZip,
    [string]$Version = '',
    [string]$FreeTypePrefix = $env:KEPHAL_FREETYPE_PREFIX,
    [string]$HarfBuzzPrefix = $(if ($env:KEPHAL_HARFBUZZ_PREFIX) { $env:KEPHAL_HARFBUZZ_PREFIX } elseif ($env:ZUI_WINDOWS_HARFBUZZ) { $env:ZUI_WINDOWS_HARFBUZZ } else { $env:ZUI_HARFBUZZ })
)

$ErrorActionPreference = 'Stop'
$source = (Resolve-Path (Join-Path $PSScriptRoot '..\..')).Path
. (Join-Path $PSScriptRoot 'pe-deps.ps1')
$zig = if ($env:ZIG) { $env:ZIG } else { 'zig' }
$packageRoot = $null

try {
    $dist = Join-Path $source 'dist'
    $null = New-Item -ItemType Directory -Path $dist -Force
    $dist = (Resolve-Path -LiteralPath $dist).Path
    if ($Dev) {
        $stageName = 'kephal-dev-windows-amd64'
        $exeName = 'kephal-dev.exe'
        $setupName = 'Kephal-Dev-Setup-windows-amd64.exe'
    } else {
        $stageName = 'kephal-windows-amd64'
        $exeName = 'kephal.exe'
        $setupName = 'Kephal-Setup-windows-amd64.exe'
    }

    $packageRoot = Join-Path $dist ('.package-' + [guid]::NewGuid().ToString('N'))
    $null = New-Item -ItemType Directory -Path $packageRoot
    $stage = Join-Path $packageRoot $stageName
    $null = New-Item -ItemType Directory -Path $stage

    # Resolve the semantic version before compiling binaries.
    if (-not $Version) { $Version = $env:KEPHAL_VERSION }
    if (-not $Version) {
        try {
            $exactTag = (git -C $source describe --tags --exact-match 2>$null | Out-String).Trim()
            if ($exactTag) { $Version = $exactTag }
        } catch {}
    }
    $Version = ($Version -replace '^[vV]', '').Trim()
    if (-not $Version) { $Version = '0.2.0' }
    Write-Host "Packaging Kephal $Version"
    # scripts/build-gui-windows.ps1 reads KEPHAL_VERSION and passes it as -Dversion.
    $env:KEPHAL_VERSION = $Version

    # 1. Build pure-Zig Vulkan GUI + runtime DLLs
    $guiArgs = @{ FreeTypePrefix = $FreeTypePrefix; OutputDirectory = $stage; GuiOnly = $true }
    if ($HarfBuzzPrefix) { $guiArgs.HarfBuzzPrefix = $HarfBuzzPrefix }
    if ($Dev) { $guiArgs.Dev = $true }
    & (Join-Path $source 'scripts\build-gui-windows.ps1') @guiArgs

    # 2. Build pure-Zig daemon/CLI/MCP launcher
    Push-Location (Join-Path $source 'daemon')
    try {
        $daemonArgs = @('build', '-Doptimize=ReleaseFast', '-Dtarget=x86_64-windows-gnu', '-Dwindows-gui=true', "-Dversion=$Version")
        if ($Dev) { $daemonArgs += '-Ddev=true' }
        & $zig @daemonArgs
        if ($LASTEXITCODE -ne 0) { throw "$exeName build failed" }
        Copy-Item -LiteralPath "zig-out/bin/$exeName" -Destination (Join-Path $stage $exeName) -Force
    } finally { Pop-Location }

    # 3. Bundle pure-Zig CEF 158 browser engine + Spotify CEF runtime
    if (-not $SkipBrowserBundle -and $env:KEPHAL_SKIP_BROWSER_BUNDLE -ne '1') {
        $cefVersion = '158.0.6+g23f1736+chromium-158.0.8127.89'
        $chromiumBuild = '158.0.8127.89'
        $cefPlatform = 'windows64'
        $cefSha1 = '2abb78fcd3b07ea0fb2014e3867a0902f19f1731'

        $wireSrc = Get-Content -Raw (Join-Path $source 'browser-engine\src\wire.zig')
        $revMatch = [regex]::Match($wireSrc, 'pub const engine_revision: u32 = (\d+);')
        $revision = if ($revMatch.Success) { $revMatch.Groups[1].Value } else { '1' }
        $engineVersion = "$chromiumBuild.$revision"

        $cefSrcDir = $null
        $searchCandidates = @(
            (Join-Path $env:LOCALAPPDATA "kephal\cef-cache\$chromiumBuild\cef_windows_x86_64")
        )
        $userEngineRoot = Join-Path $env:USERPROFILE '.kephal\browser-engine'
        if (Test-Path -LiteralPath $userEngineRoot) {
            foreach ($verDir in (Get-ChildItem -LiteralPath $userEngineRoot -Directory -ErrorAction SilentlyContinue | Where-Object { $_.Name -like "$chromiumBuild*" } | Sort-Object Name -Descending)) {
                $searchCandidates += (Join-Path $verDir.FullName 'Kephal Browser Engine')
            }
        }
        foreach ($cand in $searchCandidates) {
            if ((Test-Path -LiteralPath (Join-Path $cand 'libcef.dll')) -and
                (Test-Path -LiteralPath (Join-Path $cand 'resources.pak')) -and
                (Test-Path -LiteralPath (Join-Path $cand 'locales'))) {
                $cefSrcDir = $cand
                Write-Host "Reusing cached Windows CEF 158 runtime from $cefSrcDir"
                break
            }
        }

        if (-not $cefSrcDir) {
            $cefCache = Join-Path $env:LOCALAPPDATA 'kephal\cef-cache'
            $cefSrcDir = Join-Path $cefCache "$chromiumBuild\cef_windows_x86_64"
            $archiveName = "cef_binary_${cefVersion}_${cefPlatform}_minimal.tar.bz2"
            $download = Join-Path $cefCache $archiveName
            $null = New-Item -ItemType Directory -Force $cefCache
            if (-not (Test-Path -LiteralPath $download)) {
                Write-Host "Downloading Spotify CEF $cefVersion ($cefPlatform)..."
                curl.exe -fL --retry 3 -o "$download.part" ('https://cef-builds.spotifycdn.com/' + [uri]::EscapeDataString($archiveName))
                if ($LASTEXITCODE -ne 0) { throw "Failed to download $archiveName" }
                Move-Item -Force "$download.part" $download
            }
            $gotSha1 = (Get-FileHash -Algorithm SHA1 -LiteralPath $download).Hash.ToLower()
            if ($gotSha1 -ne $cefSha1) {
                Remove-Item -Force -LiteralPath $download
                throw "$archiveName SHA-1 mismatch: got $gotSha1, expected $cefSha1"
            }
            $unpack = Join-Path $cefCache "unpack-$PID"
            $null = New-Item -ItemType Directory -Force $unpack
            try {
                & "$env:SystemRoot\System32\tar.exe" -xf $download -C $unpack
                if ($LASTEXITCODE -ne 0) { throw "Failed to unpack $archiveName" }
                $root = Join-Path $unpack ($archiveName -replace '\.tar\.bz2$', '')
                Remove-Item -Recurse -Force -LiteralPath $cefSrcDir -ErrorAction SilentlyContinue
                $null = New-Item -ItemType Directory -Force (Split-Path $cefSrcDir)
                Move-Item -LiteralPath (Join-Path $root 'Release') -Destination $cefSrcDir
                Get-ChildItem -LiteralPath (Join-Path $root 'Resources') | Move-Item -Destination $cefSrcDir
                foreach ($doc in @('CREDITS.html', 'LICENSE.txt')) {
                    $dp = Join-Path $root $doc
                    if (Test-Path -LiteralPath $dp) { Move-Item -LiteralPath $dp -Destination $cefSrcDir }
                }
            } finally {
                Remove-Item -Recurse -Force -LiteralPath $unpack -ErrorAction SilentlyContinue
            }
        }

        $bundleDir = Join-Path $stage 'Kephal Browser Engine'
        $null = New-Item -ItemType Directory -Force (Join-Path $bundleDir 'locales')
        $cefFiles = @(
            'libcef.dll', 'chrome_elf.dll', 'd3dcompiler_47.dll', 'dxcompiler.dll',
            'vk_swiftshader.dll', 'vk_swiftshader_icd.json', 'vulkan-1.dll',
            'v8_context_snapshot.bin', 'icudtl.dat', 'resources.pak',
            'chrome_100_percent.pak', 'chrome_200_percent.pak',
            'CREDITS.html', 'LICENSE.txt'
        )
        foreach ($f in $cefFiles) {
            $fp = Join-Path $cefSrcDir $f
            if (Test-Path -LiteralPath $fp) {
                Copy-Item -LiteralPath $fp -Destination $bundleDir -Force
            }
        }
        Copy-Item -Recurse -Force (Join-Path $cefSrcDir 'locales\*') (Join-Path $bundleDir 'locales')

        Push-Location (Join-Path $source 'browser-engine')
        try {
            & $zig build -Doptimize=ReleaseFast -Dtarget=x86_64-windows-gnu "-Dversion=$Version"
            if ($LASTEXITCODE -ne 0) { throw 'Zig browser-engine build failed' }
            Copy-Item -LiteralPath 'zig-out/bin/kephal-browser-engine.exe' -Destination (Join-Path $bundleDir 'kephal-browser-engine.exe') -Force
        } finally { Pop-Location }

        $engineMeta = @{
            version     = $engineVersion
            cef_version = $cefVersion
            cef_rel     = '.'
        } | ConvertTo-Json
        [IO.File]::WriteAllText((Join-Path $bundleDir 'engine.json'), $engineMeta, [Text.UTF8Encoding]::new($false))
    }

    # 4. Copy docs, license & 256x256 PNG notification icon extracted from kephal.ico
    $icoPath = Join-Path $PSScriptRoot 'kephal.ico'
    if (Test-Path -LiteralPath $icoPath) {
        $icoBytes = [IO.File]::ReadAllBytes($icoPath)
        if ($icoBytes.Length -ge 6) {
            $imgCount = [BitConverter]::ToUInt16($icoBytes, 4)
            $bestPng = $null
            $bestDim = 0
            for ($idx = 0; $idx -lt $imgCount; $idx++) {
                $entryOff = 6 + $idx * 16
                if ($entryOff + 16 -gt $icoBytes.Length) { break }
                $dimW = [int]$icoBytes[$entryOff]; if ($dimW -eq 0) { $dimW = 256 }
                $imgLen = [int][BitConverter]::ToUInt32($icoBytes, $entryOff + 8)
                $imgPos = [int][BitConverter]::ToUInt32($icoBytes, $entryOff + 12)
                if ($imgLen -ge 8 -and ($imgPos + $imgLen) -le $icoBytes.Length -and
                    $icoBytes[$imgPos] -eq 0x89 -and $icoBytes[$imgPos + 1] -eq 0x50 -and
                    $icoBytes[$imgPos + 2] -eq 0x4E -and $icoBytes[$imgPos + 3] -eq 0x47 -and
                    $dimW -ge $bestDim) {
                    $bestDim = $dimW
                    $bestPng = New-Object byte[] $imgLen
                    [Array]::Copy($icoBytes, $imgPos, $bestPng, 0, $imgLen)
                }
            }
            if ($bestPng) {
                [IO.File]::WriteAllBytes((Join-Path $stage 'kephal-notify.png'), $bestPng)
            }
        }
    }
    Copy-Item -LiteralPath (Join-Path $source 'LICENSE') -Destination $stage -Force
    Copy-Item -LiteralPath (Join-Path $source 'README.md') -Destination $stage -Force
    $docs = Join-Path $stage 'docs'
    $null = New-Item -ItemType Directory -Path $docs -Force
    Copy-Item -LiteralPath (Join-Path $source 'gui\src\rich\assets\kubai-line\LICENSE') -Destination (Join-Path $docs 'Kubai-Icons-LICENSE.txt') -Force
    if (Test-Path -LiteralPath (Join-Path $source 'docs\acceptance.md')) {
        Copy-Item -LiteralPath (Join-Path $source 'docs\acceptance.md') -Destination $docs -Force
    }

    # 4.5. Verify every staged executable and DLL has all non-OS runtime DLLs bundled and loadable
    Assert-KephalBundleDlls -BundleDirectory $stage -VerifyLoad

    # 5. Build pure-Zig self-extracting Windows Setup stub + packer
    # Both variants can have identical sizes and timestamps. A shared install
    # path lets an incremental build reuse the GUI binary as the CLI packer.
    $guiPrefix = Join-Path $packageRoot 'setup-gui'
    $cliPrefix = Join-Path $packageRoot 'setup-cli'
    $stubGui = Join-Path $guiPrefix 'bin\kephal-installer.exe'
    $packerCli = Join-Path $cliPrefix 'bin\kephal-installer.exe'
    Push-Location (Join-Path $source 'installer')
    try {
        $installerArgs = @('build', '-Doptimize=ReleaseFast', '-Dtarget=x86_64-windows-gnu', "-Dversion=$Version")
        if ($Dev) { $installerArgs += '-Ddev=true' }
        & $zig @installerArgs -Dwindows-gui=true --prefix $guiPrefix
        if ($LASTEXITCODE -ne 0) { throw 'kephal-installer GUI stub build failed' }

        & $zig @installerArgs -Dwindows-gui=false --prefix $cliPrefix
        if ($LASTEXITCODE -ne 0) { throw 'kephal-installer packer build failed' }
    } finally { Pop-Location }

    $setupOut = Join-Path $dist $setupName
    $freshSetup = Join-Path $packageRoot $setupName
    & $packerCli -pack -stub $stubGui -src $stage -out $freshSetup
    if ($LASTEXITCODE -ne 0 -or !(Test-Path -LiteralPath $freshSetup -PathType Leaf)) {
        throw 'packing single-file Windows installer failed'
    }
    Assert-KephalBundleDlls -FilePath $freshSetup
    Copy-Item -LiteralPath $freshSetup -Destination $setupOut -Force

    if ($KeepZip) {
        $archive = Join-Path $dist ($stageName + '.zip')
        $temporaryArchive = Join-Path $packageRoot ($stageName + '.zip')
        Compress-Archive -LiteralPath $stage -DestinationPath $temporaryArchive
        Move-Item -LiteralPath $temporaryArchive -Destination $archive -Force
    }

    Get-Item -LiteralPath $setupOut
} finally {
    if ($packageRoot -and (Test-Path -LiteralPath $packageRoot)) {
        Remove-Item -LiteralPath $packageRoot -Recurse -Force -ErrorAction SilentlyContinue
    }
}
