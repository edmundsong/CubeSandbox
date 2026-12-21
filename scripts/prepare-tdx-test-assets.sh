#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Copyright (c) 2026 Tencent Inc.

set -euo pipefail

REPO_ROOT="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)"
CUBE_BASE_PATH="${CUBE_BASE_PATH:-/usr/local/services/cubetoolbox}"
BASE_OS="${TDX_BASE_OS:-${CUBE_BASE_PATH}/cube-image/cube-guest-image-cpu.img}"
BASE_OS_EXPLICIT=0
[[ -z "${TDX_BASE_OS:-}" ]] || BASE_OS_EXPLICIT=1
ROOTFS="${TDX_ROOTFS:-}"
ROOTFS_EXPLICIT=0
[[ -z "$ROOTFS" ]] || ROOTFS_EXPLICIT=1
ROOTFS_IMAGE_REF="${TDX_ROOTFS_IMAGE:-busybox:1.36.1}"
KERNEL_SRC="${KERNEL_SRC:-}"
KERNEL_SOURCE_TAG="${TDX_KERNEL_SOURCE_TAG:-6.6.119-49.6}"
OUTPUT_DIR="${TDX_TEST_ASSET_DIR:-${REPO_ROOT}/_output/tdx-test}"
KERNEL_OVERRIDE="${TDX_KERNEL:-}"
FORCE=0

usage() {
	cat <<'EOF'
Usage: scripts/prepare-tdx-test-assets.sh [OPTIONS]

Build local CubeSandbox TDX test assets without modifying deployment images.

Options:
  --base-os <PATH>       Guest image override (service image, release download, or local build)
  --rootfs <PATH>        Rootfs override (service rootfs or generated test image)
  --kernel <PATH>        Guest vmlinux to use instead of building OpenCloudOS
  --kernel-src <PATH>    Linux source tree to build when --kernel is not set
  --output-dir <DIR>     Output directory under the repository (default: _output/tdx-test)
  --force                Replace generated OS, agent, and env manifest outputs
  -h, --help             Show this help message

Environment overrides:
  CUBE_BASE_PATH, TDX_BASE_OS, TDX_ROOTFS, TDX_KERNEL, KERNEL_SRC,
	TDX_KERNEL_SOURCE_TAG, TDX_TEST_ASSET_DIR, TDX_ROOTFS_IMAGE

Without --kernel, the helper builds the pinned upstream OpenCloudOS kernel with
the TDX config into the asset output directory; it never reuses or overwrites
the default guest kernel. It also builds cube-agent from a fresh Cargo target
using the current checkout and verifies the TDX kernel-mediated vsock notify
path is present in the packaged cube-agent.ext4. If no base guest image exists,
it downloads the pinned guest-image release, falling back to
deploy/guest-image/Dockerfile. If no container rootfs exists,
it creates a minimal 4K ext4 test rootfs from TDX_ROOTFS_IMAGE (default:
busybox:1.36.1).
Use --kernel-src (or KERNEL_SRC) to build the kernel from a different source
tree, or --kernel (or TDX_KERNEL) to use an existing guest kernel.
EOF
}

die() {
	printf 'ERROR: %s\n' "$*" >&2
	exit 1
}

