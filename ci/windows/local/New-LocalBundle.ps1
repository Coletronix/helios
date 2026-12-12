#Requires -Version 7.0
# Assembles a bundle that winboat-devenv's packaging/windows/Install-Helios.ps1
# accepts, from a local Build-Driver.ps1 output and local Mesa builds. Install:
#
#   powershell -ExecutionPolicy Bypass -File <Bundle>\Install-Helios.ps1 -EnableTestSigning -ReplaceViogpudo
#
# (reboot after test-signing is enabled, run again, reboot once more).
param(
    [string]$DriverDir = "C:\hb\out\driver",
    [string]$MesaBuildRoot = "C:\hb\build",
    [string]$PackagingRoot = "C:\hb\src\winboat-devenv\packaging\windows",
    # CLVK is built in clvk-helios CI (artifact clvk-helios-release-<rev>,
    # files/package/clvk.dll). Install-Helios registers it unconditionally.
    [Parameter(Mandatory)][string]$ClvkDll,
    [string]$Bundle = "C:\hb\bundle"
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

if (Test-Path $Bundle) { Remove-Item $Bundle -Recurse -Force }
$payload = Join-Path $Bundle "payload"
New-Item -ItemType Directory -Force (Join-Path $payload "driver"), (Join-Path $payload "mesa\x86"), (Join-Path $payload "opencl"), (Join-Path $payload "loaders\x86"), (Join-Path $Bundle "licenses") | Out-Null

foreach ($script in "Install-Helios.ps1", "Helios-PackageCommon.ps1", "Uninstall-Helios.ps1", "Verify-Helios.ps1") {
    Copy-Item (Join-Path $PackagingRoot $script) $Bundle
}
foreach ($name in "helios_kmd_render.inf", "helios_kmd_render.sys", "helios_kmd_render.cat",
    "helios_umd.dll", "helios_umd12.dll", "helios_umd32.dll", "helios_umd12_32.dll") {
    Copy-Item (Join-Path $DriverDir $name) (Join-Path $payload "driver")
}
Copy-Item (Join-Path $DriverDir "helios-dev-test.cer") $Bundle
if (Test-Path (Join-Path $DriverDir "licenses")) { Copy-Item (Join-Path $DriverDir "licenses\*") (Join-Path $Bundle "licenses") -Recurse }

foreach ($pair in @(@("x64", (Join-Path $payload "mesa")), @("x86", (Join-Path $payload "mesa\x86")))) {
    $build = Join-Path $MesaBuildRoot "mesa-$($pair[0])"
    Copy-Item (Join-Path $build "src\virtio\vulkan\vulkan_virtio.dll") $pair[1]
    Copy-Item (Join-Path $build "src\gallium\targets\wgl\libgallium_wgl.dll") $pair[1]
}
Copy-Item $ClvkDll (Join-Path $payload "opencl\clvk.dll")

# Install-Helios copies these only when Windows has no loader of its own; current
# Windows 11 ships all three, so the system copies are a sufficient placeholder.
foreach ($loader in @(@("System32\vulkan-1.dll", "loaders"), @("System32\OpenCL.dll", "loaders"), @("SysWOW64\vulkan-1.dll", "loaders\x86"))) {
    $source = Join-Path $env:windir $loader[0]
    if (-not (Test-Path $source)) { throw "$source is missing; supply a Khronos loader for payload\$($loader[1])." }
    Copy-Item $source (Join-Path $payload $loader[1])
}

$icd = Get-Content (Join-Path $MesaBuildRoot "mesa-x64\src\virtio\vulkan\virtio_icd.json") -Raw | ConvertFrom-Json
$version = (Select-String -Path (Join-Path $payload "driver\helios_kmd_render.inf") -Pattern '^DriverVer\s*=\s*[^,]+,\s*(\S+)').Matches[0].Groups[1].Value
$files = Get-ChildItem $Bundle -Recurse -File | ForEach-Object {
    [ordered]@{
        path = $_.FullName.Substring($Bundle.Length + 1).Replace("\", "/")
        sha256 = (Get-FileHash $_.FullName -Algorithm SHA256).Hash
        size = $_.Length
    }
}
[ordered]@{
    schemaVersion = 1
    architecture = "x64"
    packageId = "helios-$version-local"
    version = $version
    # Must equal the INF Provider: Verify-Helios compares it to the active driver's provider.
    publisher = "WinBoat"
    signing = [ordered]@{ mode = "test"; certificate = "helios-dev-test.cer" }
    components = [ordered]@{ mesa = [ordered]@{ vulkanApiVersion = [string]$icd.ICD.api_version } }
    files = @($files)
} | ConvertTo-Json -Depth 6 | Set-Content (Join-Path $Bundle "manifest.json") -Encoding UTF8
Write-Host "Bundle $version with $(@($files).Count) files at $Bundle"
