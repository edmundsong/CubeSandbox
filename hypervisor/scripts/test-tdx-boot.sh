#!/usr/bin/env bash
# Bounded TDVF/OVMF boot smoke test. Never points the VM at the original qcow2.
set -euo pipefail

ROOT="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
FIRMWARE="${TDX_FIRMWARE:-/usr/share/edk2/ovmf/OVMF.inteltdx.fd}"
IMAGE="${TDX_IMAGE:-/tmp/tdx-guest-uncompressed.raw}"
SECONDS_TO_RUN="${TDX_SECONDS:-60}"
LOG_DIR="${TDX_LOG_DIR:-}"
BUILD=1
SECCOMP=0

usage() {
    printf 'Usage: %s [--firmware FILE] [--image RAW_FILE] [--seconds N] [--log-dir DIR] [--no-build] [--seccomp]\n' "$0"
    printf '\nBoots a TDVF guest for a bounded time and checks for Intel TDX and a login prompt.\n'
    printf 'The raw disk is opened WRITABLE. Use a disposable copy, not your original image.\n'
    printf 'Defaults: firmware=%s, image=%s, seconds=%s\n' "$FIRMWARE" "$IMAGE" "$SECONDS_TO_RUN"
}

die() {
    printf 'ERROR: %s\n' "$*" >&2
    exit 1
}

while (($#)); do
    case "$1" in
        --firmware|--image|--seconds|--log-dir)
            (($# >= 2)) || die "$1 requires a value"
            case "$1" in
                --firmware) FIRMWARE="$2" ;;
                --image) IMAGE="$2" ;;
                --seconds) SECONDS_TO_RUN="$2" ;;
                --log-dir) LOG_DIR="$2" ;;
            esac
            shift 2
            ;;
        --no-build) BUILD=0; shift ;;
        --seccomp) SECCOMP=1; shift ;;
        -h|--help) usage; exit 0 ;;
        *) die "unknown option: $1" ;;
    esac
done

[[ "$SECONDS_TO_RUN" =~ ^[1-9][0-9]*$ ]] || die '--seconds must be a positive integer'
for cmd in cargo qemu-img python3; do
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
    LOG_DIR="/tmp/tdx-boot-$(date +%Y%m%d-%H%M%S)-$$"
fi
mkdir -p -- "$LOG_DIR"
LOG_DIR="$(cd -- "$LOG_DIR" && pwd)"
BUILD_LOG="$LOG_DIR/build.log"
VMM_LOG="$LOG_DIR/vmm.log"
FIRMWARE_LOG="$LOG_DIR/firmware.log"
SERIAL_LOG="$LOG_DIR/serial.log"
CONSOLE_LOG="$LOG_DIR/console.log"
: > "$VMM_LOG"
: > "$FIRMWARE_LOG"
: > "$SERIAL_LOG"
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
SECCOMP_ARGS=()
if ((SECCOMP)); then
    SECCOMP_ARGS=(--seccomp true --coredump limit=0)
fi

printf 'Firmware: %s\nWritable test copy: %s\nLogs: %s\n' "$FIRMWARE" "$IMAGE" "$LOG_DIR"
printf 'Starting a %s-second bounded boot test...\n' "$SECONDS_TO_RUN"
VM_STATUS="$(python3 - "$SECONDS_TO_RUN" "$FIRMWARE_LOG" "$ROOT/target/debug/cube-hypervisor" \
    "${SECCOMP_ARGS[@]}" \
    --log-file "$VMM_LOG" \
    --platform tdx=on \
    --firmware "$FIRMWARE" \
    --cpus boot=1 \
    --memory size=1G \
    --disk "path=$IMAGE" \
    --serial "file=$SERIAL_LOG" \
    --console "file=$CONSOLE_LOG" \
    -v <<'PY'
import subprocess
import sys

seconds = int(sys.argv[1])
log_path = sys.argv[2]
command = sys.argv[3:]
with open(log_path, 'wb') as log:
    process = subprocess.Popen(command, stdout=log, stderr=subprocess.STDOUT)
    try:
        status = process.wait(timeout=seconds)
    except subprocess.TimeoutExpired:
        process.terminate()
        try:
            process.wait(timeout=3)
        except subprocess.TimeoutExpired:
            process.kill()
            process.wait()
        status = 124
    except KeyboardInterrupt:
        process.terminate()
        try:
            process.wait(timeout=3)
        except subprocess.TimeoutExpired:
            process.kill()
            process.wait()
        raise
print(status)
PY
)"

printf 'VMM exit status: %s (124 means the bounded test stopped a running guest)\n' "$VM_STATUS"
case "$VM_STATUS" in
    0|124) ;;
    *) die "VMM exited abnormally (status $VM_STATUS); inspect $VMM_LOG and $FIRMWARE_LOG" ;;
esac
if grep -Fq 'tdx: Guest detected' "$SERIAL_LOG" && \
   grep -Fq 'Memory Encryption Features active: Intel TDX' "$SERIAL_LOG" && \
   { grep -Fq 'login:' "$SERIAL_LOG" || grep -Fq 'login:' "$CONSOLE_LOG"; }; then
    printf 'PASS: Intel TDX guest reached a login prompt.\n'
    printf 'Serial log: %s\nVirtio console: %s\nFirmware output: %s\nVMM log: %s\n' \
        "$SERIAL_LOG" "$CONSOLE_LOG" "$FIRMWARE_LOG" "$VMM_LOG"
    exit 0
fi

printf 'FAIL: TDX identification and login were not both observed.\n' >&2
printf 'Inspect %s, %s, %s, and %s\n' "$SERIAL_LOG" "$CONSOLE_LOG" "$FIRMWARE_LOG" "$VMM_LOG" >&2
exit 1
