param(
    [switch]$Dev,
    [switch]$Setup,
    [string]$OutPath,
    [string]$Version = ''
)

$ErrorActionPreference = 'Stop'
$root = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path
if (-not $OutPath) {
    $OutPath = Join-Path $root 'cmd\kephal\resource_windows_amd64.syso'
}
$ico = Join-Path $root 'assets\brand\kephal.ico'
if (-not (Test-Path -LiteralPath $ico)) {
    throw "Missing Windows icon: $ico"
}

$cleanVer = ($Version -replace '^[vV]', '').Trim()
if (-not $cleanVer) { $cleanVer = '0.1.0' }
$verMatch = [regex]::Match($cleanVer, '^(\d+)\.(\d+)(?:\.(\d+))?(?:\.(\d+))?')
$vMajor = if ($verMatch.Success) { [int]$verMatch.Groups[1].Value } else { 0 }
$vMinor = if ($verMatch.Success) { [int]$verMatch.Groups[2].Value } else { 1 }
$vPatch = if ($verMatch.Success -and $verMatch.Groups[3].Success) { [int]$verMatch.Groups[3].Value } else { 0 }
$vBuild = if ($verMatch.Success -and $verMatch.Groups[4].Success) { [int]$verMatch.Groups[4].Value } else { 0 }
$winVerComma = "$vMajor,$vMinor,$vPatch,$vBuild"
$winVerDot   = "$vMajor.$vMinor.$vPatch.$vBuild"
$rcProdVer   = ($cleanVer -replace '["\\]', '')

if ($Setup) {
    if ($Dev) {
        $fileDesc     = 'Kephal Dev Setup'
        $prodName     = 'Kephal Dev'
        $origName     = 'Kephal-Dev-Setup-windows-amd64.exe'
        $intName      = 'kephal-dev-setup'
        $assemblyName = 'Kephal.Setup.Dev'
    } else {
        $fileDesc     = 'Kephal Setup'
        $prodName     = 'Kephal'
        $origName     = 'Kephal-Setup-windows-amd64.exe'
        $intName      = 'kephal-setup'
        $assemblyName = 'Kephal.Setup'
    }
} elseif ($Dev) {
    $fileDesc     = 'Kephal Dev'
    $prodName     = 'Kephal Dev'
    $origName     = 'kephal-dev.exe'
    $intName      = 'kephal-dev'
    $assemblyName = 'Kephal.Desktop.Dev'
} else {
    $fileDesc     = 'Kephal'
    $prodName     = 'Kephal'
    $origName     = 'kephal.exe'
    $intName      = 'kephal'
    $assemblyName = 'Kephal.Desktop'
}