build_minimal_rootfs() (
	local output_path="$1" image_ref="$2"
	local work_dir container_id temp_image block_size
	work_dir="$(mktemp -d "${OUTPUT_DIR}/.rootfs-build.XXXXXX")"
	temp_image="$(mktemp "${OUTPUT_DIR}/.tdx-test-rootfs.XXXXXX")"
	container_id=""
	cleanup_rootfs_build() {
		[[ -z "$container_id" ]] || docker rm -f "$container_id" >/dev/null 2>&1 || true
		[[ -z "$work_dir" ]] || rm -rf -- "$work_dir"
		[[ -z "$temp_image" ]] || rm -f -- "$temp_image"
	}
	trap cleanup_rootfs_build EXIT

	printf 'Building minimal TDX test rootfs from %s...\n' "$image_ref"
	docker pull "$image_ref"
	container_id="$(docker create "$image_ref")"
	docker export --output "${work_dir}/rootfs.tar" "$container_id"
	docker rm "$container_id" >/dev/null
	container_id=""
	mkdir -p -- "${work_dir}/rootfs"
	tar -xf "${work_dir}/rootfs.tar" -C "${work_dir}/rootfs"
	truncate -s 64M "$temp_image"
	mkfs.ext4 -F -b 4096 -d "${work_dir}/rootfs" "$temp_image" >/dev/null
	block_size="$(dumpe2fs -h "$temp_image" 2>/dev/null | awk -F: '$1 == "Block size" { gsub(/[[:space:]]/, "", $2); print $2; exit }')"
	[[ "$block_size" == "4096" ]] || die "generated rootfs is not 4K-block ext4 (detected: ${block_size:-unknown})"
	for path in /bin/sh /bin/sleep; do
		stat_output="$(debugfs -R "stat $path" "$temp_image" 2>&1 || true)"
		[[ "$stat_output" == *"Inode:"* ]] || die "rootfs image $image_ref is missing $path"
	done
	mv -f -- "$temp_image" "$output_path"
	temp_image=""
	printf 'Built TDX test rootfs: %s\n' "$output_path"
)

download_pinned_base_guest_image() (
	local output_path="$1" release_tag archive_url work_dir archive extract_dir
	release_tag="$(bash "${REPO_ROOT}/scripts/read-release-assets.sh" | awk -F= '$1 == "GUEST_IMAGE_RELEASE_TAG" { print $2; exit }')"
	[[ "$release_tag" =~ ^[A-Za-z0-9._-]+$ ]] || return 1
	work_dir="$(mktemp -d "${OUTPUT_DIR}/.guest-image-download.XXXXXX")"
	trap 'rm -rf -- "$work_dir"' EXIT
	archive="${work_dir}/cube-guest-image-amd64.tar.gz"
	extract_dir="${work_dir}/extract"
	archive_url="https://cnb.cool/CubeSandbox/CubeSandbox/-/releases/download/${release_tag}/cube-guest-image-amd64.tar.gz"
	printf 'Downloading pinned guest image release %s...\n' "$release_tag"
	curl -fL --retry 2 --connect-timeout 10 --max-time 300 -o "$archive" "$archive_url" || return 1
	if ! tar -tzf "$archive" | awk '/^\// || /(^|\/)\.\.(\/|$)/ { bad = 1 } END { exit bad }'; then
		printf 'ERROR: guest image release archive contains an unsafe path\n' >&2
		return 1
	fi
	mkdir -p -- "$extract_dir"
	tar -xzf "$archive" -C "$extract_dir" --no-same-owner
	[[ -s "${extract_dir}/cube-guest-image-cpu.img" ]] || return 1
	install -D -m 0644 -- "${extract_dir}/cube-guest-image-cpu.img" "$output_path"
	printf 'Downloaded base guest image: %s\n' "$output_path"
)

[[ "$KERNEL_SOURCE_TAG" =~ ^[A-Za-z0-9._-]+$ ]] || die "invalid TDX_KERNEL_SOURCE_TAG: $KERNEL_SOURCE_TAG"

while (($#)); do
	case "$1" in
	--base-os | --rootfs | --kernel | --kernel-src | --output-dir)
		(($# >= 2)) || die "$1 requires a value"
		case "$1" in
		--base-os) BASE_OS="$2"; BASE_OS_EXPLICIT=1 ;;
		--rootfs) ROOTFS="$2"; ROOTFS_EXPLICIT=1 ;;
		--kernel) KERNEL_OVERRIDE="$2" ;;
		--kernel-src) KERNEL_SRC="$2" ;;
		--output-dir) OUTPUT_DIR="$2" ;;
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

