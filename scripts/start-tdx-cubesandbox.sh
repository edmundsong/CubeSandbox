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
TIMEOUT_S="${TDX_TIMEOUT:-20}"
CUBE_BASE_PATH="${CUBE_BASE_PATH:-/usr/local/services/cubetoolbox}"
KERNEL_SOURCE_TAG="${TDX_KERNEL_SOURCE_TAG:-6.6.119-49.6}"
ASSET_DIR="${TDX_TEST_ASSET_DIR:-${REPO_ROOT}/_output/tdx-test}"

FIRMWARE="${TDX_FIRMWARE:-}"
KERNEL="${TDX_KERNEL:-}"
OS_IMAGE="${TDX_OS:-}"
AGENT_IMAGE="${TDX_AGENT:-}"
ROOTFS="${TDX_ROOTFS:-}"
BASE_OS="${TDX_BASE_OS:-${CUBE_BASE_PATH}/cube-image/cube-guest-image-cpu.img}"
BASE_OS_OVERRIDE=0
[[ -z "${TDX_BASE_OS:-}" ]] || BASE_OS_OVERRIDE=1
LOG_DIR="${TDX_LOG_DIR:-}"

case "$ASSET_DIR" in
/*) ;;
*) ASSET_DIR="${REPO_ROOT}/${ASSET_DIR}" ;;
esac
AUTO_ASSET_DIR="${ASSET_DIR}/launcher-prepared"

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
	--kernel <PATH>         TDX guest vmlinux (default: prepared OpenCloudOS kernel)
  --os <PATH>             TDX-capable cube-guest-image-cpu.img (232 MiB)
  --agent <PATH>          TDX-capable cube-agent.ext4 (18-20 MiB)
	--base-os <PATH>        Existing base guest image override (otherwise built locally)
	--rootfs <PATH>         Existing container rootfs override (otherwise built locally)
  --cmd <SHELL_CMD>       Command to run inside the TD container (shim mode)
  --hold                  Keep the TD alive until Ctrl+C (shim mode)
	--timeout <SEC>         Timeout in seconds (default: 20)
  --build                 Build tdx_sandbox / cube-hypervisor before running
  --log-dir <DIR>         Log directory for hypervisor mode
  --base-path <DIR>       Cubelet base path for install-artifacts (default: /usr/local/services/cubetoolbox)
  -h, --help              Show this help message

Environment overrides:
  TDX_FIRMWARE, TDX_KERNEL, TDX_OS, TDX_AGENT, TDX_ROOTFS,
	TDX_BASE_OS, TDX_TEST_ASSET_DIR, TDX_ROOTFS_IMAGE, TDX_CPUS, TDX_MEM_MIB,
	TDX_CMD, TDX_TIMEOUT, CUBE_BASE_PATH

When the prepared asset set is incomplete and no artifact path was explicitly
overridden, the launcher prepares a fresh set automatically. Missing base guest
images are downloaded from the pinned guest-image release, with a local
deploy/guest-image/Dockerfile build as fallback. A minimal 4K ext4 test rootfs
is built from TDX_ROOTFS_IMAGE (default: busybox:1.36.1). Docker and network
access are required unless the generated assets are cached.
EOF
}

die() {
	printf 'ERROR: %s\n' "$*" >&2
	exit 1
}

report_shim_timing() {
	local line
	while IFS= read -r line || [[ -n "$line" ]]; do
		if [[ "$line" == TDX_SANDBOX_OK\ * ]]; then
			printf '\n========== TDX STARTUP TIMING ==========\n'
			printf '%s\n' "$line"
			printf '========================================\n\n'
		else
			printf '%s\n' "$line"
		fi
	done
}

report_hypervisor_timing() {
	local start_ms="$1" line guest_ready_ms now_ms reported=0 line_ending=$'\n'
	[[ -t 1 ]] && line_ending=$'\r\n'
	while IFS= read -r line || [[ -n "$line" ]]; do
		line="${line%$'\r'}"
		printf '%s%s' "$line" "$line_ending"
		if ((reported)) || [[ "$line" != *"ttRPC server started at:"* ]]; then
			continue
		fi

		guest_ready_ms="${line##*ttRPC server started at:}"
		guest_ready_ms="${guest_ready_ms%%[^0-9]*}"
		if [[ "$guest_ready_ms" =~ ^[0-9]+$ ]]; then
			now_ms="$(date +%s%3N)"
			printf '%s========== TDX STARTUP TIMING ==========%s' "$line_ending" "$line_ending"
			printf 'TDX_BOOT_TIMING mode=hypervisor host_ready_ms=%d guest_ready_ms=%s%s' \
				"$((now_ms - start_ms))" "$guest_ready_ms" "$line_ending"
			printf '========================================%s%s' "$line_ending" "$line_ending"
			reported=1
		fi
	done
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
	--mode | --cpus | --mem-mib | --firmware | --kernel | --os | --agent | --base-os | --rootfs | --cmd | --timeout | --log-dir | --base-path)
		(($# >= 2)) || die "$1 requires a value"
		case "$1" in
		--mode) MODE="$2" ;;
		--cpus) CPUS="$2" ;;
		--mem-mib) MEM_MIB="$2" ;;
		--firmware) FIRMWARE="$2" ;;
		--kernel) KERNEL="$2" ;;
		--os) OS_IMAGE="$2" ;;
		--agent) AGENT_IMAGE="$2" ;;
		--base-os) BASE_OS="$2"; BASE_OS_OVERRIDE=1 ;;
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

export CUBE_BASE_PATH

case "$MODE" in
shim | hypervisor | install-artifacts) ;;
*) die "invalid --mode '$MODE' (expected shim, hypervisor, or install-artifacts)" ;;
esac

EXPLICIT_ASSETS=0
for asset in "$FIRMWARE" "$KERNEL" "$OS_IMAGE" "$AGENT_IMAGE"; do
	if [[ -n "$asset" ]]; then
		EXPLICIT_ASSETS=1
		break
	fi
done

if [[ -z "$FIRMWARE" ]]; then
	FIRMWARE="$(first_existing \
		"${AUTO_ASSET_DIR}/td-shim.bin" \
		"${CUBE_BASE_PATH}/tdx/td-shim.bin" \
		"${REPO_ROOT}/_output/tdx/td-shim.bin" \
		"${ASSET_DIR}/td-shim.bin" || true)"
fi
if [[ -z "$KERNEL" ]]; then
	KERNEL="$(first_existing \
		"${AUTO_ASSET_DIR}/kernel-build/vmlinux" \
		"${ASSET_DIR}/kernel-build/vmlinux" \
		"${REPO_ROOT}/_output/tdx-test/opencloudos-${KERNEL_SOURCE_TAG}-coldboot/kernel-build/vmlinux" \
		"${REPO_ROOT}/_output/tdx-test/opencloudos-${KERNEL_SOURCE_TAG}-coldboot/vmlinux-opencloudos-${KERNEL_SOURCE_TAG}" || true)"
fi
if [[ -z "$OS_IMAGE" ]]; then
	OS_IMAGE="$(first_existing \
		"${AUTO_ASSET_DIR}/cube-guest-image-cpu.img" \
		"${CUBE_BASE_PATH}/tdx/cube-guest-image-cpu.img" \
		"${REPO_ROOT}/_output/tdx/cube-guest-image-cpu.img" \
		"${ASSET_DIR}/cube-guest-image-cpu.img" || true)"
fi
if [[ -z "$AGENT_IMAGE" ]]; then
	AGENT_IMAGE="$(first_existing \
		"${AUTO_ASSET_DIR}/cube-agent.ext4" \
		"${CUBE_BASE_PATH}/tdx/cube-agent.ext4" \
		"${REPO_ROOT}/_output/tdx/cube-agent.ext4" \
		"${ASSET_DIR}/cube-agent.ext4" \
		"${REPO_ROOT}/_output/cube-agent/cube-agent.ext4" || true)"
fi

if [[ "$MODE" != "install-artifacts" && "$EXPLICIT_ASSETS" -eq 0 ]] && {
	[[ -z "$FIRMWARE" || -z "$KERNEL" || -z "$OS_IMAGE" || -z "$AGENT_IMAGE" ]]
}; then
	[[ -c /dev/kvm && -r /dev/kvm && -w /dev/kvm ]] || die "/dev/kvm is not accessible"
	prepare_args=(--output-dir "$AUTO_ASSET_DIR" --force)
	if ((BASE_OS_OVERRIDE)); then
		prepare_args+=(--base-os "$BASE_OS")
	fi
	if [[ -n "$ROOTFS" ]]; then
		prepare_args+=(--rootfs "$ROOTFS")
	fi
	printf 'Prepared TDX asset set is incomplete; preparing a fresh set now...\n'
	"${REPO_ROOT}/scripts/prepare-tdx-test-assets.sh" "${prepare_args[@]}"
	asset_manifest="${AUTO_ASSET_DIR}/tdx-test-assets.env"
	[[ -s "$asset_manifest" ]] || die "asset preparation did not produce $asset_manifest"
	source "$asset_manifest"
	FIRMWARE="$TDX_FIRMWARE"
	KERNEL="$TDX_KERNEL"
	OS_IMAGE="$TDX_OS"
	AGENT_IMAGE="$TDX_AGENT"
	ROOTFS="$TDX_ROOTFS"
fi

[[ -n "$FIRMWARE" && -f "$FIRMWARE" ]] || die "td-shim firmware not found; pass --firmware PATH (build from https://github.com/Hsy-Intel/td-shim/tree/lazy-accept)"
[[ -n "$KERNEL" && -f "$KERNEL" ]] || die "prepared upstream OpenCloudOS guest kernel not found; run scripts/prepare-tdx-test-assets.sh or pass --kernel PATH"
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
			"${AUTO_ASSET_DIR}/tdx-test-rootfs.ext4" \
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
	"$BIN" \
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
		"${EXTRA_ARGS[@]}" | report_shim_timing
	exit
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

HYP_ARGS=(
	--log-file "$VMM_LOG"
	--platform tdx=on
	--firmware "$FIRMWARE"
	--kernel "$KERNEL"
	--cmdline "root=/dev/vda cube.agent_dev=/dev/vdb rootflags=errors=remount-ro ro rootfstype=ext4 panic=1 no_timer_check noreplace-smp printk.devkmsg=on console=hvc0 net.ifnames=0 audit=0 LANG=C raid=noautodetect agent.debug_console agent.debug_console_vport=1026 mitigations=off highres=off clocksource=kvm-clock agent.unified_cgroup_hierarchy=true"
	--cpus "boot=${CPUS}"
	--memory "size=${MEM_MIB}M"
	--disk "path=${OS_IMAGE},readonly=on,id=disk-cube-os-image"
	"path=${AGENT_IMAGE},readonly=on,id=disk-cube-agent"
	--vsock "cid=3,socket=${VSOCK_SOCK}"
	--serial "file=${SERIAL_LOG}"
	--console tty
)
HYP_COMMAND=(timeout "${TIMEOUT_S}s" "$HYP_BIN" "${HYP_ARGS[@]}")

if ! command -v script >/dev/null 2>&1; then
	printf 'WARNING: util-linux script is unavailable; hypervisor startup timing will not be summarized.\n' >&2
	exec "${HYP_COMMAND[@]}"
fi

printf -v HYP_COMMAND_LINE '%q ' "${HYP_COMMAND[@]}"
START_MS="$(date +%s%3N)"
script --quiet --return --flush --command "$HYP_COMMAND_LINE" /dev/null |
	report_hypervisor_timing "$START_MS"
