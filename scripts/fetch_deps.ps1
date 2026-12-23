# Fetches official Windows x64 SDL3 (3.4.22), SDL3_shadercross, DXC (dxcompiler.dll/dxil.dll), Box2D v3.2.0, Jolt Physics v5.7.0, and optional Tracy into third_party/
# Requires GitHub CLI (`gh`) on PATH (or curl/Invoke-WebRequest for source archives).
param(
    [string]$SdlVersion = "3.4.22",
    [string]$DxcTag = "",
    [string]$Box2dVersion = "3.2.0",
    [string]$JoltVersion = "5.7.0",
    [string]$TracyVersion = "0.11.1",
    [switch]$SkipSdl,
    [switch]$SkipDxc,
    [switch]$SkipPhysics,
    [switch]$IncludeTracy
)

$ErrorActionPreference = "Stop"
$ProgressPreference = "SilentlyContinue"

function Invoke-Native {
    param(
        [Parameter(Mandatory = $true)][string]$Command,
        [Parameter(ValueFromRemainingArguments = $true)][string[]]$Arguments
    )
    & $Command @Arguments
    if ($LASTEXITCODE -ne 0) {
        throw "External command failed (exit code $LASTEXITCODE): $Command $($Arguments -join ' ')"
    }
}

$Root = Split-Path -Parent $PSScriptRoot
$ThirdParty = Join-Path $Root "third_party"
$Downloads = Join-Path $ThirdParty "downloads"

New-Item -ItemType Directory -Force $Downloads | Out-Null

if (-not $SkipSdl) {
    Write-Host "[Gamique] Downloading SDL3 $SdlVersion (mingw devel)..."
    Invoke-Native gh release download "release-$SdlVersion" `
        --repo libsdl-org/SDL `
        --pattern "SDL3-devel-$SdlVersion-mingw.zip" `
        --dir $Downloads `
        --clobber

    Write-Host "[Gamique] Extracting SDL3 $SdlVersion..."
    Expand-Archive -Force `
        (Join-Path $Downloads "SDL3-devel-$SdlVersion-mingw.zip") `
        -DestinationPath $ThirdParty

    Write-Host "[Gamique] Finding latest successful main build of SDL3_shadercross..."
    $RunId = (& gh run list `
        --repo libsdl-org/SDL_shadercross `
        --branch main `
        --event push `
        --status success `
        --limit 1 `
        --json databaseId `
        --jq '.[0].databaseId')
    if ($LASTEXITCODE -ne 0) {
        throw "gh run list failed with exit code $LASTEXITCODE"
    }
    $RunId = ($RunId | Out-String).Trim()
    if (-not $RunId) {
        throw "Failed to locate a successful SDL3_shadercross main branch run"
    }

    $ScDir = Join-Path $ThirdParty "SDL3_shadercross"
    New-Item -ItemType Directory -Force $ScDir | Out-Null
    Write-Host "[Gamique] Downloading SDL3_shadercross-mingw64 (run $RunId)..."
    Invoke-Native gh run download $RunId `
        --repo libsdl-org/SDL_shadercross `
        --name SDL3_shadercross-mingw64 `
        --dir $ScDir

    Get-ChildItem $ScDir -Filter "*.tar.gz" | ForEach-Object {
        Invoke-Native tar -xzf $_.FullName -C $ScDir
        Remove-Item $_.FullName -Force
    }

    if (-not $SkipDxc) {
        $DxcDir = Join-Path $ThirdParty "dxc"
        New-Item -ItemType Directory -Force $DxcDir | Out-Null
        $DxcDownloads = Join-Path $Downloads "dxc"
        New-Item -ItemType Directory -Force $DxcDownloads | Out-Null

        Write-Host "[Gamique] Downloading DirectX Shader Compiler (DXC)..."
        if ($DxcTag) {
            Invoke-Native gh release download $DxcTag `
                --repo microsoft/DirectXShaderCompiler `
                --pattern "dxc_*.zip" `
                --dir $DxcDownloads `
                --clobber
        } else {
            Invoke-Native gh release download `
                --repo microsoft/DirectXShaderCompiler `
                --pattern "dxc_*.zip" `
                --dir $DxcDownloads `
                --clobber
        }

        $DxcZip = Get-ChildItem $DxcDownloads -Filter "dxc_*.zip" | Select-Object -First 1
        if (-not $DxcZip) {
            throw "Failed to locate downloaded dxc_*.zip archive in $DxcDownloads"
        }

        Write-Host "[Gamique] Extracting $($DxcZip.Name) into $DxcDir..."
        Expand-Archive -Force $DxcZip.FullName -DestinationPath $DxcDir

        $DxcBinX64 = Join-Path $DxcDir "bin\x64"
        $ScRoot = Join-Path $ThirdParty "SDL3_shadercross"
        if ((Test-Path $DxcBinX64) -and (Test-Path $ScRoot)) {
            Get-ChildItem $ScRoot -Directory | ForEach-Object {
                $ScBin = Join-Path $_.FullName "bin"
                if (Test-Path $ScBin) {
                    foreach ($dll in @("dxcompiler.dll", "dxil.dll")) {
                        $srcDll = Join-Path $DxcBinX64 $dll
                        if (Test-Path $srcDll) {
                            Copy-Item -Force $srcDll (Join-Path $ScBin $dll)
                        }
                    }
                }
            }
        }
    }
}

if (-not $SkipPhysics) {
    Write-Host "[Gamique] Downloading Box2D v$Box2dVersion..."
    $Box2dArchive = Join-Path $Downloads "box2d-$Box2dVersion.tar.gz"
    Invoke-WebRequest -Uri "https://github.com/erincatto/box2d/archive/refs/tags/v$Box2dVersion.tar.gz" -OutFile $Box2dArchive
    Invoke-Native tar -xzf $Box2dArchive -C $ThirdParty

    Write-Host "[Gamique] Downloading Jolt Physics v$JoltVersion..."
    $JoltArchive = Join-Path $Downloads "JoltPhysics-$JoltVersion.tar.gz"
    Invoke-WebRequest -Uri "https://github.com/jrouwe/JoltPhysics/archive/refs/tags/v$JoltVersion.tar.gz" -OutFile $JoltArchive
    Invoke-Native tar -xzf $JoltArchive -C $ThirdParty
}

if ($IncludeTracy) {
    Write-Host "[Gamique] Downloading Tracy Profiler v$TracyVersion..."
    $TracyArchive = Join-Path $Downloads "tracy-$TracyVersion.tar.gz"
    Invoke-WebRequest -Uri "https://github.com/wolfpld/tracy/archive/refs/tags/v$TracyVersion.tar.gz" -OutFile $TracyArchive
    Invoke-Native tar -xzf $TracyArchive -C $ThirdParty
}

Remove-Item -Recurse -Force $Downloads
Write-Host "[Gamique] Dependencies ready in $ThirdParty"