case "$OUTPUT_DIR" in
/*) ;;
*) OUTPUT_DIR="${REPO_ROOT}/${OUTPUT_DIR}" ;;
esac
mkdir -p -- "$OUTPUT_DIR"
OUTPUT_DIR="$(cd -- "$OUTPUT_DIR" && pwd -P)"
case "$OUTPUT_DIR" in
"${REPO_ROOT}"/*) ;;
*) die "output directory must be under the repository: $OUTPUT_DIR" ;;
esac

GENERATED_BASE_OS="${OUTPUT_DIR}/base-guest-image/cube-guest-image-cpu.img"
GENERATED_ROOTFS="${OUTPUT_DIR}/tdx-test-rootfs.ext4"
BUILD_BASE_OS=0
BUILD_ROOTFS=0
if [[ -f "$BASE_OS" && -s "$BASE_OS" ]]; then
	BASE_OS="$(realpath -e -- "$BASE_OS")"
elif [[ "$BASE_OS_EXPLICIT" -eq 1 ]]; then
	die "base guest OS image not found: $BASE_OS"
elif [[ -f "$GENERATED_BASE_OS" && -s "$GENERATED_BASE_OS" ]]; then
	BASE_OS="$GENERATED_BASE_OS"
else
	BASE_OS="$GENERATED_BASE_OS"
	BUILD_BASE_OS=1
fi

if [[ -z "$ROOTFS" ]]; then
	shopt -s nullglob
	rootfs_candidates=("${CUBE_BASE_PATH}"/cubebox_os_image/*/*.ext4 "$GENERATED_ROOTFS" "${REPO_ROOT}"/_output/tdx-test/alpine-QSq1lGtK.ext4)
	shopt -u nullglob
	for candidate in "${rootfs_candidates[@]}"; do
		if [[ -s "$candidate" ]]; then
			ROOTFS="$candidate"
			break
		fi
	done
fi
if [[ -f "$ROOTFS" && -s "$ROOTFS" ]]; then
	ROOTFS="$(realpath -e -- "$ROOTFS")"
elif [[ "$ROOTFS_EXPLICIT" -eq 1 ]]; then
	die "container rootfs not found or empty: $ROOTFS"
else
	ROOTFS="$GENERATED_ROOTFS"
	BUILD_ROOTFS=1
fi

KERNEL_SOURCE_CACHE="${REPO_ROOT}/_output/kernel-source/opencloudos-${KERNEL_SOURCE_TAG}"
KERNEL_BUILD_DIR="${OUTPUT_DIR}/kernel-build"
DOWNLOAD_KERNEL_SOURCE=0
if [[ -n "$KERNEL_OVERRIDE" ]]; then
	[[ -f "$KERNEL_OVERRIDE" && -s "$KERNEL_OVERRIDE" ]] || die "guest kernel is not a non-empty file: $KERNEL_OVERRIDE"
	KERNEL_IMAGE="$(realpath -e -- "$KERNEL_OVERRIDE")"
else
	if [[ -n "$KERNEL_SRC" ]]; then
		[[ -d "$KERNEL_SRC" ]] || die "Linux kernel source tree not found: $KERNEL_SRC"
		KERNEL_SRC="$(realpath -e -- "$KERNEL_SRC")"
	else
		KERNEL_SRC="$KERNEL_SOURCE_CACHE"
		DOWNLOAD_KERNEL_SOURCE=1
	fi
	KERNEL_IMAGE="${KERNEL_BUILD_DIR}/vmlinux"
fi
printf 'Using TDX guest kernel: %s\n' "$KERNEL_IMAGE"

AGENT_BUILD_DIR=""
tmp_os=""
tmp_init=""
tmp_env=""
tmp_agent=""
cleanup() {
	for path in "$tmp_os" "$tmp_init" "$tmp_env" "$tmp_agent"; do
		[[ -z "$path" ]] || rm -f -- "$path"
	done
	if [[ -n "$AGENT_BUILD_DIR" ]]; then
		rm -rf -- "$AGENT_BUILD_DIR"
	fi
}
trap cleanup EXIT

