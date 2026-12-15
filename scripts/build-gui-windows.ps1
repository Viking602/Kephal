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
. (Join-Path $root 'packaging\windows\pe-deps.ps1')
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
    $hbImport = $null
    if (-not $staticFreeType -and (Test-Path -LiteralPath $importLib -PathType Leaf)) {
        $argsForZig += "-Dfreetype-import-lib=$importLib"
    }
    # MSYS2's static HarfBuzz archive also needs Graphite2, GLib, and Uniscribe.
    # Use the HarfBuzz import library when sharing a prefix (MSYS2) or when a
    # separate HarfBuzz prefix only provides a dynamic import library; the PE
    # dependency walk below bundles and verifies every transitive DLL.
    $hbRoot = if ($hbPrefix) { $hbPrefix } else { $prefix }
    $hbStatic = Join-Path $hbRoot 'lib/libharfbuzz.a'
    $hbCandidateImport = Join-Path $hbRoot 'lib/libharfbuzz.dll.a'
    if (Test-Path -LiteralPath $hbCandidateImport -PathType Leaf) {
        if (-not $hbPrefix -or $hbPrefix -eq $prefix -or -not (Test-Path -LiteralPath $hbStatic -PathType Leaf)) {
            $hbImport = $hbCandidateImport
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

# Walk the full PE import closure of the built GUI and its bundled runtime DLLs
# so every transitive non-OS DLL (FreeType, HarfBuzz, GLib, Graphite2, Brotli,
# libpng, zlib, bzip2, libgcc, libstdc++, libwinpthread, etc.) is shipped and
# missing dependencies fail the build immediately instead of at user install time.
$prefixBin = Join-Path $prefix 'bin'
if (-not $staticFreeType -and (Test-Path -LiteralPath $importLib -PathType Leaf) -and
    -not (Test-Path -LiteralPath $prefixBin -PathType Container)) {
    throw "FreeType import library found, but its runtime DLL directory is missing: $prefixBin"
}
$dllSearchDirs = [Collections.Generic.List[string]]::new()
if (Test-Path -LiteralPath $prefixBin -PathType Container) {
    $dllSearchDirs.Add($prefixBin)
}
if ($hbPrefix) {
    $hbBin = Join-Path $hbPrefix 'bin'
    if ($hbImport -and -not (Test-Path -LiteralPath $hbBin -PathType Container)) {
        throw "HarfBuzz import library found, but its runtime DLL directory is missing: $hbBin"
    }
    if (Test-Path -LiteralPath $hbBin -PathType Container) {
        $dllSearchDirs.Add($hbBin)
    }
}
$rootImages = [Collections.Generic.List[string]]::new()
$rootImages.Add((Join-Path $destination $guiExe))
$rootImages.Add($destGhostty)
if (-not $GuiOnly) {
    Push-Location (Join-Path $root 'daemon')
    try {
        $daemonArgs = @('build', '-Doptimize=ReleaseFast', '-Dtarget=x86_64-windows-gnu', '-Dwindows-gui=true')
        if ($Dev) { $daemonArgs += '-Ddev=true' }
        if ($env:KEPHAL_VERSION) { $daemonArgs += "-Dversion=$($env:KEPHAL_VERSION -replace '^[vV]', '')" }
        & $zig @daemonArgs
        if ($LASTEXITCODE -ne 0) { throw 'Zig launcher and daemon build failed.' }
        $destLauncher = Join-Path $destination $launcherExe
        Copy-Item -LiteralPath "zig-out/bin/$launcherExe" -Destination $destLauncher -Force
        $rootImages.Add($destLauncher)
    } finally { Pop-Location }
}
Resolve-KephalPeDependencies `
    -RootImages $rootImages.ToArray() `
    -Destination $destination `
    -SearchDirectories $dllSearchDirs.ToArray() `
    -SkipExisting:$Dev
