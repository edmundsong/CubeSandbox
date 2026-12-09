# Intel TDX

Intel® Trust Domain Extensions (Intel® TDX) is an Intel technology designed to
isolate virtual machines from the VMM, hypervisor and any other software on the
host platform.

For more information about TDX technical aspects, design and specification
please refer to the
[TDX Homepage](https://www.intel.com/content/www/us/en/developer/articles/technical/intel-trust-domain-extensions.html).

The required Linux changes for the host side can be found in the
[KVM TDX tree](https://github.com/intel/tdx/tree/kvm) while the changes for
the guest side can be found in the [Guest TDX tree](https://github.com/intel/tdx/tree/guest).

The TDVF firmware can be found in the
[EDK2 staging project](https://github.com/tianocore/edk2-staging/tree/TDVF).

The TDShim firmware can be found in the
[Confidential Containers project](https://github.com/confidential-containers/td-shim).

## Cloud Hypervisor support

First, you must be running on a machine with TDX enabled in hardware and a
host kernel with KVM TDX support. The historical [KVM TDX tree](https://github.com/intel/tdx/tree/kvm)
was needed for older kernels; use the UAPI of the running kernel when building
the VMM.

Cloud Hypervisor can run TDX VM (Trust Domain) by loading a TD firmware,
which will then load the guest kernel from the image. The image must be custom
as it must include a kernel built from the [Guest TDX tree](https://github.com/intel/tdx/tree/guest).

### TDVF

The firmware can be built as follows:

```bash
git clone https://github.com/tianocore/edk2-staging.git
cd edk2-staging
git checkout origin/TDVF
git submodule update --init --recursive
make -C BaseTools
source ./edksetup.sh
build -p OvmfPkg/OvmfCh.dsc -a X64 -t GCC5 -b RELEASE
```

If debug logs are needed, here is the alternative command:

```bash
build -p OvmfPkg/OvmfCh.dsc -a X64 -t GCC5 -D DEBUG_ON_SERIAL_PORT=TRUE
```

On the Cloud Hypervisor side, all you need is to build the project with the
`tdx` feature enabled:

```bash
cargo build --features tdx
```

And run a TDX VM by providing the firmware previously built, along with the
guest image containing the TDX enlightened kernel. The latest image
`td-guest-rhel8.5.raw` contains `console=hvc0` on the kernel boot parameters,
meaning it will be printing guest kernel logs to the `virtio-console` device.

```bash
./target/debug/cube-hypervisor \
    --platform tdx=on \
    --firmware edk2-staging/Build/OvmfCh/RELEASE_GCC5/FV/OVMF.fd \
    --cpus boot=1 \
    --memory size=1G \
    --disk path=tdx_guest_img
```

And here is the alternative command when looking for debug logs from the
firmware:

```bash
./target/debug/cube-hypervisor \
    --platform tdx=on \
    --firmware edk2-staging/Build/OvmfCh/DEBUG_GCC5/FV/OVMF.fd \
    --cpus boot=1 \
    --memory size=1G \
    --disk path=tdx_guest_img \
    --serial file=/tmp/ch_serial \
    --console tty
```

### Booting with packaged Intel TDX OVMF on a current KVM host

Packaged `OVMF.inteltdx.fd` images may store the TDVF descriptor offset in
OVMF's reset-vector GUID table rather than at the historical EOF-minus-0x20
pointer. This VMM supports both layouts; do not modify the packaged firmware.
Current KVM also requires guest_memfd-backed private memory, vCPU-fd TD memory
initialization, MapGPA private/shared conversions, and the SEPT #VE disable TD
attribute for the Ubuntu 24.04 TDX guest kernel.

This VMM's qcow2 reader rejects compressed clusters. Convert a **copy** to raw
storage and attach the copy writable for UEFI and Linux boot; the conversion
can consume roughly the image's full allocated size. For example:

```bash
qemu-img convert -p -O raw -S 4k /path/to/tdx-guest.qcow2 /path/to/disposable.raw
./target/debug/cube-hypervisor \
    --platform tdx=on \
    --firmware /usr/share/edk2/ovmf/OVMF.inteltdx.fd \
    --cpus boot=1 \
    --memory size=1G \
    --disk path=/path/to/disposable.raw \
    --serial file=/tmp/tdx-serial \
    --console file=/tmp/tdx-console
```

On the tested TDX host, the serial log showed `tdx: Guest detected`,
`Memory Encryption Features active: Intel TDX`, and an Ubuntu login prompt.
The original compressed qcow2 image was not modified. Attaching the raw copy
read-only did not reach its EFI fallback bootloader in this setup.

To test the enforced seccomp filter as well, use the bounded smoke test with a
**disposable** raw image:

```bash
./scripts/test-tdx-boot.sh --seccomp --image /path/to/disposable.raw --seconds 60
```

This test stops the VM at its deadline; repeated forced stops can leave the
writable guest filesystem needing repair. Keep the original qcow2 untouched.

### TDShim

This is a lightweight version of the TDVF, written in Rust and designed for
direct kernel boot, which is useful for containers use cases.

You can find the instructions for building the firmware directly from the
project [documentation](https://github.com/confidential-containers/td-shim/tree/staging#how-to-build).

And run a TDX VM by providing the firmware previously built, along with a guest
kernel built from the [Guest TDX tree](https://github.com/intel/tdx/tree/guest).
The appropriate kernel boot options must be provided through the `--cmdline`
option as well.

```bash
./target/debug/cube-hypervisor \
    --platform tdx=on \
    --firmware tdshim \
    --kernel bzImage \
    --cmdline "root=/dev/vda3 console=hvc0 rw" \
    --cpus boot=1 \
    --memory size=1G \
    --disk path=tdx_guest_img
```

The loader requires a version-1 TDVF metadata table with a TD_HOB section.
For external kernels, use Payload and PayloadParam sections. The loader accepts
bzImage or an x86-64 Linux ELF with a physical entry in Payload. RawVmLinux
initrds use both `tdshim_initrd_addr`/`tdshim_initrd_size` and the Linux
`initrdmem=` fallback for firmware that leaves the ramdisk header empty.
PAGE.AUG and embedded payloads are not supported.

### CubeSandbox cold boot

Build CubeShim with `--features tdx` and the guest kernel with
`make guest-kernel-tdx KERNEL_SRC=/path/to/linux`. Install `td-shim.bin`,
`vmlinux`, `cube-guest-image-cpu.img` (with the updated `cube-init`) and
`cube-agent.ext4` in Cubelet's `<base_path>/tdx/`. Set the sandbox annotation
`cube.vm.tdx` to `"true"`. Snapshots and restarts are not supported.

To verify CubeShim on a TDX host, use an ext4 rootfs containing `/bin/busybox`:

```bash
dir=/path/to/tdx
TDX_FIRMWARE=$dir/td-shim.bin TDX_KERNEL=$dir/vmlinux \
TDX_OS=$dir/cube-guest-image-cpu.img TDX_AGENT=$dir/cube-agent.ext4 \
TDX_ROOTFS=/path/to/alpine.ext4 \
cargo test --manifest-path CubeShim/Cargo.toml -p containerd-shim-cube-rs \
    --features tdx --lib tdx_container_lifecycle -- --ignored
```

### Guest kernel limitations

#### Serial ports in older guest images

The historical `td-guest-rhel8.5.raw` guest kernel disabled serial-port support,
so `console=ttyS0` had no effect for that image. The Ubuntu 24.04 TDX guest
used in the current KVM test printed a login prompt on both `ttyS0` and
`hvc0`.

#### PCI hotplug through ACPI

Unless you run the guest kernel with the parameter `tdx_disable_filter`, ACPI
devices responsible for handling PCI hotplug (PCI hotplug controller, PCI
Express Bus and Generic Event Device) will not be allowed, therefore the
corresponding drivers will not be loaded and the PCI hotplug feature will not
be supported.

### Prefaulting guest memory

Prefaulting is off by default. `--platform tdx=on,prefault_memory=on` maps up
to 512 MiB of unaccepted RAM after TD finalization. Set `prefault_memory_size`
to change the cap, or use `0` for all unaccepted RAM. If `KVM_PRE_FAULT_MEMORY`
is unavailable, pages are mapped on demand.