OS_IMAGE="${OUTPUT_DIR}/cube-guest-image-cpu.img"
AGENT_IMAGE="${OUTPUT_DIR}/cube-agent.ext4"
FIRMWARE_IMAGE="${OUTPUT_DIR}/td-shim.bin"
ENV_FILE="${OUTPUT_DIR}/tdx-test-assets.env"
BUILD_FIRMWARE=1
for path in "$OS_IMAGE" "$AGENT_IMAGE" "$FIRMWARE_IMAGE" "${OUTPUT_DIR}/version" "${OUTPUT_DIR}/capabilities.json" "$ENV_FILE"; do
	if [[ "$path" == "$FIRMWARE_IMAGE" && -e "$path" && "$FORCE" -ne 1 ]]; then
		[[ -f "$path" && -s "$path" ]] || die "firmware output exists but is not a non-empty file: $path"
		BUILD_FIRMWARE=0
		continue
	fi
	if [[ -e "$path" && "$FORCE" -ne 1 ]]; then
		die "output already exists: $path (pass --force to replace generated assets)"
	fi
done
[[ "$BASE_OS" != "$OS_IMAGE" ]] || die "base OS and output OS must be different files"

for tool in make debugfs dumpe2fs cmp mktemp realpath install python3; do
	command -v "$tool" >/dev/null 2>&1 || die "required command not found: $tool"
done

if [[ "$BUILD_BASE_OS" -eq 1 ]]; then
	base_os_dir="$(dirname -- "$GENERATED_BASE_OS")"
	mkdir -p -- "$base_os_dir"
	if ! download_pinned_base_guest_image "$GENERATED_BASE_OS"; then
		printf 'Pinned guest-image download failed; building from deploy/guest-image/Dockerfile...\n'
		OUTPUT_DIR="$base_os_dir" \
		ONE_CLICK_WORK_ROOT="${base_os_dir}/.work" \
		ONE_CLICK_CUBE_INIT_BUILD_MODE=docker \
			bash "${REPO_ROOT}/deploy/one-click/build-guest-image.sh"
	fi
	[[ -s "$GENERATED_BASE_OS" ]] || die "base guest image build did not produce $GENERATED_BASE_OS"
fi

if [[ "$BUILD_ROOTFS" -eq 1 ]]; then
	for tool in docker tar truncate mkfs.ext4; do
		command -v "$tool" >/dev/null 2>&1 || die "required command not found: $tool (needed to build the test rootfs)"
	done
	build_minimal_rootfs "$GENERATED_ROOTFS" "$ROOTFS_IMAGE_REF"
	ROOTFS="$GENERATED_ROOTFS"
fi

block_size="$(dumpe2fs -h "$ROOTFS" 2>/dev/null | awk -F: '$1 == "Block size" { gsub(/[[:space:]]/, "", $2); print $2; exit }')"
[[ "$block_size" == "4096" ]] || die "container rootfs must be ext4 with 4096-byte blocks: $ROOTFS (detected: ${block_size:-unknown})"
for path in /bin/sh /bin/sleep; do
	stat_output="$(debugfs -R "stat $path" "$ROOTFS" 2>&1 || true)"
	[[ "$stat_output" == *"Inode:"* ]] || die "container rootfs is missing $path: $ROOTFS"
done

BASE_INIT_PATH=""
for candidate in /usr/sbin/init /sbin/init; do
	init_stat="$(debugfs -R "stat $candidate" "$BASE_OS" 2>&1 || true)"
	if [[ "$init_stat" == *"Inode:"* ]]; then
		BASE_INIT_PATH="$candidate"
		break
	fi
done
[[ -n "$BASE_INIT_PATH" ]] || die "base OS does not contain /usr/sbin/init or /sbin/init: $BASE_OS"

