<#
.SYNOPSIS
    Pure-PowerShell PE32/PE32+ import dependency resolver and bundle verifier for Windows.
.DESCRIPTION
    Dot-source this script to use Get-PeImportedDlls, Test-WindowsSystemDll,
    Resolve-KephalPeDependencies, and Assert-KephalBundleDlls, or invoke it directly
    with -VerifyDirectory and/or -VerifyFile to check that every Windows executable
    and DLL has all non-OS runtime dependencies present.
#>
param(
    [string]$VerifyDirectory = '',
    [string]$VerifyFile = '',
    [switch]$VerifyLoad
)

Set-StrictMode -Version Latest
$crossWindows = $PSVersionTable.PSEdition -eq 'Core' -and $IsLinux

# Windows PE import names are case insensitive even on a Linux build host.
function Find-KephalDll([string]$Directory, [string]$Name) {
    $path = Join-Path $Directory $Name
    if (Test-Path -LiteralPath $path -PathType Leaf) { return $path }
    if ($crossWindows) {
        foreach ($file in [IO.Directory]::EnumerateFiles($Directory)) {
            if ([IO.Path]::GetFileName($file) -ieq $Name) { return $file }
        }
    }
}

function Get-PeImportedDlls {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$Path
    )

    $resolved = (Resolve-Path -LiteralPath $Path).Path
    $fs = [IO.File]::Open($resolved, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::ReadWrite)
    try {
        $br = [IO.BinaryReader]::new($fs)
        try {
            if ($fs.Length -lt 64) {
                throw "File is too small to be a PE image: $resolved"
            }
            $mz = $br.ReadUInt16()
            if ($mz -ne 0x5A4D) {
                throw "Invalid DOS header magic in PE image: $resolved"
            }

            $null = $fs.Seek(0x3C, [IO.SeekOrigin]::Begin)
            $peOffset = [int64]$br.ReadUInt32()
            if ($peOffset -lt 0 -or ($peOffset + 24) -gt $fs.Length) {
                throw "Invalid PE header offset in: $resolved"
            }

            $null = $fs.Seek($peOffset, [IO.SeekOrigin]::Begin)
            $peSig = $br.ReadUInt32()
            if ($peSig -ne 0x00004550) {
                throw "Invalid PE signature in: $resolved"
            }

            $null = $br.ReadUInt16() # Machine
            $numSections = [int]$br.ReadUInt16()
            $null = $br.ReadUInt32() # TimeDateStamp
            $null = $br.ReadUInt32() # PointerToSymbolTable
            $null = $br.ReadUInt32() # NumberOfSymbols
            $sizeOfOptional = [int]$br.ReadUInt16()
            $null = $br.ReadUInt16() # Characteristics

            $optStart = $fs.Position
            if (($optStart + $sizeOfOptional) -gt $fs.Length -or $sizeOfOptional -lt 2) {
                throw "Invalid optional header size in: $resolved"
            }

            $magic = $br.ReadUInt16()
            if ($magic -eq 0x010B) {
                $numRvaOffset = $optStart + 92
                $dataDirOffset = $optStart + 96
            } elseif ($magic -eq 0x020B) {
                $numRvaOffset = $optStart + 108
                $dataDirOffset = $optStart + 112
            } else {
                throw ("Unsupported PE optional header magic 0x{0:X} in: {1}" -f $magic, $resolved)
            }

            $importRva = [uint32]0
            $importSize = [uint32]0
            if (($dataDirOffset + 16) -le ($optStart + $sizeOfOptional)) {
                $null = $fs.Seek($numRvaOffset, [IO.SeekOrigin]::Begin)
                $numRva = $br.ReadUInt32()
                if ($numRva -gt 1) {
                    $null = $fs.Seek($dataDirOffset + 8, [IO.SeekOrigin]::Begin)
                    $importRva = $br.ReadUInt32()
                    $importSize = $br.ReadUInt32()
                }
            }

            if ($importRva -eq 0) {
                return @()
            }

            # Read section headers for RVA -> file offset translation.
            $sectionStart = $optStart + $sizeOfOptional
            $null = $fs.Seek($sectionStart, [IO.SeekOrigin]::Begin)
            $sections = [Collections.Generic.List[hashtable]]::new($numSections)
            for ($i = 0; $i -lt $numSections; $i++) {
                $null = $br.ReadBytes(8) # Name
                $virtualSize = $br.ReadUInt32()
                $virtualAddr = $br.ReadUInt32()
                $rawSize = $br.ReadUInt32()
                $rawPtr = $br.ReadUInt32()
                $null = $br.ReadBytes(16) # Relocations, Linenumbers, Characteristics
                $span = if ($virtualSize -gt $rawSize) { $virtualSize } else { $rawSize }
                $sections.Add(@{
                    VirtualAddress   = [int64]$virtualAddr
                    VirtualSpan      = [int64]$span
                    SizeOfRawData    = [int64]$rawSize
                    PointerToRawData = [int64]$rawPtr
                })
            }

            $rvaToOffset = {
                param([int64]$rva)
                foreach ($sec in $sections) {
                    $delta = $rva - $sec.VirtualAddress
                    if ($delta -ge 0 -and $delta -lt $sec.VirtualSpan -and $delta -lt $sec.SizeOfRawData) {
                        return $sec.PointerToRawData + $delta
                    }
                }
                return [int64]-1
            }

            $importFileOff = & $rvaToOffset ([int64]$importRva)
            if ($importFileOff -lt 0) {
                throw "Cannot map PE import directory RVA in: $resolved"
            }

            $dlls = [Collections.Generic.List[string]]::new()
            $seen = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
            $descOffset = $importFileOff

            while (($descOffset + 20) -le $fs.Length) {
                $null = $fs.Seek($descOffset, [IO.SeekOrigin]::Begin)
                $origFirstThunk = $br.ReadUInt32()
                $timeDateStamp = $br.ReadUInt32()
                $forwarderChain = $br.ReadUInt32()
                $nameRva = $br.ReadUInt32()
                $firstThunk = $br.ReadUInt32()
                $descOffset += 20

                if ($origFirstThunk -eq 0 -and $timeDateStamp -eq 0 -and $forwarderChain -eq 0 -and $nameRva -eq 0 -and $firstThunk -eq 0) {
                    break
                }
                if ($nameRva -eq 0) {
                    continue
                }

                $nameOff = & $rvaToOffset ([int64]$nameRva)
                if ($nameOff -lt 0 -or $nameOff -ge $fs.Length) {
                    throw "Cannot map imported DLL name RVA in: $resolved"
                }

                $null = $fs.Seek($nameOff, [IO.SeekOrigin]::Begin)
                $bytes = [Collections.Generic.List[byte]]::new(64)
                while ($fs.Position -lt $fs.Length -and $bytes.Count -lt 512) {
                    $b = $br.ReadByte()
                    if ($b -eq 0) { break }
                    $bytes.Add($b)
                }
                if ($bytes.Count -gt 0) {
                    $dllName = [Text.Encoding]::ASCII.GetString($bytes.ToArray())
                    if ($seen.Add($dllName)) {
                        $dlls.Add($dllName)
                    }
                }
            }

            return $dlls.ToArray()
        } finally {
            $br.Dispose()
        }
    } finally {
        $fs.Dispose()
    }
}