# Build a Win32-compatible .ico where small frames (<=64px) are uncompressed
# 32-bit BGRA DIB BMPs (guaranteed to render in Task Manager / Explorer /
# ExtractIcon across all Windows versions) while larger frames stay PNG.
function Convert-IcoToWin32Compatible {
    param([string]$SrcPath, [string]$DstPath)
    Add-Type -AssemblyName System.Drawing
    $raw = [System.IO.File]::ReadAllBytes($SrcPath)
    $count = [BitConverter]::ToUInt16($raw, 4)
    $frames = New-Object System.Collections.Generic.List[object]

    for ($i = 0; $i -lt $count; $i++) {
        $offEntry = 6 + $i * 16
        $w = [int]$raw[$offEntry]
        $h = [int]$raw[$offEntry + 1]
        $size = [BitConverter]::ToUInt32($raw, $offEntry + 8)
        $imgOff = [BitConverter]::ToUInt32($raw, $offEntry + 12)
        $chunk = New-Object byte[] $size
        [Array]::Copy($raw, [int]$imgOff, $chunk, 0, [int]$size)

        $isPng = ($chunk.Length -ge 4 -and $chunk[0] -eq 0x89 -and $chunk[1] -eq 0x50 -and $chunk[2] -eq 0x4E -and $chunk[3] -eq 0x47)
        $pw = if ($w -eq 0) { 256 } else { $w }
        $ph = if ($h -eq 0) { 256 } else { $h }

        if ($isPng -and $pw -le 64 -and $ph -le 64) {
            $ms = New-Object System.IO.MemoryStream(,$chunk)
            $bmp = New-Object System.Drawing.Bitmap($ms)
            try {
                $bw = $bmp.Width
                $bh = $bmp.Height
                $xorBytes = $bw * $bh * 4
                $andStride = [int]([math]::Floor(($bw + 31) / 32) * 4)
                $andBytes = $andStride * $bh
                $dib = New-Object byte[] (40 + $xorBytes + $andBytes)
                # BITMAPINFOHEADER (40 bytes)
                [Array]::Copy([BitConverter]::GetBytes([int32]40), 0, $dib, 0, 4)
                [Array]::Copy([BitConverter]::GetBytes([int32]$bw), 0, $dib, 4, 4)
                [Array]::Copy([BitConverter]::GetBytes([int32]($bh * 2)), 0, $dib, 8, 4)
                [Array]::Copy([BitConverter]::GetBytes([uint16]1), 0, $dib, 12, 2)
                [Array]::Copy([BitConverter]::GetBytes([uint16]32), 0, $dib, 14, 2)
                [Array]::Copy([BitConverter]::GetBytes([uint32]0), 0, $dib, 16, 4)
                [Array]::Copy([BitConverter]::GetBytes([uint32]($xorBytes + $andBytes)), 0, $dib, 20, 4)

                # Bottom-up BGRA XOR bitmap + 1bpp AND mask
                $andBase = 40 + $xorBytes
                for ($y = 0; $y -lt $bh; $y++) {
                    $srcY = $bh - 1 - $y
                    $rowOff = 40 + $y * $bw * 4
                    $maskRowOff = $andBase + $y * $andStride
                    for ($x = 0; $x -lt $bw; $x++) {
                        $c = $bmp.GetPixel($x, $srcY)
                        $p = $rowOff + $x * 4
                        $dib[$p]     = $c.B
                        $dib[$p + 1] = $c.G
                        $dib[$p + 2] = $c.R
                        $dib[$p + 3] = $c.A
                        if ($c.A -eq 0) {
                            $dib[$maskRowOff + ($x -shr 3)] = $dib[$maskRowOff + ($x -shr 3)] -bor (0x80 -shr ($x -band 7))
                        }
                    }
                }
                $frames.Add([PSCustomObject]@{ W = [byte]$w; H = [byte]$h; Data = $dib })
            } finally {
                $bmp.Dispose()
                $ms.Dispose()
            }
        } else {
            $frames.Add([PSCustomObject]@{ W = [byte]$w; H = [byte]$h; Data = $chunk })
        }
    }

    $out = New-Object System.IO.MemoryStream
    $bwOut = New-Object System.IO.BinaryWriter($out)
    try {
        $bwOut.Write([uint16]0)
        $bwOut.Write([uint16]1)
        $bwOut.Write([uint16]$frames.Count)
        $dataOffset = 6 + 16 * $frames.Count
        foreach ($f in $frames) {
            $bwOut.Write([byte]$f.W)
            $bwOut.Write([byte]$f.H)
            $bwOut.Write([byte]0)
            $bwOut.Write([byte]0)
            $bwOut.Write([uint16]1)
            $bwOut.Write([uint16]32)
            $bwOut.Write([uint32]$f.Data.Length)
            $bwOut.Write([uint32]$dataOffset)
            $dataOffset += $f.Data.Length
        }
        foreach ($f in $frames) {
            $bwOut.Write($f.Data)
        }
        $bwOut.Flush()
        [System.IO.File]::WriteAllBytes($DstPath, $out.ToArray())
    } finally {
        $bwOut.Dispose()
        $out.Dispose()
    }
}

$tmpPrefix = Join-Path ([System.IO.Path]::GetTempPath()) ("kephal-rsrc-" + [guid]::NewGuid().ToString('N'))
$tmpRc       = "$tmpPrefix.rc"
$tmpIco      = "$tmpPrefix.ico"
$tmpManifest = "$tmpPrefix.manifest"