if [[ -z "$KERNEL_OVERRIDE" ]]; then
	if [[ "$DOWNLOAD_KERNEL_SOURCE" -eq 1 ]]; then
		command -v git >/dev/null 2>&1 || die "required command not found: git (needed to fetch the default TDX kernel source)"
		if [[ -f "${KERNEL_SRC}/Makefile" ]]; then
			printf 'Reusing cached OpenCloudOS kernel source: %s\n' "$KERNEL_SRC"
		elif [[ -e "$KERNEL_SRC" ]]; then
			die "kernel source cache exists but is incomplete: $KERNEL_SRC"
		else
			kernel_source_repository="https://cnb.cool/CubeSandbox/OpenCloudOS-Kernel.git"
			kernel_cache_parent="$(dirname -- "$KERNEL_SRC")"
			mkdir -p -- "$kernel_cache_parent"
			kernel_source_tmp="$(mktemp -d "${kernel_cache_parent}/.download.XXXXXX")"
			(
				trap 'rm -rf -- "$kernel_source_tmp"' EXIT
				git clone --depth 1 --single-branch --branch "$KERNEL_SOURCE_TAG" \
					"$kernel_source_repository" "${kernel_source_tmp}/source"
				[[ -f "${kernel_source_tmp}/source/Makefile" ]] || die "cloned kernel source has no Makefile"
				mv -- "${kernel_source_tmp}/source" "$KERNEL_SRC"
			)
		fi
	fi
	printf 'Building TDX guest kernel from %s...\n' "$KERNEL_SRC"
	make -C "$REPO_ROOT" guest-kernel-tdx KERNEL_SRC="$KERNEL_SRC" KERNEL_OUTPUT_DIR="$KERNEL_BUILD_DIR"
	[[ -s "$KERNEL_IMAGE" ]] || die "TDX kernel build did not produce $KERNEL_IMAGE"
fi

if [[ "$BUILD_FIRMWARE" -eq 1 ]]; then
	firmware_args=(--output "$FIRMWARE_IMAGE")
	if [[ "$FORCE" -eq 1 ]]; then
		firmware_args+=(--force)
	fi
	"${REPO_ROOT}/scripts/build-tdx-firmware.sh" "${firmware_args[@]}"
else
	printf 'Reusing existing TDX firmware: %s\n' "$FIRMWARE_IMAGE"
fi

printf 'Building cube-init and a fresh cube-agent.ext4 from the current checkout...\n'
make -C "$REPO_ROOT" cube-init
INIT_BIN="${REPO_ROOT}/_output/bin/cube-init"
[[ -x "$INIT_BIN" ]] || die "cube-init build output not found: $INIT_BIN"

mkdir -p -- "${REPO_ROOT}/_output/tdx-test"
AGENT_BUILD_DIR="$(mktemp -d "${REPO_ROOT}/_output/tdx-test/.agent-build.XXXXXX")"
agent_build_relative="${AGENT_BUILD_DIR#${REPO_ROOT}/}"
output_relative="${OUTPUT_DIR#${REPO_ROOT}/}"
agent_build_container="/workspace/${agent_build_relative}"
output_container="/workspace/${output_relative}"
agent_target_dir="${agent_build_container}/target"
agent_target_path="${agent_target_dir}/x86_64-unknown-linux-musl/release/cube-agent"
agent_bin_dir="${agent_build_container}/bin"
agent_bin_container="${agent_bin_dir}/cube-agent"
agent_bin="${AGENT_BUILD_DIR}/bin/cube-agent"
printf -v agent_target_dir_q '%q' "$agent_target_dir"
printf -v agent_target_path_q '%q' "$agent_target_path"
printf -v agent_bin_dir_q '%q' "$agent_bin_dir"
printf -v agent_bin_container_q '%q' "$agent_bin_container"
printf -v output_container_q '%q' "$output_container"
printf -v agent_work_root_q '%q' "${agent_build_container}/work"
builder_cmd="cd /workspace/agent && CARGO_TARGET_DIR=${agent_target_dir_q} make TARGET_PATH=${agent_target_path_q} -j1 && CARGO_TARGET_DIR=${agent_target_dir_q} make TARGET_PATH=${agent_target_path_q} BINDIR=${agent_bin_dir_q} install && OUTPUT_DIR=${output_container_q} ONE_CLICK_WORK_ROOT=${agent_work_root_q} ONE_CLICK_CUBE_AGENT_BIN=${agent_bin_container_q} bash /workspace/deploy/one-click/build-agent-ext4.sh"
make -C "$REPO_ROOT" builder-run BUILDER_CMD="$builder_cmd"
[[ -s "$agent_bin" ]] || die "fresh cube-agent build output not found: $agent_bin"
AGENT_IMAGE="${OUTPUT_DIR}/cube-agent.ext4"
[[ -s "$AGENT_IMAGE" ]] || die "cube-agent.ext4 build output not found: $AGENT_IMAGE"
AGENT_TDX_MARKER='notify vsock ready through the TDX guest kernel'
grep -aFq "$AGENT_TDX_MARKER" "$agent_bin" || die "fresh cube-agent is missing the TDX kernel-mediated vsock notification path"
tmp_agent="$(mktemp "${OUTPUT_DIR}/.cube-agent.verify.XXXXXX")"
debugfs -R "dump /cube-agent $tmp_agent" "$AGENT_IMAGE" >/dev/null 2>&1 || die "could not extract /cube-agent from $AGENT_IMAGE"
cmp -s "$agent_bin" "$tmp_agent" || die "packaged /cube-agent does not match the freshly built binary"
grep -aFq "$AGENT_TDX_MARKER" "$tmp_agent" || die "packaged cube-agent is missing the TDX kernel-mediated vsock notification path"
[[ -s "$FIRMWARE_IMAGE" ]] || die "td-shim firmware build output not found: $FIRMWARE_IMAGE"

