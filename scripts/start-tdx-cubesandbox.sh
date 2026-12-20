#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Copyright (c) 2026 Tencent Inc.
#
# Start a CubeSandbox Intel TDX Trust Domain (TD) using td-shim, the TDX guest
# Linux kernel, and CubeSandbox guest user space (cube-guest-image-cpu.img +
# cube-agent.ext4 + container ext4 rootfs).
#
# Modes:
#   shim (default)       Boot full CubeSandbox container lifecycle in a TD via
#                        CubeShim (td-shim + vmlinux + OS + agent + rootfs).
#   hypervisor           Boot cube-hypervisor directly as a TD (OS + agent only,
#                        useful for low-level serial/console inspection).
#   install-artifacts    Stage td-shim.bin, vmlinux, cube-guest-image-cpu.img,
#                        and cube-agent.ext4 into <CUBE_BASE_PATH>/tdx/ for
#                        Cubelet cold boots (cube.vm.tdx=true).

set -euo pipefail

REPO_ROOT="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"

MODE="${TDX_LAUNCH_MODE:-shim}"
CPUS="${TDX_CPUS:-2}"
MEM_MIB="${TDX_MEM_MIB:-1024}"
CMD="${TDX_CMD:-uname -a && cat /proc/uptime}"
HOLD=0
BUILD=0
TIMEOUT_S="${TDX_TIMEOUT:-60}"
CUBE_BASE_PATH="${CUBE_BASE_PATH:-/usr/local/services/cubetoolbox}"

FIRMWARE="${TDX_FIRMWARE:-}"
KERNEL="${TDX_KERNEL:-}"
OS_IMAGE="${TDX_OS:-}"
AGENT_IMAGE="${TDX_AGENT:-}"
ROOTFS="${TDX_ROOTFS:-}"
LOG_DIR="${TDX_LOG_DIR:-}"

usage() {
	cat <<'EOF'
Usage: scripts/start-tdx-cubesandbox.sh [OPTIONS]

Start a CubeSandbox Intel TDX Trust Domain (TD) with td-shim, TDX guest kernel,
and CubeSandbox guest user space.

Options:
  --mode <shim|hypervisor|install-artifacts>
                          Launch mode (default: shim)
  --cpus <N>              Guest vCPU count (default: 2)
  --mem-mib <MiB>         Guest memory in MiB (default: 1024)
  --firmware <PATH>       td-shim binary (e.g. td-shim.bin / final-linux.bin)
  --kernel <PATH>         TDX guest vmlinux (default: _output/kernel/x86_64-tdx/vmlinux)
  --os <PATH>             TDX-capable cube-guest-image-cpu.img (232 MiB)
  --agent <PATH>          TDX-capable cube-agent.ext4 (18-20 MiB)
  --rootfs <PATH>         Container ext4 rootfs (4K block size, required in shim mode)
  --cmd <SHELL_CMD>       Command to run inside the TD container (shim mode)
  --hold                  Keep the TD alive until Ctrl+C (shim mode)
  --timeout <SEC>         Timeout in seconds (default: 60)
  --build                 Build tdx_sandbox / cube-hypervisor before running
  --log-dir <DIR>         Log directory for hypervisor mode
  --base-path <DIR>       Cubelet base path for install-artifacts (default: /usr/local/services/cubetoolbox)
  -h, --help              Show this help message

Environment overrides:
  TDX_FIRMWARE, TDX_KERNEL, TDX_OS, TDX_AGENT, TDX_ROOTFS,
  TDX_CPUS, TDX_MEM_MIB, TDX_CMD, TDX_TIMEOUT, CUBE_BASE_PATH
EOF
}

die() {
	printf 'ERROR: %s\n' "$*" >&2
	exit 1
}

first_existing() {
	local p
	for p in "$@"; do
		if [[ -n "$p" && -f "$p" && -s "$p" ]]; then
			printf '%s\n' "$p"
			return 0
		fi
	done
	return 1
}

while (($#)); do
	case "$1" in
	--mode | --cpus | --mem-mib | --firmware | --kernel | --os | --agent | --rootfs | --cmd | --timeout | --log-dir | --base-path)
		(($# >= 2)) || die "$1 requires a value"
		case "$1" in
		--mode) MODE="$2" ;;
		--cpus) CPUS="$2" ;;
		--mem-mib) MEM_MIB="$2" ;;
		--firmware) FIRMWARE="$2" ;;
		--kernel) KERNEL="$2" ;;
		--os) OS_IMAGE="$2" ;;
		--agent) AGENT_IMAGE="$2" ;;
		--rootfs) ROOTFS="$2" ;;
		--cmd) CMD="$2" ;;
		--timeout) TIMEOUT_S="$2" ;;
		--log-dir) LOG_DIR="$2" ;;
		--base-path) CUBE_BASE_PATH="$2" ;;
		esac
		shift 2
		;;
	--hold)
		HOLD=1
		shift
		;;
	--build)
		BUILD=1
		shift
		;;
	-h | --help)
		usage
		exit 0
		;;
	*)
		die "unknown option: $1"
		;;
	esac
