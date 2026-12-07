param(
    [Parameter(Mandatory=$true)][string]$FreeTypePrefix,
    [string]$VulkanInclude = "$env:VULKAN_SDK\Include"
)
$ErrorActionPreference = 'Stop'
$root = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path
$prefix = (Resolve-Path $FreeTypePrefix).Path
$env:RYN_VULKAN_INCLUDE = (Resolve-Path $VulkanInclude).Path
$temporary = Join-Path ([IO.Path]::GetTempPath()) ("kephal-zui-" + [guid]::NewGuid())
Push-Location $root
try {
    Push-Location internal/zui
    try {
        $ftArgs = @()
        if (!$env:RYN_FREETYPE) { $ftArgs += "-Dfreetype-import-lib=$prefix/lib/libfreetype.dll.a" }
        zig build @ftArgs -Dtarget=x86_64-windows-gnu -Doptimize=ReleaseSafe --search-prefix $prefix
        if ($LASTEXITCODE) { throw 'zui library build failed' }
    } finally { Pop-Location }
    $module = go list -m -f '{{.Dir}}' github.com/egoist/mygo
    if ($LASTEXITCODE) { throw 'MyGo module lookup failed' }
    $null = New-Item -ItemType Directory $temporary
    $mygo = Join-Path $temporary 'mygo'
    Copy-Item -Recurse $module $mygo
    $ui = Join-Path $mygo 'ui'
    (Get-Item "$ui/gpu_windows.go").IsReadOnly = $false
    $window = Join-Path $ui 'window.go'
    (Get-Item $window).IsReadOnly = $false
    $attach = 'h.gpu, h.gpuSince = r, time.Now()'
    $windowSource = [IO.File]::ReadAllText($window).Replace($attach, "$attach`n    if z, ok := r.(*zuiRenderer); ok { z.refreshRate = h.conn.Surface.RefreshRate }")
    [IO.File]::WriteAllText($window, $windowSource)
    Copy-Item internal/zui/host/gpu_windows.go.in "$ui/gpu_windows.go" -Force
    Copy-Item internal/zui/host/damage.go.in "$ui/zui_damage_windows.go"
    Copy-Item internal/zui/host/renderer.go.in "$ui/zui_renderer_windows.go"
    Copy-Item internal/zui/host/scene.go.in "$ui/zui_scene_windows.go"
    $modfile = Join-Path $temporary 'gui.mod'
    Copy-Item go.mod $modfile
    Copy-Item go.sum "$temporary/gui.sum"
    go mod edit -modfile $modfile -replace "github.com/egoist/mygo=$mygo"
    if ($LASTEXITCODE) { throw 'App module setup failed' }
    $null = New-Item -Force -ItemType Directory bin
    go build -modfile $modfile -ldflags '-H windowsgui' -o bin/kephal-zui.exe ./cmd/kephal
    if ($LASTEXITCODE) { throw 'Kephal build failed' }
    Copy-Item internal/zui/zig-out/bin/akivli_zui.dll bin/ -Force
    # Keep FreeType and its transitive DLL dependencies beside the renderer.
    # A static RYN_FREETYPE distribution has no runtime DLLs.
    if (!$env:RYN_FREETYPE) {
        $queue = [Collections.Generic.Queue[string]]::new()
        $queue.Enqueue((Resolve-Path bin/akivli_zui.dll).Path)
        $seen = @{}
        while ($queue.Count) {
            $image = $queue.Dequeue()
            foreach ($line in (objdump -p $image)) {
                if ($line -notmatch 'DLL Name:\s*(\S+)') { continue }
                $name = $Matches[1]
                $source = Join-Path "$prefix/bin" $name
                if ($seen[$name] -or !(Test-Path $source)) { continue }
                $seen[$name] = $true
                Copy-Item $source bin/ -Force
                $queue.Enqueue($source)
            }
            if ($LASTEXITCODE) { throw "Reading DLL imports failed for $image" }
        }
    }
} finally {
    Pop-Location
    if (Test-Path $temporary) { Remove-Item -Recurse -Force $temporary }
}
