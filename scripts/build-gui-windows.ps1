param(
    [string]$FreeTypePrefix = $env:KEPHAL_FREETYPE_PREFIX,
    [string]$HarfBuzzPrefix = $(if ($env:KEPHAL_HARFBUZZ_PREFIX) { $env:KEPHAL_HARFBUZZ_PREFIX } elseif ($env:ZUI_WINDOWS_HARFBUZZ) { $env:ZUI_WINDOWS_HARFBUZZ } else { $env:ZUI_HARFBUZZ }),
    [string]$VulkanInclude = $(if ($env:ZUI_VULKAN_INCLUDE) { $env:ZUI_VULKAN_INCLUDE } else { $env:RYN_VULKAN_INCLUDE }),
    [string]$OutputDirectory,
    [switch]$GuiOnly,
    [switch]$Dev
)
$ErrorActionPreference = 'Stop'
$root = (Resolve-Path -LiteralPath (Join-Path $PSScriptRoot '..')).Path
if (-not $OutputDirectory) { $OutputDirectory = Join-Path $root 'bin' }
if (-not $FreeTypePrefix) {
    $pkg = Get-Command pkg-config -ErrorAction SilentlyContinue
    if ($pkg) { $FreeTypePrefix = & $pkg --variable=prefix freetype2 }
    if (-not $FreeTypePrefix) { throw 'Supply -FreeTypePrefix or set KEPHAL_FREETYPE_PREFIX to the FreeType installation.' }
}
$prefix = (Resolve-Path -LiteralPath $FreeTypePrefix).Path
$hbPrefix = if ($HarfBuzzPrefix) { (Resolve-Path -LiteralPath $HarfBuzzPrefix).Path } else { $null }
$destination = (New-Item -ItemType Directory -Force -Path $OutputDirectory).FullName
$zig = if ($env:ZIG) { $env:ZIG } else { 'zig' }
if (-not $VulkanInclude -and $env:VULKAN_SDK) { $VulkanInclude = Join-Path $env:VULKAN_SDK 'Include' }
$staticFreeType = if ($env:ZUI_FREETYPE) { $env:ZUI_FREETYPE } else { $env:RYN_FREETYPE }
$guiStep = if ($Dev) { 'gui-dev' } else { 'gui' }
$guiExe = if ($Dev) { 'kephal-gui-dev.exe' } else { 'kephal-gui.exe' }
$launcherExe = if ($Dev) { 'kephal-dev.exe' } else { 'kephal.exe' }
$previousInclude = $env:ZUI_VULKAN_INCLUDE
Push-Location (Join-Path $root 'gui')
try {
    if ($VulkanInclude) { $env:ZUI_VULKAN_INCLUDE = (Resolve-Path -LiteralPath $VulkanInclude).Path }
    $argsForZig = @('build', $guiStep, '-Doptimize=ReleaseSafe', '-Dtarget=x86_64-windows-gnu', '--search-prefix', $prefix)
    if ($hbPrefix) { $argsForZig += "-Dharfbuzz-prefix=$hbPrefix" }
    if ($env:KEPHAL_VERSION) { $argsForZig += "-Dversion=$($env:KEPHAL_VERSION -replace '^[vV]', '')" }
    $importLib = Join-Path $prefix 'lib/libfreetype.dll.a'
    if (-not $staticFreeType -and (Test-Path -LiteralPath $importLib -PathType Leaf)) {
        $argsForZig += "-Dfreetype-import-lib=$importLib"
        # MSYS2's static archive also needs Graphite2 and Uniscribe. When both
        # libraries share a prefix, the PE dependency walk below ships their DLLs.
        $hbImport = Join-Path $prefix 'lib/libharfbuzz.dll.a'
        if ((-not $hbPrefix -or $hbPrefix -eq $prefix) -and (Test-Path -LiteralPath $hbImport -PathType Leaf)) {
            $argsForZig += "-Dharfbuzz-import-lib=$hbImport"
        }
    }
    & $zig @argsForZig
    if ($LASTEXITCODE -ne 0) { throw 'Zig GUI build failed.' }
    Copy-Item -LiteralPath "zig-out/bin/$guiExe" -Destination $destination -Force
} finally {
    Pop-Location
    $env:ZUI_VULKAN_INCLUDE = $previousInclude
}

