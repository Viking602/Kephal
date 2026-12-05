param(
    [switch]$Dev
)

$ErrorActionPreference = 'Stop'
$source = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path
Push-Location $source
$packageRoot = $null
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
        $buildTags = 'dev'
    } else {
        $stageName = 'kephal-windows-amd64'
        $exeName = 'kephal.exe'
        $buildTags = 'mygo_noinspector'
    }

    $packageRoot = Join-Path $dist ('.package-' + [guid]::NewGuid().ToString('N'))
    $null = New-Item -ItemType Directory -Path $packageRoot
    $stage = Join-Path $packageRoot $stageName
    $null = New-Item -ItemType Directory -Path $stage
    $licenses = Join-Path $stage 'licenses'
    $null = New-Item -ItemType Directory -Path $licenses -Force

    # Generate PE resource (.ico + VERSIONINFO FileDescription/ProductName) for this edition
    # so Windows Explorer, Taskbar, and Task Manager display the app icon and group processes.
    $rsrcScript = Join-Path $PSScriptRoot 'gen-windows-rsrc.ps1'
    $sysoPath = Join-Path $source 'cmd\kephal\resource_windows_amd64.syso'
    if ($Dev) {
        & $rsrcScript -Dev -OutPath $sysoPath
    } else {
        & $rsrcScript -OutPath $sysoPath
    }

    # Build the unified binary (GUI + in-process daemon + merged pure-Go CEF 158 browser-engine).
    try {
        go build -trimpath -tags $buildTags -ldflags="-H windowsgui" -o (Join-Path $stage $exeName) ./cmd/kephal
        if ($LASTEXITCODE -ne 0) { throw "$exeName build failed" }
    } finally {
        if ($Dev) {
            # Always restore default Release .syso in the workspace after a DEV build.
            & $rsrcScript -OutPath $sysoPath
        }
    }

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
    $archive = Join-Path $dist ($stageName + '.zip')
    $temporaryArchive = Join-Path $packageRoot ($stageName + '.zip')
    Compress-Archive -LiteralPath $stage -DestinationPath $temporaryArchive
    Move-Item -LiteralPath $temporaryArchive -Destination $archive -Force
    Get-Item -LiteralPath $archive
} finally {
    if ($packageRoot -and (Test-Path -LiteralPath $packageRoot)) {
        $resolvedPackageRoot = (Resolve-Path -LiteralPath $packageRoot).Path
        if ([IO.Path]::GetDirectoryName($resolvedPackageRoot) -eq $dist -and
            [IO.Path]::GetFileName($resolvedPackageRoot) -match '^\.package-[0-9a-f]{32}$') {
            Remove-Item -LiteralPath $resolvedPackageRoot -Recurse -Force
        }
    }
    Pop-Location
}
