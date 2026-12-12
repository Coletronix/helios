#Requires -Version 7.0
# Builds the Mesa Venus Vulkan ICD (vulkan_virtio.dll) and the Zink WGL driver
# (libgallium_wgl.dll) for x64 and x86, mirroring mesa-helios nix/Build-Guest.ps1
# with a normal Visual Studio + LLVM install instead of the Nix closures.
param(
    [string]$MesaRoot = "C:\hb\src\mesa",
    [string]$VenusProtocolRoot = "C:\hb\src\venus-protocol",
    [string]$BuildRoot = "C:\hb\build",
    [ValidateSet("x64", "x86")][string[]]$Architectures = @("x64", "x86"),
    [int]$Jobs = 8
)

. (Join-Path $PSScriptRoot "..\Initialize-HeliosBuild.ps1")
$ErrorActionPreference = "Stop"

# Generate the Venus protocol headers into the Mesa tree.
$headers = Join-Path $BuildRoot "protocol-driver"
New-Item -ItemType Directory -Force $headers | Out-Null
$banner = Join-Path $headers "banner"
$revision = (& git -C $VenusProtocolRoot rev-parse HEAD).Substring(0, 8)
[IO.File]::WriteAllText($banner, (Get-Content -Raw (Join-Path $VenusProtocolRoot "templates\banner.in")).Replace("@VCS_TAG@", $revision))
Push-Location $VenusProtocolRoot
try {
    & python vn_protocol.py --outdir $headers --banner $banner
    if ($LASTEXITCODE) { throw "venus-protocol generation failed" }
} finally { Pop-Location }
Copy-Item (Join-Path $headers "*.h") (Join-Path $MesaRoot "src\virtio\venus-protocol") -Force

$compat = Join-Path $MesaRoot "nix\helios_win_compat.h"
$wdk = Join-Path $MesaRoot "nix\wdk-include"
foreach ($architecture in $Architectures) {
    Import-VisualStudioEnvironment -Architecture $architecture
    $env:PATH = "C:\Program Files\LLVM\bin;$env:PATH"
    $nativeName = if ($architecture -eq "x86") { "clang-cl-x86-native.ini" } else { "clang-cl-native.ini" }
    $native = Join-Path $MesaRoot "nix\$nativeName"
    $build = Join-Path $BuildRoot "mesa-$architecture"
    if (-not (Test-Path (Join-Path $build "build.ninja"))) {
        & meson setup $build $MesaRoot --native-file $native --buildtype=release -Db_vscrt=mt `
            "-Dc_args=/FI$compat" "-Dcpp_args=/FI$compat /D_ALLOW_COMPILER_AND_STL_VERSION_MISMATCH" `
            -Dvulkan-drivers=virtio -Dgallium-drivers=zink -Dplatforms=windows "-Dhelios-wdk-include=$wdk" `
            -Dvulkan-manifest-per-architecture=false -Dvideo-codecs= -Dvulkan-layers= -Degl=disabled -Dgbm=disabled `
            -Dglx=disabled -Dopengl=true -Dgles1=disabled -Dgles2=disabled -Dllvm=disabled -Dshader-cache=disabled `
            -Dzlib=disabled -Dzstd=disabled -Dbuild-tests=false -Dperfetto=false -Dxmlconfig=disabled -Dspirv-tools=disabled
        if ($LASTEXITCODE) { throw "Mesa $architecture meson setup failed" }
    }
    # win_flex writes fixed-name temp files (~flex_out_main_N) in %TEMP%, so
    # parallel lexer generation can collide ("error deleting file"). A retry
    # resumes from where ninja stopped.
    for ($attempt = 1; $attempt -le 4; $attempt++) {
        & meson compile -C $build -j $Jobs
        if (-not $LASTEXITCODE) { break }
        Write-Warning "Mesa $architecture compile attempt $attempt failed; retrying."
    }
    if ($LASTEXITCODE) { throw "Mesa $architecture compile failed" }
    foreach ($output in @("src\virtio\vulkan\vulkan_virtio.dll", "src\gallium\targets\wgl\libgallium_wgl.dll")) {
        if (-not (Test-Path (Join-Path $build $output))) { throw "Mesa $architecture is missing $output" }
    }
}
Write-Host "Mesa builds are in $BuildRoot\mesa-<arch>"
