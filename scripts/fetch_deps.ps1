# Fetches official Windows x64 SDL3 (3.4.22) and SDL3_shadercross into third_party/
# Requires GitHub CLI (`gh`) on PATH.
param(
    [string]$SdlVersion = "3.4.22"
)

$ErrorActionPreference = "Stop"
$ProgressPreference = "SilentlyContinue"

$Root = Split-Path -Parent $PSScriptRoot
$ThirdParty = Join-Path $Root "third_party"
$Downloads = Join-Path $ThirdParty "downloads"

New-Item -ItemType Directory -Force $Downloads | Out-Null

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

Remove-Item -Recurse -Force $Downloads
Write-Host "[Gamique] Dependencies ready in $ThirdParty"