$manifestContent = @"
<?xml version="1.0" encoding="UTF-8" standalone="yes"?>
<assembly xmlns="urn:schemas-microsoft-com:asm.v1" manifestVersion="1.0">
  <assemblyIdentity type="win32" name="$assemblyName" version="$winVerDot"/>
  <trustInfo xmlns="urn:schemas-microsoft-com:asm.v3">
    <security>
      <requestedPrivileges>
        <requestedExecutionLevel level="asInvoker" uiAccess="false"/>
      </requestedPrivileges>
    </security>
  </trustInfo>
  <compatibility xmlns="urn:schemas-microsoft-com:compatibility.v1">
    <application>
      <supportedOS Id="{e2011457-1546-43c5-a5fe-008deee3d3f0}"/>
      <supportedOS Id="{35138b9a-5d96-4fbd-8e2d-a2440225f93a}"/>
      <supportedOS Id="{4a2f28e3-53b9-4441-ba9c-d69d4a4a6e38}"/>
      <supportedOS Id="{1f676c76-80e1-4239-95bb-83d0f6d0da78}"/>
      <supportedOS Id="{8e0f7a12-bfb3-4fe8-b9a5-48fd50a15a9a}"/>
    </application>
  </compatibility>
  <application xmlns="urn:schemas-microsoft-com:asm.v3">
    <windowsSettings>
      <dpiAware xmlns="http://schemas.microsoft.com/SMI/2005/WindowsSettings">true/pm</dpiAware>
      <dpiAwareness xmlns="http://schemas.microsoft.com/SMI/2016/WindowsSettings">PerMonitorV2, PerMonitor</dpiAwareness>
    </windowsSettings>
  </application>
  <dependency>
    <dependentAssembly>
      <assemblyIdentity type="win32" name="Microsoft.Windows.Common-Controls" version="6.0.0.0" processorArchitecture="*" publicKeyToken="6595b64144ccf1df" language="*"/>
    </dependentAssembly>
  </dependency>
</assembly>
"@

try {
    Convert-IcoToWin32Compatible -SrcPath $ico -DstPath $tmpIco
    [System.IO.File]::WriteAllText($tmpManifest, $manifestContent, [System.Text.UTF8Encoding]::new($false))

    $icoEscaped      = $tmpIco -replace '\\', '\\\\'
    $manifestEscaped = $tmpManifest -replace '\\', '\\\\'
    $rcContent = @"
#include <winver.h>

1 ICON "$icoEscaped"
1 24 "$manifestEscaped"

VS_VERSION_INFO VERSIONINFO
FILEVERSION     $winVerComma
PRODUCTVERSION  $winVerComma
FILEFLAGSMASK   VS_FFI_FILEFLAGSMASK
FILEFLAGS       0x0L
FILEOS          VOS_NT_WINDOWS32
FILETYPE        VFT_APP
FILESUBTYPE     VFT2_UNKNOWN
BEGIN
    BLOCK "StringFileInfo"
    BEGIN
        BLOCK "040904B0"
        BEGIN
            VALUE "CompanyName",      "Kephal\0"
            VALUE "FileDescription",  "$fileDesc\0"
            VALUE "FileVersion",      "$winVerDot\0"
            VALUE "InternalName",     "$intName\0"
            VALUE "OriginalFilename", "$origName\0"
            VALUE "ProductName",      "$prodName\0"
            VALUE "ProductVersion",   "$rcProdVer\0"
        END
    END
    BLOCK "VarFileInfo"
    BEGIN
        VALUE "Translation", 0x0409, 1200
    END
END
"@
    [System.IO.File]::WriteAllText($tmpRc, $rcContent, [System.Text.UTF8Encoding]::new($false))
    $windres = Get-Command windres -ErrorAction SilentlyContinue
    $windresPath = if ($windres) { $windres.Source } else { $null }
    if (-not $windresPath) {
        foreach ($cand in @(
            'C:\msys64\mingw64\bin\windres.exe',
            'C:\msys64\ucrt64\bin\windres.exe',
            'C:\ProgramData\mingw64\mingw64\bin\windres.exe',
            'C:\Strawberry\c\bin\windres.exe'
        )) {
            if (Test-Path -LiteralPath $cand) {
                $windresPath = $cand
                break
            }
        }
    }
    if (-not $windresPath) {
        throw 'windres not found on PATH (required to compile Windows PE .syso resources)'
    }
    & $windresPath -F pe-x86-64 -O coff -i $tmpRc -o $OutPath
    if ($LASTEXITCODE -ne 0) {
        throw "windres failed with exit code $LASTEXITCODE"
    }
} finally {
    Remove-Item -LiteralPath $tmpRc, $tmpIco, $tmpManifest -ErrorAction SilentlyContinue
}
