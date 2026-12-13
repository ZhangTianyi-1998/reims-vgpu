[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$BuildRoot,
    [Parameter(Mandatory)][uri]$ServerUrl,
    [Parameter(Mandatory)][ValidatePattern('^reims-go/reims-vgpu$')][string]$Repository,
    [Parameter(Mandatory)][ValidatePattern('^[0-9a-f]{40}$')][string]$RuntimeCommit,
    [Parameter(Mandatory)][ValidatePattern('^[0-9a-f]{40}$')][string]$PackagingCommit,
    [ValidatePattern('^[1-9][0-9]*-[1-9][0-9]*$')][string]$ResumeFrom
)

$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $true

function Get-PathBelow([string]$Root, [string]$RelativePath) {
    if (-not $Root) { throw "Missing runner toolchain path for $RelativePath" }
    $path = Join-Path $Root $RelativePath
    if (-not (Test-Path -LiteralPath $path -PathType Leaf)) { throw "Missing runner tool: $path" }
    return $path
}

function Checkout-Commit([string]$Directory, [string]$Url, [string]$Commit, [string]$MirrorDir = '') {
    git init --quiet $Directory
    git -C $Directory config --local core.autocrlf false
    git -C $Directory remote add origin $Url
    $fetchSource = if ($MirrorDir) { 'file:///' + $MirrorDir.Replace('\', '/') } else { 'origin' }
    git -C $Directory fetch --quiet --depth=1 $fetchSource $Commit
    git -C $Directory checkout --quiet --detach FETCH_HEAD
    if ((git -C $Directory rev-parse HEAD) -cne $Commit) {
        throw "Unexpected checkout commit for $Url"
    }
}

function Sync-SourceMirror([string]$MirrorDir, [string]$RemoteUrl, [string]$Commit) {
    if (-not $MirrorDir -or -not (Test-Path -LiteralPath $MirrorDir -PathType Container)) {
        return $false
    }
    $PSNativeCommandUseErrorActionPreference = $false
    try {
        git --git-dir=$MirrorDir config uploadpack.allowAnySHA1InWant true 2>$null
        $objType = (git --git-dir=$MirrorDir cat-file -t $Commit 2>$null)
        if ($LASTEXITCODE -eq 0 -and $objType -eq 'commit') {
            return $true
        }
        Write-Host "Refreshing runner Git mirror $(Split-Path -Leaf $MirrorDir) for $($Commit.Substring(0, 7))"
        git --git-dir=$MirrorDir fetch --quiet $RemoteUrl "${Commit}:refs/cache/$Commit" 2>$null
        if ($LASTEXITCODE -ne 0) {
            git --git-dir=$MirrorDir fetch --quiet $RemoteUrl '+refs/heads/*:refs/heads/*' '+refs/tags/*:refs/tags/*' 2>$null
        }
        $objType = (git --git-dir=$MirrorDir cat-file -t $Commit 2>$null)
        return ($LASTEXITCODE -eq 0 -and $objType -eq 'commit')
    } finally {
        $PSNativeCommandUseErrorActionPreference = $true
    }
}

function Resolve-Wire2ComponentCache([string]$RuntimeRepoDir, [string]$CacheRoot, [string]$ServerBase) {
    if (-not $CacheRoot) { return '' }
    $featuresFile = Join-Path $RuntimeRepoDir 'reims-go-runtime.json'
    if (-not (Test-Path -LiteralPath $featuresFile -PathType Leaf)) { return '' }
    $features = Get-Content -Raw -LiteralPath $featuresFile | ConvertFrom-Json
    $pin = $features.wire2_component
    if (-not $pin) { return '' }
    $commit = [string]$pin.full_commit
    if ($commit -cnotmatch '^[0-9a-f]{40}$') { throw 'Invalid wire-2 component commit in reims-go-runtime.json' }
    $id = $commit.Substring(0, 7)
    $wire2Dir = Join-Path (Join-Path $CacheRoot 'wire2-components') $commit
    New-Item -ItemType Directory -Force -Path $wire2Dir | Out-Null
    $registry = "$ServerBase/api/packages/reims-go/generic/windows-wire2-components/$commit"
    $archives = [ordered]@{
        runtime      = "reims-runtime-win-x64-$id.tar.zst"
        source       = "reims-runtime-src-$id.tar.zst"
        msys2_source = "reims-runtime-msys2-src-$id.tar.zst"
    }
    foreach ($key in $archives.Keys) {
        $name = $archives[$key]
        $expected = [string]$pin.sha256.$key
        if ($expected -cnotmatch '^[0-9a-f]{64}$') { throw "Missing wire-2 component hash for $name" }
        $dest = Join-Path $wire2Dir $name
        $valid = $false
        if (Test-Path -LiteralPath $dest -PathType Leaf) {
            $got = (Get-FileHash -Algorithm SHA256 -LiteralPath $dest).Hash.ToLowerInvariant()
            if ($got -ceq $expected) { $valid = $true }
        }
        if (-not $valid) {
            Write-Host "Populating runner wire-2 cache for $name"
            $tmpFile = "$dest.tmp.$PID"
            if (Test-Path -LiteralPath $tmpFile) { Remove-Item -Force -LiteralPath $tmpFile }
            Invoke-WebRequest -Uri "$registry/$name" -OutFile $tmpFile
            $got = (Get-FileHash -Algorithm SHA256 -LiteralPath $tmpFile).Hash.ToLowerInvariant()
            if ($got -cne $expected) {
                Remove-Item -Force -LiteralPath $tmpFile
                throw "Wire-2 component checksum mismatch while caching $name"
            }
            Move-Item -Force -LiteralPath $tmpFile -Destination $dest
        }
    }
    Write-Host "Using runner wire-2 component cache for $id"
    return $wire2Dir
}

if ($ServerUrl.Scheme -ne 'https' -or $ServerUrl.UserInfo -or $ServerUrl.Query -or $ServerUrl.Fragment) {
    throw 'The preview build requires the HTTPS URL of the Gitea instance'
}
if (-not $env:REIMS_RUNTIME_RUSTUP_HOME -or
    -not (Test-Path -LiteralPath $env:REIMS_RUNTIME_RUSTUP_HOME -PathType Container)) {
    throw 'REIMS_RUNTIME_RUSTUP_HOME must point to the runner Rustup toolchains'
}

$msys2 = $env:REIMS_RUNTIME_MSYS2
$bash = Get-PathBelow $msys2 'usr/bin/bash.exe'
. (Join-Path $PSScriptRoot 'runtime-zstd.ps1')
$zstd = Resolve-Zstd -Msys2 $msys2
$null = Get-PathBelow $msys2 'clang64/bin/clang.exe'
$null = Get-PathBelow $env:REIMS_RUNTIME_RUSTUP_BIN 'rustup.exe'
$null = Get-PathBelow $env:REIMS_RUNTIME_RUSTUP_BIN 'cargo.exe'
$server = $ServerUrl.AbsoluteUri.TrimEnd('/')
$toolchainRoot = Split-Path -Parent $env:REIMS_RUNTIME_RUSTUP_HOME
$runnerRoot = if ($toolchainRoot) { Split-Path -Parent $toolchainRoot } else { '' }
$sourceCacheRoot = if ($toolchainRoot) { Join-Path $toolchainRoot 'source-cache' } else { '' }
$runnerCacheRoot = if ($env:REIMS_RUNTIME_CACHE_DIR) {
    $env:REIMS_RUNTIME_CACHE_DIR
} elseif ($runnerRoot) {
    Join-Path $runnerRoot 'cache'
} else {
    ''
}
$hasRunnerCache = [bool]($runnerCacheRoot -and (Test-Path -LiteralPath $runnerCacheRoot -PathType Container))
$cacheToolsDir = if ($env:REIMS_RUNTIME_CACHE_TOOLS) {
    $env:REIMS_RUNTIME_CACHE_TOOLS
} elseif ($toolchainRoot) {
    Join-Path $toolchainRoot 'cache-tools'
} else {
    ''
}
$sccacheExe = if ($cacheToolsDir) { Join-Path $cacheToolsDir 'sccache.exe' } else { '' }
$hasSccache = [bool]($sccacheExe -and (Test-Path -LiteralPath $sccacheExe -PathType Leaf))
$ccacheExe = if ($cacheToolsDir) { Join-Path $cacheToolsDir 'ccache.exe' } else { '' }
$hasCcache = [bool]($ccacheExe -and (Test-Path -LiteralPath $ccacheExe -PathType Leaf))

$runtimeRepo = Join-Path $BuildRoot 'runtime'
$utilRepo = Join-Path $BuildRoot 'reims-util'
$metalRepo = Join-Path $BuildRoot 'metal2vulkan'
$cargoInstallRoot = Join-Path $BuildRoot 'cargo'
$cargoHome = if ($hasRunnerCache) { Join-Path $runnerCacheRoot 'cargo' } else { $cargoInstallRoot }
$dataHome = Join-Path $BuildRoot 'data'
$cacheHome = Join-Path $BuildRoot 'cache'
$outDir = Join-Path $BuildRoot 'releases'

$env:PATH = "$env:REIMS_RUNTIME_RUSTUP_BIN;$env:PATH"
$env:CARGO_HOME = $cargoHome
$env:CARGO_INSTALL_ROOT = $cargoInstallRoot
$env:RUSTUP_HOME = $env:REIMS_RUNTIME_RUSTUP_HOME
$env:XDG_DATA_HOME = $dataHome
$env:XDG_CACHE_HOME = $cacheHome
$env:REIMS_INSTALL_SKIP_HOST_CHECKS = '1'
$env:REIMS_INSTALL_SKIP_ARM64 = '1'
$env:CARGO_NET_GIT_FETCH_WITH_CLI = 'true'
$env:GIT_TERMINAL_PROMPT = '0'

# Override .cargo/config.toml's -Zthreads=0 without mutating the source tree:
# nightly-2026-11-03 x86_64-pc-windows-gnullvm intermittently livelocks at
# rustc process exit under parallel frontend threads.
$env:CARGO_UNSTABLE_PROFILE_RUSTFLAGS = 'true'
$env:CARGO_PROFILE_DEV_RUSTFLAGS = '-Zthreads=1'
$env:CARGO_PROFILE_RELEASE_RUSTFLAGS = '-Zthreads=1'

# Keep the checked-in dependency URLs and pins intact for the source archive.
# Both MSYS2 Git and Cargo's Git subprocesses use the Gitea mirrors.
$gitConfigIndex = [int]$env:GIT_CONFIG_COUNT
[Environment]::SetEnvironmentVariable("GIT_CONFIG_KEY_$gitConfigIndex", "url.$server/reims-go/.insteadOf")
[Environment]::SetEnvironmentVariable("GIT_CONFIG_VALUE_$gitConfigIndex", 'https://github.com/reims-go/')
$gitConfigIndex++
[Environment]::SetEnvironmentVariable("GIT_CONFIG_KEY_$gitConfigIndex", 'core.autocrlf')
[Environment]::SetEnvironmentVariable("GIT_CONFIG_VALUE_$gitConfigIndex", 'false')
$env:GIT_CONFIG_COUNT = [string]($gitConfigIndex + 1)

function Invoke-PreviewPackaging([string]$InputRoot) {
    $patchResult = Join-Path $InputRoot 'patches.json'
    $patches = @((Get-Content -Raw -LiteralPath $patchResult | ConvertFrom-Json).applied)
    # A preview starts a new suspend compatibility family until exact restore
    # compatibility is verified with the project's normal approval process.
    $id = $RuntimeCommit.Substring(0, 7)
    $inputRuntimeRepo = Join-Path $InputRoot 'runtime'
    $wire2CacheDir = if ($hasRunnerCache) {
        Resolve-Wire2ComponentCache -RuntimeRepoDir $inputRuntimeRepo -CacheRoot $runnerCacheRoot -ServerBase $server
    } else {
        ''
    }
    $packageOptions = @{
        ReimsRepo = $inputRuntimeRepo
        RuntimeSourceUrl = "$server/$Repository"
        UtilRepo = (Join-Path $InputRoot 'reims-util')
        Metal2VulkanRepo = (Join-Path $InputRoot 'metal2vulkan')
        CargoHome = (Join-Path $InputRoot 'cargo')
        QemuDir = (Join-Path $InputRoot 'data/reims-ctl/qemu/current')
        Msys2 = $msys2
        OutDir = $outDir
        TempRoot = $BuildRoot
        Channel = 'alpha'
        ReleaseId = $id
        SuspendCompatID = $id
        PackagingCommit = $PackagingCommit
        Patches = $patches
        SkipSymbols = $true
    }
    if ($wire2CacheDir) {
        $packageOptions.Wire2ComponentDirectory = $wire2CacheDir
    }
    # The existing pack and gate scripts check their native subprocess statuses.
    $PSNativeCommandUseErrorActionPreference = $false
    & (Join-Path $PSScriptRoot 'pack-runtime.ps1') @packageOptions

    $gateOptions = @{
        OutDir = $outDir
        Commit = $id
        RequireSlim = $true
        RequiredCapability = 'vm-suspend'
        RequiredSuspendCompatID = $id
        RequiredPackagingCommit = $PackagingCommit
        RuntimeFeaturesFile = (Join-Path $InputRoot 'runtime/reims-go-runtime.json')
        Zstd = $zstd
        AppliedPatches = $patches
        SkipSymbols = $true
    }
    & (Join-Path $PSScriptRoot 'check-runtime-alpha.ps1') @gateOptions
}

if ($ResumeFrom) {
    $volume = [IO.Path]::GetPathRoot((Resolve-Path -LiteralPath $BuildRoot).ProviderPath)
    $previous = Join-Path $volume "rr$ResumeFrom"
    $item = Get-Item -LiteralPath $previous -Force
    if (!$item.PSIsContainer -or ($item.Attributes -band [IO.FileAttributes]::ReparsePoint) -or
        $item.FullName -cne $previous -or $previous -ceq $BuildRoot) {
        throw 'The retained Windows build directory is invalid'
    }
    if ((git -C (Join-Path $previous 'runtime') rev-parse HEAD) -cne $RuntimeCommit) {
        throw 'The retained checkout was built from a different runtime commit'
    }
    $patchTree = 'HEAD:packaging/windows-runtime/patches'
    if ((git -C (Join-Path $previous 'packaging') rev-parse $patchTree) -cne
        (git -C $PSScriptRoot rev-parse $patchTree)) {
        throw 'The retained checkout used a different patch queue'
    }
    Write-Host "Resuming packaging of $RuntimeCommit from $previous"
    Invoke-PreviewPackaging $previous
    return
}

Checkout-Commit $runtimeRepo "$server/$Repository.git" $RuntimeCommit
git -C $runtimeRepo cat-file -e 'HEAD:reims-go-runtime.json'

$qemuMirror = if ($sourceCacheRoot) { Join-Path $sourceCacheRoot 'qemu-reims-vgpu.git' } else { '' }
$qemuTreeLine = (git -C $runtimeRepo ls-tree HEAD vendor/qemu).Trim()
$qemuCommit = if ($qemuTreeLine -match '^160000 commit ([0-9a-f]{40})\tvendor/qemu$') { $Matches[1] } else { '' }
$qemuUrl = (git -C $runtimeRepo config --file .gitmodules --get submodule.vendor/qemu.url).Trim()
if ($qemuCommit -and (Sync-SourceMirror -MirrorDir $qemuMirror -RemoteUrl $qemuUrl -Commit $qemuCommit)) {
    Write-Host "Using runner Git cache for vendor/qemu $($qemuCommit.Substring(0, 7))"
    git -C $runtimeRepo submodule update --init --reference $qemuMirror --dissociate vendor/qemu
} else {
    $PSNativeCommandUseErrorActionPreference = $false
    git -C $runtimeRepo submodule update --init --depth 1 vendor/qemu
    $shallowSubmoduleExit = $LASTEXITCODE
    $PSNativeCommandUseErrorActionPreference = $true
    if ($shallowSubmoduleExit -ne 0) {
        git -C $runtimeRepo submodule update --init vendor/qemu
    }
}

$pins = & (Join-Path $PSScriptRoot 'read-runtime-dependencies.ps1') -RuntimeRepo $runtimeRepo
$utilMirror = if ($sourceCacheRoot) { Join-Path $sourceCacheRoot 'reims-util.git' } else { '' }
$utilMirrorReady = Sync-SourceMirror -MirrorDir $utilMirror -RemoteUrl $pins.Util.Url -Commit $pins.Util.Rev
$metalMirror = if ($sourceCacheRoot) { Join-Path $sourceCacheRoot 'metal2vulkan.git' } else { '' }
$metalMirrorReady = Sync-SourceMirror -MirrorDir $metalMirror -RemoteUrl $pins.Metal.Url -Commit $pins.Metal.Rev

$utilCheckoutMirror = if ($utilMirrorReady) { $utilMirror } else { '' }
$metalCheckoutMirror = if ($metalMirrorReady) { $metalMirror } else { '' }
Checkout-Commit $utilRepo $pins.Util.Url $pins.Util.Rev $utilCheckoutMirror
Checkout-Commit $metalRepo $pins.Metal.Url $pins.Metal.Rev $metalCheckoutMirror

$patchResult = Join-Path $BuildRoot 'patches.json'
$patchArguments = @(
    '-NoProfile', '-File', (Join-Path $PSScriptRoot 'apply-patch-series.ps1'),
    '-ReimsRepo', $runtimeRepo, '-UtilRepo', $utilRepo,
    '-Metal2VulkanRepo', $metalRepo, '-ResultFile', $patchResult
)
# The patch driver probes applicability via Git's deliberate exit status.
& pwsh @patchArguments
New-Item -ItemType Directory -Force -Path $cargoInstallRoot, $cargoHome | Out-Null

if (git -C $metalRepo status --porcelain) {
    $metalPath = $metalRepo.Replace('\', '/')
    $cargoConfig = @"
[patch."$($pins.Metal.Url)"]
metal2vulkan = { path = "$metalPath/crates/metal2vulkan" }
metal2vulkan-runtime = { path = "$metalPath/crates/metal2vulkan-runtime" }
"@
    $buildCargoDir = Join-Path $BuildRoot '.cargo'
    New-Item -ItemType Directory -Force -Path $buildCargoDir | Out-Null
    Set-Content -LiteralPath (Join-Path $buildCargoDir 'config.toml') -Value $cargoConfig -Encoding utf8
}

if ($hasRunnerCache) {
    Write-Host "Using persistent runner CARGO_HOME at $cargoHome (install root $cargoInstallRoot)"
}

$sccacheEnabled = $false
if ($hasRunnerCache -and $hasSccache) {
    $sccacheDir = Join-Path $runnerCacheRoot 'sccache'
    New-Item -ItemType Directory -Force -Path $sccacheDir | Out-Null
    $env:SCCACHE_DIR = $sccacheDir
    if (-not $env:SCCACHE_CACHE_SIZE) { $env:SCCACHE_CACHE_SIZE = '20G' }
    $env:RUSTC_WRAPPER = $sccacheExe
    $PSNativeCommandUseErrorActionPreference = $false
    & $sccacheExe --stop-server *> $null
    $PSNativeCommandUseErrorActionPreference = $true
    & $sccacheExe --start-server | Out-Null
    & $sccacheExe --zero-stats | Out-Null
    $sccacheEnabled = $true
    Write-Host "Using runner sccache at $sccacheDir (max $($env:SCCACHE_CACHE_SIZE))"
}

$ccacheEnabled = $false
$env:REIMS_PREVIEW_CCACHE_BIN = ''
if ($hasRunnerCache -and $hasCcache) {
    $ccacheDir = Join-Path $runnerCacheRoot 'ccache'
    $ccacheBin = Join-Path $BuildRoot 'ccache-bin'
    New-Item -ItemType Directory -Force -Path $ccacheDir, $ccacheBin | Out-Null
    Copy-Item -Force -LiteralPath $ccacheExe -Destination (Join-Path $ccacheBin 'clang.exe')
    Copy-Item -Force -LiteralPath $ccacheExe -Destination (Join-Path $ccacheBin 'clang++.exe')
    Copy-Item -Force -LiteralPath (Get-PathBelow $msys2 'clang64/bin/ninja.exe') -Destination (Join-Path $ccacheBin 'ninja.exe')
    $env:CCACHE_DIR = $ccacheDir
    if (-not $env:CCACHE_MAXSIZE) { $env:CCACHE_MAXSIZE = '10G' }
    $env:CCACHE_BASEDIR = $BuildRoot
    $env:CCACHE_NOHASHDIR = 'true'
    $env:CCACHE_SLOPPINESS = 'file_macro,time_macros,include_file_mtime,include_file_ctime'
    $env:REIMS_PREVIEW_CCACHE_BIN = $ccacheBin
    & $ccacheExe -z | Out-Null
    $ccacheEnabled = $true
    Write-Host "Using runner ccache at $ccacheDir (max $($env:CCACHE_MAXSIZE))"
}

$env:MSYSTEM = 'CLANG64'
$env:CHERE_INVOKING = '1'
$env:MSYS2_PATH_TYPE = 'inherit'
$env:REIMS_PREVIEW_RUNTIME_REPO = $runtimeRepo
$env:REIMS_PREVIEW_TARGET_DIR = Join-Path $BuildRoot 't'
$env:REIMS_PREVIEW_UTIL_REPO = $utilRepo
$env:REIMS_PREVIEW_UTIL_PATCHED = if (git -C $utilRepo status --porcelain) { '1' } else { '0' }
$env:REIMS_PREVIEW_UTIL_CACHE = $utilMirror
$env:REIMS_PREVIEW_UTIL_URL = $pins.Util.Url
$env:REIMS_PREVIEW_UTIL_REV = $pins.Util.Rev
$env:REIMS_PREVIEW_METAL_CACHE = $metalMirror
$env:REIMS_PREVIEW_METAL_URL = $pins.Metal.Url
$env:REIMS_PREVIEW_METAL_REV = $pins.Metal.Rev
$build = @'
set -euo pipefail
cd "$(cygpath -u "$REIMS_PREVIEW_RUNTIME_REPO")"
# The installer adds the dist pkg-config path to a colon-separated MSYS2 list.
export CARGO_TARGET_DIR="$(cygpath -u "$REIMS_PREVIEW_TARGET_DIR")"
if [[ -n "${REIMS_PREVIEW_CCACHE_BIN:-}" ]]; then
    export PATH="$(cygpath -u "$REIMS_PREVIEW_CCACHE_BIN"):$PATH"
fi
# The installer and Cargo use MSYS Git, whose file URLs use a POSIX drive path.
use_git_mirror() {
    local label=$1 raw_cache=$2 url=$3 rev=$4 cache cache_url index
    [[ -n "$raw_cache" ]] || return 0
    if cache="$(cygpath -u "$raw_cache")" && [[ -d "$cache" ]]; then
        cache_url="file://$cache"
        if [[ "$(git --git-dir="$cache" cat-file -t "$rev" 2>/dev/null)" == commit ]] &&
            git ls-remote --exit-code "$cache_url" HEAD >/dev/null 2>&1; then
            index="${GIT_CONFIG_COUNT:-0}"
            export "GIT_CONFIG_KEY_$index=url.$cache_url.insteadOf"
            export "GIT_CONFIG_VALUE_$index=$url"
            export GIT_CONFIG_COUNT=$((index + 1))
            printf 'Using the runner Git cache for %s %s\n' "$label" "$rev"
        fi
    fi
}
use_git_mirror "Metal2Vulkan" "$REIMS_PREVIEW_METAL_CACHE" "$REIMS_PREVIEW_METAL_URL" "$REIMS_PREVIEW_METAL_REV"
use_git_mirror "reims-util" "$REIMS_PREVIEW_UTIL_CACHE" "$REIMS_PREVIEW_UTIL_URL" "$REIMS_PREVIEW_UTIL_REV"
bash scripts/install-ctl.sh --yes
if [[ "$REIMS_PREVIEW_UTIL_PATCHED" == 1 ]]; then
    toolchain="$(sed -n 's/^channel *= *"\([^"]*\)".*/\1/p' rust-toolchain.toml)"
    CC=clang CXX=clang++ AR=llvm-ar cargo +"$toolchain-x86_64-pc-windows-gnullvm" install \
        --locked --force --root "$CARGO_INSTALL_ROOT" --path "$(cygpath -u "$REIMS_PREVIEW_UTIL_REPO")"
fi
'@
try {
    & $bash --login -c $build
} finally {
    $PSNativeCommandUseErrorActionPreference = $false
    if ($sccacheEnabled) {
        Write-Host '==> sccache statistics'
        & $sccacheExe --show-stats
    }
    if ($ccacheEnabled) {
        Write-Host '==> ccache statistics'
        & $ccacheExe -s
    }
    $PSNativeCommandUseErrorActionPreference = $true
}

Invoke-PreviewPackaging $BuildRoot