done

case "$MODE" in
shim | hypervisor | install-artifacts) ;;
*) die "invalid --mode '$MODE' (expected shim, hypervisor, or install-artifacts)" ;;
esac

if [[ -z "$FIRMWARE" ]]; then
	FIRMWARE="$(first_existing \
		"${CUBE_BASE_PATH}/tdx/td-shim.bin" \
		"${REPO_ROOT}/_output/tdx/td-shim.bin" \
		"${REPO_ROOT}/_output/tdx-test/td-shim.bin" || true)"
fi
if [[ -z "$KERNEL" ]]; then
	KERNEL="$(first_existing \
		"${CUBE_BASE_PATH}/tdx/vmlinux" \
		"${REPO_ROOT}/_output/kernel/x86_64-tdx/vmlinux" || true)"
fi
if [[ -z "$OS_IMAGE" ]]; then
	OS_IMAGE="$(first_existing \
		"${CUBE_BASE_PATH}/tdx/cube-guest-image-cpu.img" \
		"${REPO_ROOT}/_output/tdx/cube-guest-image-cpu.img" \
		"${REPO_ROOT}/_output/tdx-test/cube-guest-image-cpu.img" || true)"
fi
if [[ -z "$AGENT_IMAGE" ]]; then
	AGENT_IMAGE="$(first_existing \
		"${CUBE_BASE_PATH}/tdx/cube-agent.ext4" \
		"${REPO_ROOT}/_output/tdx/cube-agent.ext4" \
		"${REPO_ROOT}/_output/tdx-test/cube-agent.ext4" \
		"${REPO_ROOT}/_output/cube-agent/cube-agent.ext4" || true)"
fi

[[ -n "$FIRMWARE" && -f "$FIRMWARE" ]] || die "td-shim firmware not found; pass --firmware PATH (build from https://github.com/Hsy-Intel/td-shim/tree/lazy-accept)"
[[ -n "$KERNEL" && -f "$KERNEL" ]] || die "TDX guest vmlinux not found; pass --kernel PATH or build with: make guest-kernel-tdx KERNEL_SRC=/path/to/linux"
[[ -n "$OS_IMAGE" && -f "$OS_IMAGE" ]] || die "TDX guest image not found in TDX artifact paths; generic ${CUBE_BASE_PATH}/cube-image/cube-guest-image-cpu.img is not used because it may lack the TDX cube-init patch. Pass --os PATH"
[[ -n "$AGENT_IMAGE" && -f "$AGENT_IMAGE" ]] || die "TDX cube-agent image not found in TDX artifact paths; generic ${CUBE_BASE_PATH}/cube-agent/cube-agent.ext4 is not used. Pass --agent PATH or build a TDX-compatible agent with: make agent-ext4"

if [[ "$MODE" == "install-artifacts" ]]; then
	dest="${CUBE_BASE_PATH}/tdx"
	mkdir -p -- "$dest"
	install -m 0644 "$FIRMWARE" "${dest}/td-shim.bin"
	install -m 0644 "$KERNEL" "${dest}/vmlinux"
	install -m 0644 "$OS_IMAGE" "${dest}/cube-guest-image-cpu.img"
	install -m 0644 "$AGENT_IMAGE" "${dest}/cube-agent.ext4"
	printf 'Installed TDX artifacts into %s:\n' "$dest"
	ls -lh "${dest}/td-shim.bin" "${dest}/vmlinux" "${dest}/cube-guest-image-cpu.img" "${dest}/cube-agent.ext4"
	exit 0
fi

[[ -c /dev/kvm && -r /dev/kvm && -w /dev/kvm ]] || die "/dev/kvm is not accessible"

printf 'TDX Overall Solution Configuration:\n'
printf '  Mode:     %s (%s vCPU, %s MiB)\n' "$MODE" "$CPUS" "$MEM_MIB"
printf '  Firmware: %s\n' "$FIRMWARE"
printf '  Kernel:   %s\n' "$KERNEL"
printf '  Guest OS: %s\n' "$OS_IMAGE"
printf '  Agent:    %s\n' "$AGENT_IMAGE"