tmp_os="$(mktemp "${OUTPUT_DIR}/.cube-guest-image-cpu.img.XXXXXX")"
tmp_init="$(mktemp "${OUTPUT_DIR}/.cube-init.verify.XXXXXX")"
tmp_env="$(mktemp "${OUTPUT_DIR}/.tdx-test-assets.env.XXXXXX")"

cp --reflink=auto -- "$BASE_OS" "$tmp_os"
rm_output="$(debugfs -w -R "rm $BASE_INIT_PATH" "$tmp_os" 2>&1)" || die "could not remove old init from copied guest image: $rm_output"
[[ "$rm_output" != *"File not found"* ]] || die "could not find /usr/sbin/init in copied guest image"
write_output="$(debugfs -w -R "write $INIT_BIN $BASE_INIT_PATH" "$tmp_os" 2>&1)" || die "could not inject current cube-init: $write_output"
[[ "$write_output" == *"Allocated inode:"* ]] || die "debugfs did not confirm writing cube-init: $write_output"
debugfs -w -R "set_inode_field $BASE_INIT_PATH mode 0100755" "$tmp_os" >/dev/null 2>&1
debugfs -R "dump $BASE_INIT_PATH $tmp_init" "$tmp_os" >/dev/null 2>&1
cmp -s "$INIT_BIN" "$tmp_init" || die "injected /usr/sbin/init does not match the current cube-init binary"
mv -f -- "$tmp_os" "$OS_IMAGE"

{
	printf 'export TDX_FIRMWARE=%q\n' "$FIRMWARE_IMAGE"
	printf 'export TDX_KERNEL=%q\n' "$KERNEL_IMAGE"
	printf 'export TDX_OS=%q\n' "$OS_IMAGE"
	printf 'export TDX_AGENT=%q\n' "$AGENT_IMAGE"
	printf 'export TDX_ROOTFS=%q\n' "$ROOTFS"
} >"$tmp_env"
mv -f -- "$tmp_env" "$ENV_FILE"

printf 'Prepared TDX test assets:\n'
printf '  Firmware: %s\n' "$FIRMWARE_IMAGE"
printf '  Kernel:   %s\n' "$KERNEL_IMAGE"
printf '  Guest OS: %s\n' "$OS_IMAGE"
printf '  Agent:    %s\n' "$AGENT_IMAGE"
printf '  Rootfs:   %s (reused, 4096-byte blocks)\n' "$ROOTFS"
printf '  Env file: %s\n' "$ENV_FILE"
printf 'Source the env file, then launch the TDX test.\n'