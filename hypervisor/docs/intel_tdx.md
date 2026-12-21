# Intel TDX

Intel® Trust Domain Extensions (Intel® TDX) isolates virtual machines (Trust Domains, TDs) from the VMM, hypervisor, and other host software. See the [TDX Homepage](https://www.intel.com/content/www/us/en/developer/articles/technical/intel-trust-domain-extensions.html) for architectural details.

## Host Prerequisites

TDX-enabled hardware and a host kernel with KVM TDX support. **Prefer 2 MiB SEPT mappings for better performance when supported.**

## Boot Components and Artifacts

| Layer | Artifact | Source / Notes |
| --- | --- | --- |
| **Firmware** | `td-shim.bin` | Built from [Hsy-Intel/td-shim (`lazy-accept` branch)](https://github.com/Hsy-Intel/td-shim/tree/lazy-accept) with lazy acceptance enabled for direct Linux boot. |
| **Guest Kernel** | `vmlinux` | TDX-enlightened kernel built with `configs/kernel-tdx.x86_64.config`; built automatically by `prepare-tdx-test-assets.sh` or supplied via `TDX_KERNEL`. |
| **Guest User Space** | `cube-guest-image-cpu.img` | TDX-compatible guest OS image containing the updated `cube-init`; built automatically by `prepare-tdx-test-assets.sh` or supplied via `TDX_OS`. |
| **Agent & Rootfs** | `cube-agent.ext4`, container rootfs | Guest agent image and container rootfs; the rootfs must be 4 KiB-block ext4. |
| **VMM & Shim** | `cube-hypervisor`, `containerd-shim-cube-rs` | `start-tdx-cubesandbox.sh` builds `tdx_sandbox` or `cube-hypervisor` on demand for the selected mode. |

## CubeSandbox Cold Boot

### Prepare Test Assets

`scripts/prepare-tdx-test-assets.sh` builds or resolves all TDX artifacts and writes `_output/tdx-test/tdx-test-assets.env`. It reuses available guest images and prepares missing assets, including the TDX guest kernel, guest OS, firmware, and agent.

```bash
bash scripts/prepare-tdx-test-assets.sh
source _output/tdx-test/tdx-test-assets.env
```

Common overrides:
- `--kernel <path>` / `TDX_KERNEL`: reuse an existing guest kernel.
- `--kernel-src <dir>`: build from a local Linux source tree (`TDX_KERNEL_SOURCE_TAG` overrides the default tag).
- `--base-os <img>` / `TDX_BASE_OS`, `--rootfs <img>` / `TDX_ROOTFS`: reuse existing base OS or container rootfs images.
- `TDX_ROOTFS_IMAGE`: select a different OCI image for the minimal test rootfs.

### Quick Start & Verification

Use [scripts/start-tdx-cubesandbox.sh](../../scripts/start-tdx-cubesandbox.sh) from the repository root (missing assets are prepared automatically):

```bash
# Full container lifecycle in a TD via CubeShim + td-shim
bash scripts/start-tdx-cubesandbox.sh --mode shim --cpus 1 --mem-mib 2048
# Example timing block:
# ========== TDX STARTUP TIMING ==========
# TDX_SANDBOX_OK mode=tdx ... create_ms=5948.91 create_sandbox_ms=5917.57 ...
# ========================================
# create_sandbox_ms is sandbox startup; create_ms includes container start.

# Direct cube-hypervisor TD boot (OS + agent serial/console)
bash scripts/start-tdx-cubesandbox.sh --mode hypervisor --cpus 1 --mem-mib 2048
# Example timing block after the guest RPC server is ready:
# ========== TDX STARTUP TIMING ==========
# TDX_BOOT_TIMING mode=hypervisor host_ready_ms=5929 guest_ready_ms=420
# ========================================
# host_ready_ms is host launch-to-ready time; guest_ready_ms is guest-internal time.
```

### Direct CubeShim + td-shim Benchmark

```bash
TDX_CPUS=1 TDX_MEM_MIB=2048 TDX_DIRECT_TIERS="1:5 5:10" \
  bash tests/perf/cubebench.sh run --tdx-direct 3.2
```