function Test-WindowsSystemDll {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$DllName
    )

    $lower = $DllName.ToLowerInvariant()

    # Windows API sets are virtual DLLs resolved directly by the OS loader.
    if ($lower -match '^(api|ext)-ms-win-.*\.dll$') {
        return $true
    }

    # Never treat MinGW/GNU/MSVC-redist/third-party runtime DLLs as OS built-ins,
    # even if a developer machine happens to have a copy in System32.
    if ($lower -match '^lib.+\.dll$' -or
        $lower -match '^zlib.*\.dll$' -or
        $lower -match '^(vcruntime|msvcp|msvcr|concrt|vccorlib|vcomp|mfc|atl)\d+.*\.dll$' -or
        $lower -eq 'ucrtbased.dll' -or
        $lower -match '^(ghostty-vt|chrome_elf|vk_swiftshader|vulkan-1|dxcompiler|dxil|d3dcompiler_\d+)\.dll$') {
        return $false
    }

    if ($crossWindows) {
        $sysPath = Join-Path $env:WINEPREFIX "drive_c/windows/system32/$lower"
        return Test-Path -LiteralPath $sysPath -PathType Leaf
    }
    if ($env:SystemRoot) {
        $sysPath = Join-Path (Join-Path $env:SystemRoot 'System32') $DllName
        if (Test-Path -LiteralPath $sysPath -PathType Leaf) {
            return $true
        }
    }

    return $false
}

