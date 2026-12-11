# Downloads the pinned libghostty-vt build (scripts/ghostty-vt.pin) for one
# platform, checks its SHA-256 and returns the path of the file.
# The file goes to bin\ghostty-vt\<platform>-<sha256 prefix>\. A file that is
# already there with the pinned SHA-256 is used again without a download.
# Same behavior as scripts/fetch-ghostty-vt.sh.
param(
    [string]$Platform = 'windows-amd64'
)
$ErrorActionPreference = 'Stop'
$root = (Resolve-Path -LiteralPath (Join-Path $PSScriptRoot '..')).Path
$pin = Join-Path $root 'scripts/ghostty-vt.pin'

$entry = $null
foreach ($line in Get-Content -LiteralPath $pin) {
    $fields = $line.Trim() -split '\s+'
    if ($fields.Count -eq 4 -and $fields[0] -eq $Platform) { $entry = $fields; break }
}
if (-not $entry) { throw "fetch-ghostty-vt: no pin for platform $Platform in $pin" }
$name = $entry[1]
$sha = $entry[2].ToLowerInvariant()
$url = $entry[3]

$dir = Join-Path $root (Join-Path 'bin/ghostty-vt' "$Platform-$($sha.Substring(0, 12))")
$out = Join-Path $dir $name
if ((Test-Path -LiteralPath $out -PathType Leaf) -and
    (Get-FileHash -LiteralPath $out -Algorithm SHA256).Hash.ToLowerInvariant() -eq $sha) {
    return $out
}

$null = New-Item -ItemType Directory -Force -Path $dir
$tmp = "$out.download"
try {
    Invoke-WebRequest -Uri $url -OutFile $tmp -UseBasicParsing
} catch {
    Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue
    throw "fetch-ghostty-vt: download failed: $url ($_)"
}
$got = (Get-FileHash -LiteralPath $tmp -Algorithm SHA256).Hash.ToLowerInvariant()
if ($got -ne $sha) {
    Remove-Item -LiteralPath $tmp -Force
    throw "fetch-ghostty-vt: SHA-256 mismatch for ${url}: expected $sha, got $got"
}
Move-Item -LiteralPath $tmp -Destination $out -Force
return $out