if [[ "$MODE" == "shim" ]]; then
	if [[ -z "$ROOTFS" ]]; then
		shopt -s nullglob
		prod_ext4=("${CUBE_BASE_PATH}"/cubebox_os_image/*/*.ext4)
		shopt -u nullglob
		ROOTFS="$(first_existing \
			"${prod_ext4[0]:-}" \
			"${REPO_ROOT}/_output/tdx-test/alpine-QSq1lGtK.ext4" || true)"
	fi
	[[ -n "$ROOTFS" && -f "$ROOTFS" ]] || die "container ext4 rootfs not found; pass --rootfs PATH"
	printf '  Rootfs:   %s\n' "$ROOTFS"

	BIN="${REPO_ROOT}/CubeShim/target/release/examples/tdx_sandbox"
	if ((BUILD)) || [[ ! -x "$BIN" ]]; then
		printf 'Building CubeShim tdx_sandbox (--release --features tdx)...\n'
		RUSTFLAGS="-Awarnings" cargo build \
			--manifest-path "${REPO_ROOT}/CubeShim/Cargo.toml" \
			--release --features tdx --example tdx_sandbox
	fi
	[[ -x "$BIN" ]] || die "tdx_sandbox binary missing: $BIN"

	EXTRA_ARGS=()
	if ((HOLD)); then
		EXTRA_ARGS+=(--hold)
	fi
	exec "$BIN" \
		--mode tdx \
		--cpus "$CPUS" \
		--mem-mib "$MEM_MIB" \
		--firmware "$FIRMWARE" \
		--kernel "$KERNEL" \
		--os "$OS_IMAGE" \
		--agent "$AGENT_IMAGE" \
		--rootfs "$ROOTFS" \
		--cmd "$CMD" \
		--timeout "$TIMEOUT_S" \
		"${EXTRA_ARGS[@]}"
fi

# --mode hypervisor: direct cube-hypervisor TD boot
HYP_BIN=""
if ((BUILD)) || [[ ! -x "${REPO_ROOT}/hypervisor/target/release/cube-hypervisor" && ! -x "${REPO_ROOT}/hypervisor/target/debug/cube-hypervisor" ]]; then
	printf 'Building cube-hypervisor (--release --features tdx,kvm)...\n'
	(cd "${REPO_ROOT}/hypervisor" && cargo build --release --features tdx,kvm)
fi
if [[ -x "${REPO_ROOT}/hypervisor/target/release/cube-hypervisor" ]]; then
	HYP_BIN="${REPO_ROOT}/hypervisor/target/release/cube-hypervisor"
elif [[ -x "${REPO_ROOT}/hypervisor/target/debug/cube-hypervisor" ]]; then
	HYP_BIN="${REPO_ROOT}/hypervisor/target/debug/cube-hypervisor"
else
	die "cube-hypervisor binary not found; pass --build"
fi

if [[ -z "$LOG_DIR" ]]; then
	LOG_DIR="/tmp/tdx-cubesandbox-$(date +%Y%m%d-%H%M%S)-$$"
fi
mkdir -p -- "$LOG_DIR"
SERIAL_LOG="${LOG_DIR}/serial.log"
VMM_LOG="${LOG_DIR}/vmm.log"
VSOCK_SOCK="${LOG_DIR}/agent.sock"
: >"$SERIAL_LOG"
: >"$VMM_LOG"

printf '  Logs:     %s\n' "$LOG_DIR"
printf 'Booting TD via %s (timeout %ss)...\n' "$HYP_BIN" "$TIMEOUT_S"

exec timeout "${TIMEOUT_S}s" "$HYP_BIN" \
	--log-file "$VMM_LOG" \
	--platform tdx=on \
	--firmware "$FIRMWARE" \
	--kernel "$KERNEL" \
	--cmdline "root=/dev/vda cube.agent_dev=/dev/vdb rootflags=errors=remount-ro ro rootfstype=ext4 panic=1 no_timer_check noreplace-smp printk.devkmsg=on console=hvc0 net.ifnames=0 audit=0 LANG=C raid=noautodetect agent.debug_console agent.debug_console_vport=1026 mitigations=off highres=off clocksource=kvm-clock agent.unified_cgroup_hierarchy=true" \
	--cpus "boot=${CPUS}" \
	--memory "size=${MEM_MIB}M" \
	--disk "path=${OS_IMAGE},readonly=on,id=disk-cube-os-image" \
	--disk "path=${AGENT_IMAGE},readonly=on,id=disk-cube-agent" \
	--vsock "cid=3,socket=${VSOCK_SOCK}" \
	--serial "file=${SERIAL_LOG}" \
	--console tty