function Resolve-KephalPeDependencies {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string[]]$RootImages,
        [Parameter(Mandatory = $true)]
        [string]$Destination,
        [string[]]$SearchDirectories = @(),
        [switch]$SkipExisting
    )

    $destFull = (Resolve-Path -LiteralPath $Destination).Path
    $searchDirs = [Collections.Generic.List[string]]::new()
    $seenDirs = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    foreach ($dir in $SearchDirectories) {
        if (-not $dir) { continue }
        if (Test-Path -LiteralPath $dir -PathType Container) {
            $resolvedDir = (Resolve-Path -LiteralPath $dir).Path
            if ($seenDirs.Add($resolvedDir)) {
                $searchDirs.Add($resolvedDir)
            }
        }
    }

    $queue = [Collections.Generic.Queue[string]]::new()
    $visitedImages = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    $resolvedDlls = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    $missing = [Collections.Generic.List[string]]::new()
    $missingSeen = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)

    foreach ($img in $RootImages) {
        if (-not $img) { continue }
        $full = (Resolve-Path -LiteralPath $img).Path
        if ($visitedImages.Add($full)) {
            $queue.Enqueue($full)
        }
    }

    while ($queue.Count -gt 0) {
        $image = $queue.Dequeue()
        $imageName = [IO.Path]::GetFileName($image)
        $imports = Get-PeImportedDlls -Path $image
        foreach ($dllName in $imports) {
            if ($resolvedDlls.Contains($dllName)) { continue }

            $destDll = Join-Path $destFull $dllName
            $sourceDll = $null
            foreach ($dir in $searchDirs) {
                $candidate = Find-KephalDll $dir $dllName
                if ($candidate) {
                    $sourceDll = $candidate
                    break
                }
            }

            if ($sourceDll) {
                $null = $resolvedDlls.Add($dllName)
                if (-not ($SkipExisting -and (Test-Path -LiteralPath $destDll -PathType Leaf))) {
                    Copy-Item -LiteralPath $sourceDll -Destination $destDll -Force
                }
                if ($visitedImages.Add($destDll)) {
                    $queue.Enqueue($destDll)
                }
                continue
            }

            $destDll = Find-KephalDll $destFull $dllName
            if ($destDll) {
                $null = $resolvedDlls.Add($dllName)
                if ($visitedImages.Add($destDll)) {
                    $queue.Enqueue($destDll)
                }
                continue
            }

            if (Test-WindowsSystemDll -DllName $dllName) {
                $null = $resolvedDlls.Add($dllName)
                continue
            }

            $key = "$imageName -> $dllName"
            if ($missingSeen.Add($key)) {
                $missing.Add($key)
            }
        }
    }

    if ($missing.Count -gt 0) {
        $searched = if ($searchDirs.Count -gt 0) { $searchDirs -join '; ' } else { '(none)' }
        $details = ($missing | Sort-Object) -join "`n  - "
        throw "Missing required Windows runtime DLL(s):`n  - $details`nSearched directories: $searched`nInstall the full runtime DLL dependencies in the prefix bin directory, or supply a self-contained static HarfBuzz prefix."
    }
}