# Put ghostty-vt.dll beside kephal-gui.exe: the built-in terminal loads it from
# there. KEPHAL_GHOSTTY_VT_LIB names a local build; else use the pinned build
# (scripts/ghostty-vt.pin) for windows-amd64, the target of this script.
$ghosttyLib = $env:KEPHAL_GHOSTTY_VT_LIB
if (-not $ghosttyLib) { $ghosttyLib = & (Join-Path $root 'scripts\fetch-ghostty-vt.ps1') -Platform 'windows-amd64' }
if (-not (Test-Path -LiteralPath $ghosttyLib -PathType Leaf)) { throw "libghostty-vt not found at $ghosttyLib" }
$destGhostty = Join-Path $destination 'ghostty-vt.dll'
if ((Resolve-Path -LiteralPath $ghosttyLib).Path -ne $destGhostty) {
    Copy-Item -LiteralPath $ghosttyLib -Destination $destGhostty -Force
}

# Walk the PE import table so a prefix with shared zlib, PNG or Brotli ships
# the matching runtime libraries alongside FreeType.
$prefixBin = Join-Path $prefix 'bin'
if (-not $staticFreeType -and (Test-Path -LiteralPath $importLib -PathType Leaf) -and
    -not (Test-Path -LiteralPath $prefixBin -PathType Container)) {
    throw "FreeType import library found, but its runtime DLL directory is missing: $prefixBin"
}
if (Test-Path -LiteralPath $prefixBin -PathType Container) {
    $dump = Get-Command objdump,llvm-objdump -ErrorAction SilentlyContinue | Select-Object -First 1
    if (-not $dump) { throw 'Install objdump or llvm-objdump to resolve GUI runtime DLLs.' }
    $images = [Collections.Generic.Queue[string]]::new()
    $images.Enqueue((Join-Path $destination $guiExe))
    $seen = @{}
    $freeType = Join-Path $prefixBin 'libfreetype.dll'
    if (-not $staticFreeType -and (Test-Path -LiteralPath $freeType -PathType Leaf)) {
        $destFreeType = Join-Path $destination 'libfreetype.dll'
        if (-not ($Dev -and (Test-Path -LiteralPath $destFreeType -PathType Leaf))) {
            Copy-Item -LiteralPath $freeType -Destination $destination -Force
        }
        $seen['libfreetype.dll'] = $true
        $images.Enqueue($freeType)
    }
    while ($images.Count -gt 0) {
        $image = $images.Dequeue()
        $headers = & $dump -p $image
        if ($LASTEXITCODE -ne 0) { throw "Cannot read PE imports for $image" }
        foreach ($line in $headers) {
            if ($line -notmatch 'DLL Name:\s*([^\\/:\s]+\.dll)\s*$') { continue }
            $name = $Matches[1]
            $source = Join-Path $prefixBin $name
            if ($seen[$name]) { continue }
            if (-not (Test-Path -LiteralPath $source -PathType Leaf)) {
                if ($name -match 'freetype|harfbuzz') { throw "Required GUI dependency missing: $source" }
                continue
            }
            $seen[$name] = $true
            $destDll = Join-Path $destination $name
            if (-not ($Dev -and (Test-Path -LiteralPath $destDll -PathType Leaf))) {
                Copy-Item -LiteralPath $source -Destination $destination -Force
            }
            $images.Enqueue($source)
        }
    }
}
if (-not $GuiOnly) {
    Push-Location (Join-Path $root 'daemon')
    try {
        $daemonArgs = @('build', '-Doptimize=ReleaseFast', '-Dtarget=x86_64-windows-gnu', '-Dwindows-gui=true')
        if ($Dev) { $daemonArgs += '-Ddev=true' }
        if ($env:KEPHAL_VERSION) { $daemonArgs += "-Dversion=$($env:KEPHAL_VERSION -replace '^[vV]', '')" }
        & $zig @daemonArgs
        if ($LASTEXITCODE -ne 0) { throw 'Zig launcher and daemon build failed.' }
        Copy-Item -LiteralPath "zig-out/bin/$launcherExe" -Destination $destination -Force
    } finally { Pop-Location }
}
