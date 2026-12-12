# Local build and install inside a WinBoat VM

There are no published Helios driver builds, and hosted CI artifacts expire.
This is the path that was used to build the complete guest stack inside an
existing WinBoat Windows 11 VM and run it on an NVIDIA (proprietary driver)
host. Verified result: Vulkan reports `Virtio-GPU Venus (NVIDIA GeForce RTX 4070)`,
D3D11 (FL 11_1) and D3D12 devices are created on `Helios vGPU`, DWM composites
on Helios, and RDP sessions enumerate Helios first.

## Host (Linux, NVIDIA proprietary driver)

1. Install NVIDIA Container Toolkit and generate a CDI spec (no Docker restart
   is needed when Docker's CDI support is enabled, the default since 28.x):

   ```sh
   sudo pacman -S nvidia-container-toolkit        # or your distribution's package
   sudo nvidia-ctk cdi generate --output=/etc/cdi/nvidia.yaml
   nvidia-ctk cdi list                            # nvidia.com/gpu=GPU-<uuid>
   ```

2. In `~/.winboat/docker-compose.yml` use the Helios image and pass the GPU:

   ```yaml
   image: ghcr.io/winboat-org/helios-windows:6.03.8
   environment:
     HELIOS: "Y"
     HELIOS_BOOTSTRAP: "Y"        # keep standard VGA until the driver is installed
     HELIOS_HOSTMEM: 4G
     HELIOS_BLOB_LIMIT: 4G
     RENDERNODE: /dev/dri/renderD128
     VKR_DEVICE_MEMORY_LIMIT_BYTES: "4294967296"
     override_vram_size: "4096"
     NVIDIA_DRIVER_CAPABILITIES: graphics
     __NV_PRIME_RENDER_OFFLOAD: "1"
     __EGL_VENDOR_LIBRARY_FILENAMES: /usr/share/glvnd/egl_vendor.d/10_nvidia.json
     __GLX_VENDOR_LIBRARY_NAME: nvidia
     __VK_LAYER_NV_optimus: NVIDIA_only
     GBM_BACKEND: nvidia-drm
   devices:
     - /dev/kvm
     - /dev/dri/renderD128
     - nvidia.com/gpu=GPU-<uuid>   # CDI name from `nvidia-ctk cdi list`
   ```

   A CDI device entry works without registering the `nvidia` runtime.

## Guest (Windows 11)

Secure Boot must be off (WinBoat/dockur VMs boot without it). Budget about
30 GB of free space for the toolchain and build trees.

```powershell
# 1. Toolchain (elevated; versions follow winboat-devenv's provision lock)
powershell -ExecutionPolicy Bypass -File ci\windows\local\Install-LocalToolchain.ps1

# Everything below runs in PowerShell 7 (pwsh). Windows PowerShell 5.1 turns
# native stderr into terminating errors when output is redirected.

# 2. Sources at the winboat-devenv pins (Helios itself should be at C:\hb\src\helios)
pwsh -File C:\hb\src\helios\ci\windows\local\Get-PinnedSources.ps1

# 3. Driver: KMD, D3D11/D3D12 UMDs (x64 + x86) with embedded DXVK/vkd3d engines
pwsh -File C:\hb\src\helios\ci\windows\Build-Driver.ps1 -RepoRoot C:\hb\src\helios `
    -OutputDir C:\hb\out\driver -BuildRoot C:\hb\build
#    add -ReuseEngines on later runs to skip reconfiguring DXVK/vkd3d

# 4. Mesa Venus ICD + Zink WGL (x64 + x86)
pwsh -File C:\hb\src\helios\ci\windows\local\Build-Mesa.ps1

# 5. Bundle for winboat-devenv's Install-Helios.ps1. clvk.dll comes from the
#    clvk-helios CI artifact (files/package/clvk.dll).
pwsh -File C:\hb\src\helios\ci\windows\local\New-LocalBundle.ps1 -ClvkDll <path>\clvk.dll

# 6. Install (reboot when asked, run again, reboot again)
powershell -ExecutionPolicy Bypass -File C:\hb\bundle\Install-Helios.ps1 -EnableTestSigning -ReplaceViogpudo
```

After the final reboot set `HELIOS_BOOTSTRAP: "N"` in the compose file and
recreate the container so Helios is the only display adapter.

## Verifying

```powershell
powershell -ExecutionPolicy Bypass -File C:\ProgramData\Helios\Verify-Helios.ps1
C:\VulkanSDK\1.4.350.0\Bin\vulkaninfoSDK.exe --summary     # deviceName = Virtio-GPU Venus (<host GPU>)
```

`tools\d3d11_devicecreate_probe.cpp` and `tools\d3d12_devicecreate_probe.cpp`
build with plain `cl /EHsc <file> /link dxgi.lib d3d11.lib` (or `d3d12.lib`).

QMP `screendump` reports `no surface` for the Helios console; this is expected
because scanout reaches VNC through qemu-helios' readback path. Use the noVNC
page (container port 8006) or any VNC client on container port 5900.

## Pitfalls hit on the way

- `kmd_render/rust-toolchain.toml` previously said only `nightly`, so a local
  build silently installed and used the current nightly. It is now pinned.
- wdk-build's `wdk-build-init` runs `cargo install rust-script`; a
  preinstalled `rust-script.exe` makes that fail with "binary already exists".
- Mesa's `win_flex` uses fixed temp file names; parallel generation can fail
  with "error deleting file". `Build-Mesa.ps1` retries.
- `Install-Helios.ps1` verification compares the manifest `publisher` with the
  INF provider (`WinBoat`).
- Docker may pick different host ports within WinBoat's ranges each time the
  container is recreated; check `docker port WinBoat`.