function Test-WindowsDllLoadsCleanly {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$BundleDirectory
    )

    $bundleFull = (Resolve-Path -LiteralPath $BundleDirectory).Path
    $topDlls = @(Get-ChildItem -LiteralPath $bundleFull -Filter '*.dll' -File | Sort-Object Name)
    if ($topDlls.Count -eq 0) { return }

    if ($crossWindows) {
        # Wine maps the Linux root to Z:. Keep the same restricted search flags
        # as the native loader probe below.
        $paths = @($topDlls | ForEach-Object { 'Z:' + $_.FullName.Replace('/', '\') })
        & wine $env:KEPHAL_DLL_PROBE @paths
        if ($LASTEXITCODE -ne 0) { throw "Wine DLL load check failed ($LASTEXITCODE)" }
        return
    }

    # Run LoadLibraryExW in an isolated child host with PATH stripped to System32
    # so zero DLL handles remain locked in the packaging process afterward.
    $psExe = (Get-Process -Id $PID).Path
    $probe = @'
$ErrorActionPreference = 'Stop'
$dir = $env:KEPHAL_VERIFY_DLL_DIR
$env:PATH = "$env:SystemRoot\System32;$env:SystemRoot"
$cs = @"
using System;
using System.Runtime.InteropServices;

public static class KephalPeLoader {
    public const uint LOAD_LIBRARY_SEARCH_DLL_LOAD_DIR = 0x00000100;
    public const uint LOAD_LIBRARY_SEARCH_SYSTEM32     = 0x00000800;

    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    public static extern IntPtr LoadLibraryExW(string lpFileName, IntPtr hFile, uint dwFlags);

    [DllImport("kernel32.dll", SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    public static extern bool FreeLibrary(IntPtr hModule);
}
"@
Add-Type -TypeDefinition $cs
$flags = [KephalPeLoader]::LOAD_LIBRARY_SEARCH_DLL_LOAD_DIR -bor [KephalPeLoader]::LOAD_LIBRARY_SEARCH_SYSTEM32
$failures = [Collections.Generic.List[string]]::new()
$loaded = [Collections.Generic.List[IntPtr]]::new()
try {
    foreach ($dll in (Get-ChildItem -LiteralPath $dir -Filter '*.dll' -File | Sort-Object Name)) {
        $handle = [KephalPeLoader]::LoadLibraryExW($dll.FullName, [IntPtr]::Zero, $flags)
        if ($handle -eq [IntPtr]::Zero) {
            $err = [Runtime.InteropServices.Marshal]::GetLastWin32Error()
            $failures.Add("$($dll.Name) (Win32 error $err)")
        } else {
            $loaded.Add($handle)
        }
    }
} finally {
    for ($i = $loaded.Count - 1; $i -ge 0; $i--) {
        $null = [KephalPeLoader]::FreeLibrary($loaded[$i])
    }
}
if ($failures.Count -gt 0) {
    $details = $failures -join "`n  - "
    Write-Error "Windows OS loader failed to load bundled DLL(s) using only bundle dir + System32:`n  - $details"
    exit 1
}
'@
    $encoded = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($probe))
    $prevDir = $env:KEPHAL_VERIFY_DLL_DIR
    $prevEap = $ErrorActionPreference
    $env:KEPHAL_VERIFY_DLL_DIR = $bundleFull
    try {
        $ErrorActionPreference = 'Continue'
        $output = & $psExe -NoProfile -NonInteractive -EncodedCommand $encoded 2>&1
        $exitCode = $LASTEXITCODE
    } finally {
        $ErrorActionPreference = $prevEap
        if ($null -eq $prevDir) {
            Remove-Item Env:KEPHAL_VERIFY_DLL_DIR -ErrorAction SilentlyContinue
        } else {
            $env:KEPHAL_VERIFY_DLL_DIR = $prevDir
        }
    }
    if ($exitCode -ne 0) {
        $text = ($output | Out-String).Trim()
        throw $(if ($text) { $text } else { "Windows OS loader verification failed with exit code $exitCode" })
    }
}

function Assert-KephalBundleDlls {
    [CmdletBinding()]
    param(
        [string]$BundleDirectory = '',
        [string]$FilePath = '',
        [switch]$VerifyLoad
    )

    if (-not $BundleDirectory -and -not $FilePath) {
        throw 'Specify -BundleDirectory or -FilePath.'
    }

    $targets = [Collections.Generic.List[hashtable]]::new()
    if ($FilePath) {
        $resolvedFile = (Resolve-Path -LiteralPath $FilePath).Path
        $targets.Add(@{
            Path        = $resolvedFile
            DisplayName = [IO.Path]::GetFileName($resolvedFile)
            SearchDir   = [IO.Path]::GetDirectoryName($resolvedFile)
            RequireSystemOnly = $true
        })
    }
    if ($BundleDirectory) {
        $bundleFull = (Resolve-Path -LiteralPath $BundleDirectory).Path
        $files = Get-ChildItem -LiteralPath $bundleFull -Recurse -File | Where-Object { $_.Extension -in @('.exe', '.dll') }
        foreach ($f in $files) {
            $rel = $f.FullName.Substring($bundleFull.Length).TrimStart('\', '/')
            $targets.Add(@{
                Path        = $f.FullName
                DisplayName = $rel
                SearchDir   = $f.DirectoryName
                RequireSystemOnly = $false
            })
        }
    }

    $missing = [Collections.Generic.List[string]]::new()
    foreach ($target in $targets) {
        $imports = Get-PeImportedDlls -Path $target.Path
        foreach ($dllName in $imports) {
            if (-not $target.RequireSystemOnly) {
                if (Find-KephalDll $target.SearchDir $dllName) {
                    continue
                }
            }
            if (Test-WindowsSystemDll -DllName $dllName) {
                continue
            }
            $missing.Add("$($target.DisplayName) -> $dllName")
        }
    }

    if ($missing.Count -gt 0) {
        $details = ($missing | Sort-Object -Unique) -join "`n  - "
        throw "Windows DLL verification failed; unresolved runtime DLL dependency(ies):`n  - $details"
    }

    if ($VerifyLoad -and $BundleDirectory) {
        Test-WindowsDllLoadsCleanly -BundleDirectory $BundleDirectory
    }
}

if ($VerifyFile -or $VerifyDirectory) {
    $ErrorActionPreference = 'Stop'
    Assert-KephalBundleDlls -BundleDirectory $VerifyDirectory -FilePath $VerifyFile -VerifyLoad:$VerifyLoad
    Write-Host "Windows DLL verification passed."
}
