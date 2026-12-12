# Installs the Windows build toolchain for a local (in-VM) Helios build.
# Versions follow winboat-devenv config/provision.lock.json. Idempotent: each
# step is skipped when its tool is already present. Run elevated.
#
#   powershell -ExecutionPolicy Bypass -File Install-LocalToolchain.ps1
param(
    [string]$Root = "C:\hb",
    [string]$RustToolchain = "nightly-2026-07-14",
    [string]$VulkanSdkVersion = "1.4.350.0"
)

$ErrorActionPreference = "Continue"
$ProgressPreference = "SilentlyContinue"
[Net.ServicePointManager]::SecurityProtocol = "Tls12"

$dl = Join-Path $Root "dl"
$bin = Join-Path $Root "bin"
New-Item -ItemType Directory -Force $dl, $bin | Out-Null

function Get-File([string]$Url, [string]$Name) {
    $path = Join-Path $dl $Name
    if (-not (Test-Path -LiteralPath $path)) {
        Write-Host "download $Url"
        Invoke-WebRequest $Url -OutFile $path -UseBasicParsing
    }
    return $path
}

function Invoke-Installer([string]$Exe, [string]$Arguments) {
    Write-Host "run $Exe $Arguments"
    $process = Start-Process $Exe -ArgumentList $Arguments -Wait -PassThru
    if ($process.ExitCode -notin 0, 3010) { throw "$Exe exited with $($process.ExitCode)" }
}

$python = "C:\Program Files\Python312\python.exe"
$cargoHome = Join-Path $Root "cargo"
$rustupHome = Join-Path $Root "rustup"
$vulkanSdk = "C:\VulkanSDK\$VulkanSdkVersion"
$kits = "${env:ProgramFiles(x86)}\Windows Kits\10"
$vsDevCmd = "${env:ProgramFiles(x86)}\Microsoft Visual Studio\2022\BuildTools\Common7\Tools\VsDevCmd.bat"

