#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Copyright (c) 2026 Tencent Inc.

set -euo pipefail

REPO_ROOT="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)"
OUTPUT="${TDX_FIRMWARE_OUTPUT:-${REPO_ROOT}/_output/tdx-test/td-shim.bin}"
REF="${TD_SHIM_REF:-lazy-accept}"
REPOSITORY="https://github.com/Hsy-Intel/td-shim.git"
FORCE=0

usage() {
	cat <<'EOF'
Usage: scripts/build-tdx-firmware.sh [OPTIONS]

Build td-shim.bin from Hsy-Intel/td-shim and its lazy-accept branch.

Options:
  --output <PATH>   Output path (default: _output/tdx-test/td-shim.bin)
  --ref <REF>       Branch, tag, or commit to build (default: lazy-accept)
  --force           Replace an existing output file
  -h, --help        Show this help message

Requires git, rustup, NASM, Clang, and LLVM ar. Rust 1.99.1 and the
x86_64-unknown-none target are installed through rustup if missing.
EOF
}

die() {
	printf 'ERROR: %s\n' "$*" >&2
	exit 1
}

while (($#)); do
	case "$1" in
	--output | --ref)
		(($# >= 2)) || die "$1 requires a value"
		case "$1" in
		--output) OUTPUT="$2" ;;
		--ref) REF="$2" ;;
		esac
		shift 2
		;;
	--force)
		FORCE=1
		shift
		;;
	-h | --help)
		usage
		exit 0
		;;
	*) die "unknown option: $1" ;;
	esac
done

case "$OUTPUT" in
/*) ;;
*) OUTPUT="${REPO_ROOT}/${OUTPUT}" ;;
esac
output_dir="$(dirname -- "$OUTPUT")"
mkdir -p -- "$output_dir"
output_dir="$(cd -- "$output_dir" && pwd -P)"
OUTPUT="${output_dir}/$(basename -- "$OUTPUT")"
case "$OUTPUT" in
"${REPO_ROOT}"/*) ;;
*) die "output path must be under the repository: $OUTPUT" ;;
esac
if [[ -e "$OUTPUT" && "$FORCE" -ne 1 ]]; then
	die "output already exists: $OUTPUT (pass --force to replace it)"
fi

for tool in git rustup nasm clang llvm-ar; do
	command -v "$tool" >/dev/null 2>&1 || die "required command not found: $tool"
done

mkdir -p -- "${REPO_ROOT}/_output"
work_dir="$(mktemp -d "${REPO_ROOT}/_output/.td-shim-build.XXXXXX")"
cleanup() {
	rm -rf -- "$work_dir"
}
trap cleanup EXIT

printf 'Cloning %s (%s)...\n' "$REPOSITORY" "$REF"
git clone --branch "$REF" --single-branch --recurse-submodules "$REPOSITORY" "${work_dir}/td-shim"
cd -- "${work_dir}/td-shim"

if ! rustup toolchain list | awk '$1 ~ /^1[.]99[.]1(-|$)/ { found = 1 } END { exit !found }'; then
	rustup toolchain install 1.99.1 --profile minimal
fi
rustup target add --toolchain 1.99.1 x86_64-unknown-none

git submodule update --init --recursive
./sh_script/preparation.sh

printf 'Building td-shim image with Rust 1.99.1...\n'
CC=clang \
	AR=llvm-ar \
	CC_x86_64_unknown_none=clang \
	AR_x86_64_unknown_none=llvm-ar \
	cargo +1.99.1 image --release

firmware="${work_dir}/td-shim/target/release/final.bin"
[[ -s "$firmware" ]] || die "td-shim build did not produce target/release/final.bin"
install -m 0644 -- "$firmware" "${OUTPUT}.tmp"
mv -f -- "${OUTPUT}.tmp" "$OUTPUT"
printf 'Built td-shim firmware: %s\n' "$OUTPUT"