[CmdletBinding()]
param(
    [Parameter(Mandatory)]$Pin,
    [Parameter(Mandatory)][string]$BundleDir,
    [Parameter(Mandatory)][string]$SourceDir,
    [Parameter(Mandatory)][string]$TempRoot,
    [Parameter(Mandatory)][string]$Zstd,
    [string]$ComponentDirectory
)

$ErrorActionPreference = 'Stop'
$commit = [string]$Pin.full_commit
if ($commit -cnotmatch '^[0-9a-f]{40}$') { throw 'Invalid wire-2 component commit' }
$id = $commit.Substring(0, 7)
$archives = [ordered]@{
    runtime = "reims-runtime-win-x64-$id.tar.zst"
    source = "reims-runtime-src-$id.tar.zst"
    msys2_source = "reims-runtime-msys2-src-$id.tar.zst"
}
$registry = "https://git.lzgzxs.xyz/api/packages/reims-go/generic/windows-wire2-components/$commit"
if (!$ComponentDirectory) {
    $downloads = Join-Path $TempRoot "wire2-input-$commit"
    [void][IO.Directory]::CreateDirectory($downloads)
}
$files = @{}
foreach ($key in $archives.Keys) {
    $name = $archives[$key]
    $expected = $Pin.sha256.$key
    if ($expected -cnotmatch '^[0-9a-f]{64}$') { throw "Missing component pin for $name" }
    if ($ComponentDirectory) {
        $file = Join-Path $ComponentDirectory $name
    } else {
        $file = Join-Path $downloads $name
        Invoke-WebRequest -Uri "$registry/$name" -OutFile $file
    }
    if ((Get-FileHash -Algorithm SHA256 -LiteralPath $file).Hash.ToLowerInvariant() -cne $expected) {
        throw "Wire-2 component checksum mismatch for $name"
    }
    $files[$key] = $file
}

$tar = Join-Path $env:SystemRoot 'System32/tar.exe'
$top = "reims-runtime-win-x64-$id"
$runtimeTar = Join-Path $TempRoot "wire2-input-$commit.tar"
& $Zstd -q -f -d $files.runtime -o $runtimeTar
if ($LASTEXITCODE) { throw 'Cannot decompress the pinned wire-2 runtime' }
$members = & $tar -tf $runtimeTar
if ($LASTEXITCODE -or !$members) { throw 'Cannot list the pinned wire-2 runtime' }
foreach ($member in $members) {
    if (($member -cne "$top/" -and !$member.StartsWith("$top/", [StringComparison]::Ordinal)) -or
        $member -match '(^|/)\.\.(/|$)|[:\\]') {
        throw "Unexpected wire-2 archive member: $member"
    }
}
$profile = Join-Path $BundleDir 'compat/wire2'
if (Test-Path -LiteralPath $profile) { throw 'Compatibility payload already staged' }
[void][IO.Directory]::CreateDirectory($profile)
& $tar -xf $runtimeTar -C $profile --strip-components 1
if ($LASTEXITCODE) { throw 'Cannot unpack the wire-2 runtime' }
Remove-Item -LiteralPath $runtimeTar -Force

$manifestFile = Join-Path $profile 'manifest.json'
$manifestHash = (Get-FileHash -Algorithm SHA256 -LiteralPath $manifestFile).Hash.ToLowerInvariant()
if ($manifestHash -cne $Pin.sha256.manifest) { throw 'Wire-2 manifest checksum mismatch' }
$m = Get-Content -Raw -LiteralPath $manifestFile | ConvertFrom-Json
if ($m.full_commit -cne $commit -or $m.commit -cne $id -or $m.platform -cne 'windows-x86_64' -or
    $m.suspend_compat_id -cne $id -or $m.source_package -cne $archives.source -or
    $m.capabilities -contains 'bundled-wire2-rollback-v1') { throw 'Incompatible wire-2 manifest' }
foreach ($rel in @('bin/reims-ctl.exe','bin/reims-util.exe','qemu/bin/qemu-system-x86_64.exe',
                   'qemu/bin/qemu-img.exe','qemu/bin/reims-vgpu-compile.exe')) {
    $got = (Get-FileHash -Algorithm SHA256 -LiteralPath (Join-Path $profile $rel)).Hash.ToLowerInvariant()
    if ($got -cne $m.sha256.$rel) { throw "Wire-2 executable mismatch for $rel" }
}

$source = Join-Path $SourceDir 'compat/wire2'
[void][IO.Directory]::CreateDirectory($source)
foreach ($key in 'source','msys2_source') { Copy-Item -LiteralPath $files[$key] -Destination $source }
[ordered]@{
    full_commit = $commit
    vendor_qemu_commit = $m.vendor_qemu_commit
    metal2vulkan_commit = $m.metal2vulkan_commit
    util_commit = $m.util_commit
    suspend_compat_id = $m.suspend_compat_id
    packaging_commit = $m.packaging_commit
    source_package = "compat/wire2/$($archives.source)"
    msys2_source_package = "compat/wire2/$($archives.msys2_source)"
    sha256 = $Pin.sha256
}
