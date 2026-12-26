# Fetches official Windows x64 SDL3 (3.4.22), SDL3_shadercross, DXC (dxcompiler.dll/dxil.dll), Box2D v3.2.0, Jolt Physics v5.7.0, and optional Tracy into third_party/
# Requires GitHub CLI (`gh`) on PATH (or curl/Invoke-WebRequest for source archives).
param(
    [string]$SdlVersion = "3.4.22",
    [string]$DxcTag = "v1.10.2611",
    [string]$Box2dVersion = "3.2.0",
    [string]$JoltVersion = "5.7.0",
    [string]$TracyVersion = "0.11.1",
    [string]$SdlSha256 = "",
    [string]$Box2dSha256 = "",
    [string]$JoltSha256 = "",
    [string]$TracySha256 = "",
    [string]$DxcSha256 = "",
    [switch]$SkipSdl,
    [switch]$SkipDxc,
    [switch]$SkipPhysics,
    [switch]$IncludeTracy,
    [switch]$SkipVerify
)

$ErrorActionPreference = "Stop"
$ProgressPreference = "SilentlyContinue"
if ($PSVersionTable.PSVersion.Major -lt 6) {
    [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
}

$PinnedSha256 = @{
    "SDL3-devel-3.4.22-mingw.zip" = "18ae5d4d6fd5ee3d2f1b1333d317f849a3e0ac4dc1c607e2d8adc20a652ad24f"
    "box2d-3.2.0.tar.gz"          = "ffec747b27a2267016f8d0240d658c82d187fb2271fa0f69fcbe53fbc067180d"
    "JoltPhysics-5.7.0.tar.gz"    = "ac6d688a326ee83ecb2e8f26f40675b2db53d53ce15959fc983abc95ebbcc782"
    "tracy-0.11.1.tar.gz"         = "2c11ca816f2b756be2730f86b0092920419f3dabc7a7173829ffd897d91888a1"
}

function Assert-FileSha256 {
    param(
        [Parameter(Mandatory = $true)][string]$Path,
        [Parameter(Mandatory = $true)][string]$Key,
        [string]$ExpectedOverride = ""
    )
    if ($SkipVerify) {
        Write-Host "[Gamique] Skipping SHA-256 verification for $Key (-SkipVerify)."
        return
    }
    $expected = ""
    if ($ExpectedOverride) {
        $expected = $ExpectedOverride.Trim().ToLowerInvariant()
    } elseif ($PinnedSha256.ContainsKey($Key)) {
        $expected = $PinnedSha256[$Key].ToLowerInvariant()
    }
    $actual = (Get-FileHash -Path $Path -Algorithm SHA256).Hash.ToLowerInvariant()
    if ($expected) {
        if ($actual -ne $expected) {
            throw "SHA-256 mismatch for ${Key}: expected $expected, got $actual"
        }
        Write-Host "[Gamique] Verified SHA-256 for $Key"
    } else {
        Write-Warning "[Gamique] No pinned SHA-256 for $Key; computed $actual"
    }
}

function Invoke-Native {
    if ($args.Count -lt 1) {
        throw "Invoke-Native requires a command"
    }
    $cmd = $args[0]
    $rest = if ($args.Count -gt 1) { $args[1..($args.Count - 1)] } else { @() }
    & $cmd @rest
    if ($LASTEXITCODE -ne 0) {
        throw "External command failed (exit code $LASTEXITCODE): $cmd $($rest -join ' ')"
    }
}

$Root = Split-Path -Parent $PSScriptRoot
$ThirdParty = Join-Path $Root "third_party"
$Downloads = Join-Path $ThirdParty "downloads"

New-Item -ItemType Directory -Force $Downloads | Out-Null

if (-not $SkipSdl) {
    $SdlZipName = "SDL3-devel-$SdlVersion-mingw.zip"
    $SdlZipPath = Join-Path $Downloads $SdlZipName
    Write-Host "[Gamique] Downloading SDL3 $SdlVersion (mingw devel)..."
    Invoke-Native gh release download "release-$SdlVersion" `
        --repo libsdl-org/SDL `
        --pattern $SdlZipName `
        --dir $Downloads `
        --clobber
    Assert-FileSha256 -Path $SdlZipPath -Key $SdlZipName -ExpectedOverride $SdlSha256

    Write-Host "[Gamique] Extracting SDL3 $SdlVersion..."
    Expand-Archive -Force $SdlZipPath -DestinationPath $ThirdParty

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
        if ($DxcTag -and $DxcTag -ne "latest") {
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
        Assert-FileSha256 -Path $DxcZip.FullName -Key $DxcZip.Name -ExpectedOverride $DxcSha256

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
    $Box2dKey = "box2d-$Box2dVersion.tar.gz"
    Write-Host "[Gamique] Downloading Box2D v$Box2dVersion..."
    $Box2dArchive = Join-Path $Downloads $Box2dKey
    Invoke-WebRequest -Uri "https://github.com/erincatto/box2d/archive/refs/tags/v$Box2dVersion.tar.gz" -OutFile $Box2dArchive
    Assert-FileSha256 -Path $Box2dArchive -Key $Box2dKey -ExpectedOverride $Box2dSha256
    Invoke-Native tar -xzf $Box2dArchive -C $ThirdParty

    $JoltKey = "JoltPhysics-$JoltVersion.tar.gz"
    Write-Host "[Gamique] Downloading Jolt Physics v$JoltVersion..."
    $JoltArchive = Join-Path $Downloads $JoltKey
    Invoke-WebRequest -Uri "https://github.com/jrouwe/JoltPhysics/archive/refs/tags/v$JoltVersion.tar.gz" -OutFile $JoltArchive
    Assert-FileSha256 -Path $JoltArchive -Key $JoltKey -ExpectedOverride $JoltSha256
    Invoke-Native tar -xzf $JoltArchive -C $ThirdParty
}

if ($IncludeTracy) {
    $TracyKey = "tracy-$TracyVersion.tar.gz"
    Write-Host "[Gamique] Downloading Tracy Profiler v$TracyVersion..."
    $TracyArchive = Join-Path $Downloads $TracyKey
    Invoke-WebRequest -Uri "https://github.com/wolfpld/tracy/archive/refs/tags/v$TracyVersion.tar.gz" -OutFile $TracyArchive
    Assert-FileSha256 -Path $TracyArchive -Key $TracyKey -ExpectedOverride $TracySha256
    Invoke-Native tar -xzf $TracyArchive -C $ThirdParty
}

Remove-Item -Recurse -Force $Downloads
Write-Host "[Gamique] Dependencies ready in $ThirdParty"
