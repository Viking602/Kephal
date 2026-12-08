param(
    [switch]$Dev,
    [switch]$SkipBrowserBundle,
    [switch]$KeepZip,
    [string]$Version = ''
)

$ErrorActionPreference = 'Stop'
$source = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path
Push-Location $source
$packageRoot = $null
$installerSyso = Join-Path $source 'cmd\kephal-installer\resource_windows_amd64.syso'
try {
    $target = (go env GOOS GOARCH) -join '/'
    if ($target -ne 'windows/amd64') {
        throw 'This package targets Windows amd64. Set GOOS=windows and GOARCH=amd64.'
    }

    $dist = Join-Path $source 'dist'
    $null = New-Item -ItemType Directory -Path $dist -Force
    $dist = (Resolve-Path -LiteralPath $dist).Path
    if ($Dev) {
        $stageName = 'kephal-dev-windows-amd64'
        $exeName = 'kephal-dev.exe'
        $setupName = 'Kephal-Dev-Setup-windows-amd64.exe'
        $buildTags = 'dev'
    } else {
        $stageName = 'kephal-windows-amd64'
        $exeName = 'kephal.exe'
        $setupName = 'Kephal-Setup-windows-amd64.exe'
        $buildTags = 'mygo_noinspector'
    }

    $packageRoot = Join-Path $dist ('.package-' + [guid]::NewGuid().ToString('N'))
    $null = New-Item -ItemType Directory -Path $packageRoot
    $stage = Join-Path $packageRoot $stageName
    $null = New-Item -ItemType Directory -Path $stage
    $licenses = Join-Path $stage 'licenses'
    $null = New-Item -ItemType Directory -Path $licenses -Force

    # Resolve semantic version before generating PE resources and compiling binaries.
    if (-not $Version) { $Version = $env:KEPHAL_VERSION }
    if (-not $Version) {
        try {
            $exactTag = (git -C $source describe --tags --exact-match 2>$null | Out-String).Trim()
            if ($exactTag) { $Version = $exactTag }
        } catch {}
    }
    $Version = ($Version -replace '^[vV]', '').Trim()
    if (-not $Version) { $Version = '0.1.0' }

    # 1. Generate PE resource (.ico + VERSIONINFO FileDescription/ProductName/Version) for the app.
    $rsrcScript = Join-Path $PSScriptRoot 'gen-windows-rsrc.ps1'
    $sysoPath = Join-Path $source 'cmd\kephal\resource_windows_amd64.syso'
    if ($Dev) {
        & $rsrcScript -Dev -Version $Version -OutPath $sysoPath
    } else {
        & $rsrcScript -Version $Version -OutPath $sysoPath
    }

    # 2. Build the unified desktop binary (GUI + in-process daemon + merged pure-Go CEF 158 browser-engine).
    $gitCommit = ''
    try { $gitCommit = (git -C $source rev-parse --short=12 HEAD 2>$null | Out-String).Trim() } catch {}
    $buildDate = (Get-Date).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ')
    $ldFlags = "-H windowsgui -X kephal/internal/buildinfo.version=$Version -X kephal/internal/buildinfo.gitCommit=$gitCommit -X kephal/internal/buildinfo.buildDate=$buildDate"
    try {
        go build -trimpath -tags $buildTags -ldflags="$ldFlags" -o (Join-Path $stage $exeName) ./cmd/kephal
        if ($LASTEXITCODE -ne 0) { throw "$exeName build failed" }
    } finally {
        if ($Dev) {
            # Always restore default Release .syso in the workspace after a DEV build.
            & $rsrcScript -Version $Version -OutPath $sysoPath
        }
    }

    # 3. Bundle the Spotify CEF 158 browser engine directly beside kephal.exe inside
    #    <installDir>\Kephal Browser Engine so the built-in browser works out of the box
    #    immediately after installation without any runtime download.
    if (-not $SkipBrowserBundle -and $env:KEPHAL_SKIP_BROWSER_BUNDLE -ne '1') {
        $cefVersion = '158.0.6+g23f1736+chromium-158.0.8127.89'
        $chromiumBuild = '158.0.8127.89'
        $cefPlatform = 'windows64'
        $cefSha1 = '2abb78fcd3b07ea0fb2014e3867a0902f19f1731'

        $proto = Get-Content -Raw (Join-Path $source 'internal\browser\protocol.go')
        $revMatch = [regex]::Match($proto, 'const EngineRevision = (\d+)')
        $revision = if ($revMatch.Success) { $revMatch.Groups[1].Value } else { '1' }
        $engineVersion = "$chromiumBuild.$revision"

        $cefSrcDir = $null
        $searchCandidates = @(
            (Join-Path $source "sidecar\browser-engine\.cef-cache\$chromiumBuild\cef_windows_x86_64"),
            (Join-Path $env:LOCALAPPDATA "kephal\cef-cache\$chromiumBuild\cef_windows_x86_64")
        )
        $userEngineRoot = Join-Path $env:USERPROFILE '.kephal\browser-engine'
        if (Test-Path -LiteralPath $userEngineRoot) {
            foreach ($verDir in (Get-ChildItem -LiteralPath $userEngineRoot -Directory -ErrorAction SilentlyContinue | Where-Object { $_.Name -like "$chromiumBuild*" } | Sort-Object Name -Descending)) {
                $searchCandidates += (Join-Path $verDir.FullName 'Kephal Browser Engine')
                $searchCandidates += (Join-Path $verDir.FullName 'Vortex Browser Engine')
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

        $engineMeta = @{
            version     = $engineVersion
            cef_version = $cefVersion
            cef_rel     = '.'
        } | ConvertTo-Json
        [IO.File]::WriteAllText((Join-Path $bundleDir 'engine.json'), $engineMeta, [Text.UTF8Encoding]::new($false))
    }

    # 4. Collect Go dependency licenses and docs into the install payload.
    $entries = go list -tags $buildTags -deps -f '{{with .Module}}{{.Path}}|{{.Version}}|{{.Dir}}{{end}}' ./cmd/kephal
    if ($LASTEXITCODE -ne 0) { throw 'Could not list linked Go modules' }
    $dependencies = foreach ($entry in ($entries | Where-Object { $_ } | Sort-Object -Unique)) {
        $module, $version, $location = $entry -split '\|', 3
        if (!$version) { continue }
        $safeName = $module -replace '[^a-zA-Z0-9.-]', '_'
        Get-ChildItem -LiteralPath $location -File |
            Where-Object Name -Match '^(LICEN[CS]E|COPYING|NOTICE|PATENTS)([._-].*)?$' |
            ForEach-Object { Copy-Item -LiteralPath $_.FullName -Destination (Join-Path $licenses ($safeName + '-' + $_.Name)) -Force }
        "$module $version"
    }
    $dependencies | Set-Content -LiteralPath (Join-Path $stage 'dependencies.txt') -Encoding UTF8
    $goRoot = go env GOROOT
    Copy-Item -LiteralPath (Join-Path $goRoot 'LICENSE') -Destination (Join-Path $licenses 'go-LICENSE') -Force
    Copy-Item -LiteralPath (Join-Path $source 'LICENSE') -Destination $stage -Force
    Copy-Item -LiteralPath (Join-Path $source 'README.md') -Destination $stage -Force
    $docs = Join-Path $stage 'docs'
    $null = New-Item -ItemType Directory -Path $docs -Force
    Copy-Item -LiteralPath (Join-Path $source 'docs\acceptance.md') -Destination $docs -Force

    # 5. Build the pure-Go single-file self-extracting Windows Setup stub (with PE icon)
    #    and pack ALL staged contents (kephal.exe + bundled CEF browser engine + docs) into
    #    one standalone installer executable: dist\Kephal-Setup-windows-amd64.exe.
    if ($Dev) {
        & $rsrcScript -Dev -Setup -Version $Version -OutPath $installerSyso
    } else {
        & $rsrcScript -Setup -Version $Version -OutPath $installerSyso
    }
    $stubGui = Join-Path $packageRoot 'kephal-installer-gui.exe'
    $packerCli = Join-Path $packageRoot 'kephal-packer.exe'
    $instTags = if ($Dev) { 'dev' } else { '' }
    if ($instTags) {
        go build -trimpath -tags $instTags -ldflags="-s -w -H windowsgui" -o $stubGui ./cmd/kephal-installer
        if ($LASTEXITCODE -ne 0) { throw 'kephal-installer GUI stub build failed' }
        go build -trimpath -tags $instTags -ldflags="-s -w" -o $packerCli ./cmd/kephal-installer
        if ($LASTEXITCODE -ne 0) { throw 'kephal-installer packer build failed' }
    } else {
        go build -trimpath -ldflags="-s -w -H windowsgui" -o $stubGui ./cmd/kephal-installer
        if ($LASTEXITCODE -ne 0) { throw 'kephal-installer GUI stub build failed' }
        go build -trimpath -ldflags="-s -w" -o $packerCli ./cmd/kephal-installer
        if ($LASTEXITCODE -ne 0) { throw 'kephal-installer packer build failed' }
    }

    $setupOut = Join-Path $dist $setupName
    & $packerCli -pack -stub $stubGui -src $stage -out $setupOut
    if ($LASTEXITCODE -ne 0) { throw 'packing single-file Windows installer failed' }

    if ($KeepZip) {
        $archive = Join-Path $dist ($stageName + '.zip')
        $temporaryArchive = Join-Path $packageRoot ($stageName + '.zip')
        Compress-Archive -LiteralPath $stage -DestinationPath $temporaryArchive
        Move-Item -LiteralPath $temporaryArchive -Destination $archive -Force
    }

    Get-Item -LiteralPath $setupOut
} finally {
    Remove-Item -LiteralPath $installerSyso -Force -ErrorAction SilentlyContinue
    if ($packageRoot -and (Test-Path -LiteralPath $packageRoot)) {
        $resolvedPackageRoot = (Resolve-Path -LiteralPath $packageRoot).Path
        if ([IO.Path]::GetDirectoryName($resolvedPackageRoot) -eq $dist -and
            [IO.Path]::GetFileName($resolvedPackageRoot) -match '^\.package-[0-9a-f]{32}$') {
            Remove-Item -LiteralPath $resolvedPackageRoot -Recurse -Force
        }
    }
    Pop-Location
}
