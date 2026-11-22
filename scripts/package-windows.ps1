$ErrorActionPreference = 'Stop'
$source = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path
Push-Location $source
try {
    $target = (go env GOOS GOARCH) -join '/'
    if ($target -ne 'windows/amd64') {
        throw 'This package targets Windows amd64. Set GOOS=windows and GOARCH=amd64.'
    }

    $dist = Join-Path $source 'dist'
    $null = New-Item -ItemType Directory -Path $dist -Force
    $stage = Join-Path $dist 'akivli-windows-amd64'
    $null = New-Item -ItemType Directory -Path $stage -Force
    $licenses = Join-Path $stage 'licenses'
    $null = New-Item -ItemType Directory -Path $licenses -Force
    go build -trimpath -tags mygo_noinspector -ldflags="-H windowsgui" -o (Join-Path $stage 'akivli.exe') ./cmd/akivli
    if ($LASTEXITCODE -ne 0) { throw 'akivli build failed' }

    $mygo = go list -m -f '{{.Dir}}' github.com/egoist/mygo
    if ($LASTEXITCODE -ne 0) { throw 'Could not locate the pinned MyGo module' }
    $manifest = Get-Content -LiteralPath (Join-Path $mygo 'plugins\terminal\mygo-plugin.json') -Raw | ConvertFrom-Json
    $asset = $manifest.libraries[0].files.'windows-amd64'
    $native = Join-Path $stage $asset.name
    $cached = Join-Path $env:LOCALAPPDATA ('mygo\natives\' + $asset.sha256 + '\' + $asset.name)
    if (Test-Path -LiteralPath $cached) {
        Copy-Item -LiteralPath $cached -Destination $native -Force
    } else {
        Invoke-WebRequest -Uri $asset.url -OutFile $native -UseBasicParsing
    }
    if ((Get-FileHash -LiteralPath $native -Algorithm SHA256).Hash -ne $asset.sha256) {
        throw 'Ghostty VT library hash mismatch'
    }
    $ghosttyRevision = Split-Path -Leaf $manifest.libraries[0].source
    $ghosttyLicense = 'https://raw.githubusercontent.com/ghostty-org/ghostty/' + $ghosttyRevision + '/LICENSE'
    Invoke-WebRequest -Uri $ghosttyLicense -OutFile (Join-Path $licenses 'ghostty-LICENSE') -UseBasicParsing

    $entries = go list -tags mygo_noinspector -deps -f '{{with .Module}}{{.Path}}|{{.Version}}|{{.Dir}}{{end}}' ./cmd/akivli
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
    Copy-Item -LiteralPath (Join-Path $source 'README.md') -Destination $stage -Force
    $docs = Join-Path $stage 'docs'
    $null = New-Item -ItemType Directory -Path $docs -Force
    Copy-Item -LiteralPath (Join-Path $source 'docs\acceptance.md') -Destination $docs -Force
    $archive = Join-Path $dist 'akivli-windows-amd64.zip'
    Compress-Archive -LiteralPath $stage -DestinationPath $archive -Force
    Get-Item -LiteralPath $archive
} finally {
    Pop-Location
}
