# Fetches official Windows x64 SDL3 (3.4.22), SDL3_shadercross, Box2D v3.2.0, and Jolt Physics v5.7.0 into third_party/
# Requires GitHub CLI (`gh`) on PATH (or curl/Invoke-WebRequest for source archives).
param(
    [string]$SdlVersion = "3.4.22",
    [string]$Box2dVersion = "3.2.0",
    [string]$JoltVersion = "5.7.0",
    [switch]$SkipSdl,
    [switch]$SkipPhysics
)

$ErrorActionPreference = "Stop"
$ProgressPreference = "SilentlyContinue"

$Root = Split-Path -Parent $PSScriptRoot
$ThirdParty = Join-Path $Root "third_party"
$Downloads = Join-Path $ThirdParty "downloads"

New-Item -ItemType Directory -Force $Downloads | Out-Null

if (-not $SkipSdl) {
    Write-Host "[Gamique] Downloading SDL3 $SdlVersion (mingw devel)..."
    gh release download "release-$SdlVersion" `
        --repo libsdl-org/SDL `
        --pattern "SDL3-devel-$SdlVersion-mingw.zip" `
        --dir $Downloads `
        --clobber

    Write-Host "[Gamique] Extracting SDL3 $SdlVersion..."
    Expand-Archive -Force `
        (Join-Path $Downloads "SDL3-devel-$SdlVersion-mingw.zip") `
        -DestinationPath $ThirdParty

    Write-Host "[Gamique] Finding latest successful main build of SDL3_shadercross..."
    $RunId = gh run list `
        --repo libsdl-org/SDL_shadercross `
        --branch main `
        --event push `
        --status success `
        --limit 1 `
        --json databaseId `
        --jq '.[0].databaseId'

    if ($RunId) {
        $ScDir = Join-Path $ThirdParty "SDL3_shadercross"
        New-Item -ItemType Directory -Force $ScDir | Out-Null
        Write-Host "[Gamique] Downloading SDL3_shadercross-mingw64 (run $RunId)..."
        gh run download $RunId `
            --repo libsdl-org/SDL_shadercross `
            --name SDL3_shadercross-mingw64 `
            --dir $ScDir

        Get-ChildItem $ScDir -Filter "*.tar.gz" | ForEach-Object {
            tar -xzf $_.FullName -C $ScDir
            Remove-Item $_.FullName -Force
        }
    }
}

if (-not $SkipPhysics) {
    Write-Host "[Gamique] Downloading Box2D v$Box2dVersion..."
    $Box2dArchive = Join-Path $Downloads "box2d-$Box2dVersion.tar.gz"
    Invoke-WebRequest -Uri "https://github.com/erincatto/box2d/archive/refs/tags/v$Box2dVersion.tar.gz" -OutFile $Box2dArchive
    tar -xzf $Box2dArchive -C $ThirdParty

    Write-Host "[Gamique] Downloading Jolt Physics v$JoltVersion..."
    $JoltArchive = Join-Path $Downloads "JoltPhysics-$JoltVersion.tar.gz"
    Invoke-WebRequest -Uri "https://github.com/jrouwe/JoltPhysics/archive/refs/tags/v$JoltVersion.tar.gz" -OutFile $JoltArchive
    tar -xzf $JoltArchive -C $ThirdParty
}

Remove-Item -Recurse -Force $Downloads
Write-Host "[Gamique] Dependencies ready in $ThirdParty"
