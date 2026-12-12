#Requires -Version 7.0
# Checks out the component sources a local build needs at the revisions pinned
# by winboat-devenv nix/pins.nix. DXVK and vkd3d-proton go inside the Helios
# checkout (where Build-Driver.ps1 expects them); Mesa, venus-protocol and
# winboat-devenv (for the packaging scripts) go beside it.
param(
    [string]$HeliosRoot = (Resolve-Path (Join-Path $PSScriptRoot "..\..\..")).Path,
    [string]$SourceRoot = (Split-Path -Parent (Resolve-Path (Join-Path $PSScriptRoot "..\..\..")).Path),
    [string]$Dxvk = "aaca727df5e29514c19bf59261929da6973a088c",
    [string]$Vkd3d = "6862ca7add7ea994c6035e4b82358439dd181264",
    [string]$Mesa = "162130aa091909cb3364f3693318d30d11b0f233",
    [string]$VenusProtocol = "fe08e82c3819e8ee3c547b1ea810fde61f46fa78",
    [string]$WinboatDevenv = "c63d4bbe72f2df0239ce4cc1c84b425a207a4f6f"
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

& git config --global core.longpaths true

function Get-PinnedCheckout([string]$Url, [string]$Revision, [string]$Destination) {
    if (-not (Test-Path (Join-Path $Destination ".git"))) {
        & git init -q $Destination
        & git -C $Destination remote add origin $Url
    }
    & git -C $Destination fetch -q --depth 1 origin $Revision
    if ($LASTEXITCODE) { throw "fetch $Url $Revision failed" }
    & git -C $Destination checkout -q --detach FETCH_HEAD
    & git -C $Destination submodule update -q --init --recursive --depth 1
    if ($LASTEXITCODE) { throw "submodules for $Destination failed" }
    Write-Host "$Destination -> $(& git -C $Destination rev-parse HEAD)"
}

Get-PinnedCheckout "https://github.com/winboat-org/dxvk.git" $Dxvk (Join-Path $HeliosRoot "dxvk-helios")
Get-PinnedCheckout "https://github.com/winboat-org/vkd3d-proton.git" $Vkd3d (Join-Path $HeliosRoot "vkd3d-proton-helios")
Get-PinnedCheckout "https://github.com/winboat-org/mesa-helios.git" $Mesa (Join-Path $SourceRoot "mesa")
Get-PinnedCheckout "https://github.com/winboat-org/venus-protocol.git" $VenusProtocol (Join-Path $SourceRoot "venus-protocol")
Get-PinnedCheckout "https://github.com/winboat-org/winboat-devenv.git" $WinboatDevenv (Join-Path $SourceRoot "winboat-devenv")