if (-not (Test-Path "C:\Program Files\Git\cmd\git.exe")) {
    Invoke-Installer (Get-File "https://github.com/git-for-windows/git/releases/download/v2.56.0.windows.1/Git-2.56.0-64-bit.exe" "git.exe") "/VERYSILENT /NORESTART /SUPPRESSMSGBOXES"
}
if (-not (Test-Path "C:\Program Files\PowerShell\7\pwsh.exe")) {
    Invoke-Installer "msiexec.exe" "/i `"$(Get-File 'https://github.com/PowerShell/PowerShell/releases/download/v7.6.0/PowerShell-7.6.0-win-x64.msi' 'pwsh.msi')`" /quiet /norestart ADD_PATH=1"
}
if (-not (Test-Path $python)) {
    Invoke-Installer (Get-File "https://www.python.org/ftp/python/3.12.10/python-3.12.10-amd64.exe" "python.exe") "/quiet InstallAllUsers=1 PrependPath=1 Include_test=0"
}
& $python -m pip install --quiet --upgrade pip
& $python -m pip install --quiet meson==1.11.2 mako pyyaml packaging

Expand-Archive (Get-File "https://github.com/ninja-build/ninja/releases/download/v1.13.0/ninja-win.zip" "ninja.zip") $bin -Force

if (-not (Test-Path "C:\Program Files\LLVM\bin\clang-cl.exe")) {
    Invoke-Installer (Get-File "https://github.com/llvm/llvm-project/releases/download/llvmorg-22.1.8/LLVM-22.1.8-win64.exe" "llvm.exe") "/S"
}

# Mesa needs flex/bison; win_flex is used through meson.
Expand-Archive (Get-File "https://github.com/lexxmark/winflexbison/releases/download/v2.5.25/win_flex_bison-2.5.25.zip" "winflexbison.zip") (Join-Path $Root "winflexbison") -Force

# vkd3d-proton needs widl. Take only widl.exe from llvm-mingw so its clang and
# linkers do not shadow the LLVM/MSVC toolchain on PATH.
$widlDir = Join-Path $Root "widl"
if (-not (Test-Path (Join-Path $widlDir "widl.exe"))) {
    $extract = Join-Path $Root "llvm-mingw-tmp"
    Expand-Archive (Get-File "https://github.com/mstorsjo/llvm-mingw/releases/download/20251202/llvm-mingw-20251202-ucrt-x86_64.zip" "llvm-mingw.zip") $extract -Force
    New-Item -ItemType Directory -Force $widlDir | Out-Null
    Get-ChildItem $extract -Recurse -Filter widl.exe | Select-Object -First 1 | Copy-Item -Destination $widlDir
    Remove-Item $extract -Recurse -Force
}

if (-not (Test-Path $vsDevCmd)) {
    Invoke-Installer (Get-File "https://aka.ms/vs/17/release/vs_buildtools.exe" "vs_buildtools.exe") (
        "--quiet --wait --norestart --nocache --add Microsoft.VisualStudio.Workload.VCTools " +
        "--add Microsoft.VisualStudio.Component.VC.Tools.x86.x64 --add Microsoft.VisualStudio.Component.Windows11SDK.26100 " +
        "--add Microsoft.VisualStudio.Component.VC.ATL --includeRecommended")
}

# The SDK and WDK must be the same 26100 release; these are the locked builds.
if (-not (Get-ChildItem "$kits\bin" -Recurse -Filter Inf2Cat.exe -ErrorAction SilentlyContinue)) {
    Invoke-Installer (Get-File "https://download.microsoft.com/download/466df871-c7b6-43b5-a1c3-dab7816e38fc/KIT_BUNDLE_WINDOWSSDK_MEDIACREATION/winsdksetup.exe" "winsdksetup.exe") "/features + /quiet /norestart /ceip off"
    Invoke-Installer (Get-File "https://download.microsoft.com/download/41fb59c2-1723-45f9-a270-96b73ad58233/KIT_BUNDLE_WDK_MEDIACREATION/wdksetup.exe" "wdksetup.exe") "/features + /quiet /norestart /ceip off"
}

if (-not (Test-Path (Join-Path $vulkanSdk "Bin\glslangValidator.exe"))) {
    Invoke-Installer (Get-File "https://sdk.lunarg.com/sdk/download/$VulkanSdkVersion/windows/vulkansdk-windows-X64-$VulkanSdkVersion.exe" "vulkansdk.exe") "--root $vulkanSdk --accept-licenses --default-answer --confirm-command install copy_only=1"
}

$env:RUSTUP_HOME = $rustupHome
$env:CARGO_HOME = $cargoHome
[Environment]::SetEnvironmentVariable("RUSTUP_HOME", $rustupHome, "Machine")
[Environment]::SetEnvironmentVariable("CARGO_HOME", $cargoHome, "Machine")
$rustup = Join-Path $cargoHome "bin\rustup.exe"
if (-not (Test-Path $rustup)) {
    Invoke-Installer (Get-File "https://static.rust-lang.org/rustup/archive/1.28.2/x86_64-pc-windows-msvc/rustup-init.exe" "rustup-init.exe") "-y --default-host x86_64-pc-windows-msvc --default-toolchain none --no-modify-path"
}
& $rustup toolchain install $RustToolchain --profile minimal --component rust-src,clippy,rustfmt --target i686-pc-windows-msvc
& $rustup default $RustToolchain

# cargo-make only. Do NOT preinstall rust-script: wdk-build's makefile installs
# its own pinned rust-script with `cargo install`, which refuses to overwrite an
# existing binary and fails the build.
$cargoMakeTmp = Join-Path $Root "cargo-make-tmp"
Expand-Archive (Get-File "https://github.com/sagiegurari/cargo-make/releases/download/0.37.24/cargo-make-v0.37.24-x86_64-pc-windows-msvc.zip" "cargo-make.zip") $cargoMakeTmp -Force
Get-ChildItem $cargoMakeTmp -Recurse -Filter *.exe | Copy-Item -Destination (Join-Path $cargoHome "bin") -Force
Remove-Item $cargoMakeTmp -Recurse -Force

$add = @($bin, $widlDir, "C:\Program Files\LLVM\bin", (Join-Path $cargoHome "bin"), (Join-Path $vulkanSdk "Bin"),
    (Join-Path $Root "winflexbison"), "C:\Program Files\Git\cmd", "C:\Program Files\Python312", "C:\Program Files\Python312\Scripts")
$machinePath = [Environment]::GetEnvironmentVariable("Path", "Machine").Split(";") | Where-Object { $_ }
[Environment]::SetEnvironmentVariable("Path", (($add + $machinePath) | Select-Object -Unique) -join ";", "Machine")
[Environment]::SetEnvironmentVariable("VULKAN_SDK", $vulkanSdk, "Machine")
Write-Host "Toolchain ready. Open a new shell so the machine PATH applies."
