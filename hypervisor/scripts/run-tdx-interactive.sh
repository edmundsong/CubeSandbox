#!/usr/bin/env bash
# Interactive TDVF/OVMF guest: keep running until the guest/VMM shuts down.
set -euo pipefail

ROOT="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
FIRMWARE="${TDX_FIRMWARE:-/usr/share/edk2/ovmf/OVMF.inteltdx.fd}"
IMAGE="${TDX_IMAGE:-/tmp/tdx-guest-uncompressed.raw}"
LOG_DIR="${TDX_LOG_DIR:-}"
BUILD=1

usage() {
    printf 'Usage: %s [--firmware FILE] [--image RAW_FILE] [--log-dir DIR] [--no-build]\n' "$0"
    printf 'Connects the guest ttyS0 to this terminal. No timeout or automatic shutdown.\n'
    printf 'The raw disk is opened WRITABLE: use a disposable copy, not the original qcow2.\n'
}

die() {
    printf 'ERROR: %s\n' "$*" >&2
    exit 1
}

while (($#)); do
    case "$1" in
        --firmware|--image|--log-dir)
            (($# >= 2)) || die "$1 requires a value"
            case "$1" in
                --firmware) FIRMWARE="$2" ;;
                --image) IMAGE="$2" ;;
                --log-dir) LOG_DIR="$2" ;;
            esac
            shift 2
            ;;
        --no-build) BUILD=0; shift ;;
        -h|--help) usage; exit 0 ;;
        *) die "unknown option: $1" ;;
    esac
done

[[ -t 0 && -t 1 ]] || die 'run this script directly in an interactive terminal (TTY)'
for cmd in cargo qemu-img python3 stty; do
    command -v "$cmd" >/dev/null || die "missing required command: $cmd"
done
[[ -c /dev/kvm && -r /dev/kvm && -w /dev/kvm ]] || die '/dev/kvm is not accessible to this user'
[[ -f "$FIRMWARE" && -r "$FIRMWARE" ]] || die "firmware is missing or unreadable: $FIRMWARE"
if [[ ! -f "$IMAGE" ]]; then
    printf 'Create a disposable raw copy first (this can require over 100 GB):\n' >&2
    printf '  qemu-img convert -p -O raw -S 4k /home/test_images/intel/tdx-guest-ubuntu-24.04-intel.qcow2 %q\n' "$IMAGE" >&2
    die "raw test image is missing: $IMAGE"
fi
[[ -r "$IMAGE" && -w "$IMAGE" ]] || die "the disposable image must be readable and writable: $IMAGE"
IMAGE_FORMAT="$(qemu-img info --output=json "$IMAGE" | python3 -c 'import json,sys; print(json.load(sys.stdin)["format"])')"
[[ "$IMAGE_FORMAT" == raw ]] || die "expected an uncompressed raw copy, got $IMAGE_FORMAT: $IMAGE"

if [[ -z "$LOG_DIR" ]]; then
    LOG_DIR="/tmp/tdx-interactive-$(date +%Y%m%d-%H%M%S)-$$"
fi
mkdir -p -- "$LOG_DIR"
LOG_DIR="$(cd -- "$LOG_DIR" && pwd)"
BUILD_LOG="$LOG_DIR/build.log"
VMM_LOG="$LOG_DIR/vmm.log"
CONSOLE_LOG="$LOG_DIR/console.log"
: > "$VMM_LOG"
: > "$CONSOLE_LOG"

if ((BUILD)); then
    printf 'Building TDX binary (build log: %s)...\n' "$BUILD_LOG"
    if ! (cd "$ROOT" && env PATH="/usr/bin:/bin:$PATH" LD_LIBRARY_PATH= \
        LIBRARY_PATH="${LIBRARY_PATH:+$LIBRARY_PATH:}$HOME/lib" \
        cargo build --features tdx,kvm) > "$BUILD_LOG" 2>&1; then
        die "TDX build failed; see $BUILD_LOG"
    fi
fi
[[ -x "$ROOT/target/debug/cube-hypervisor" ]] || die 'cube-hypervisor binary is missing'

# The VMM puts stdin in raw mode. Restore the user's terminal on normal exit
# and on shell termination; no password or key material is handled here.
TTY_STATE="$(stty -g)"
restore_tty() {
    stty "$TTY_STATE" < /dev/tty 2>/dev/null || true
}
trap restore_tty EXIT

printf 'Firmware: %s\nWritable test copy: %s\n' "$FIRMWARE" "$IMAGE"
printf 'VMM log: %s\nhvc0 log: %s\n' "$VMM_LOG" "$CONSOLE_LOG"
printf 'ttyS0 is connected to this terminal. Wait for login; user in this image: tdx.\n'
printf 'No timeout is set. To stop gracefully, run poweroff inside the guest.\n\n'

# Keep the VMM in the foreground so stdin/stdout remain a real interactive TTY.
env LD_LIBRARY_PATH= "$ROOT/target/debug/cube-hypervisor" \
    --log-file "$VMM_LOG" \
    --platform tdx=on \
    --firmware "$FIRMWARE" \
    --cpus boot=1 \
    --memory size=1G \
    --disk "path=$IMAGE" \
    --serial tty \
    --console "file=$CONSOLE_LOG" \
    -v
