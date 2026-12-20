#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
DEVICES_JSON="${REPO_ROOT}/configs/devices.json"
PACKAGES_FILE="${REPO_ROOT}/configs/packages.txt"
FILES_SRC="${REPO_ROOT}/files"

PASSWALL_KEY_URL="https://master.dl.sourceforge.net/project/openwrt-passwall-build/apk.pub"
PASSWALL_FEED_BASE="https://master.dl.sourceforge.net/project/openwrt-passwall-build/releases"
IMMORTALWRT_BASE="https://downloads.immortalwrt.org/releases"

DEVICE=""
ALL_DEVICES=0
VERSION="auto"
ROOTFS_SIZE="1024"
OUT_DIR="${REPO_ROOT}/dist"
WORK_DIR="${REPO_ROOT}/.work"
DRY_RUN=0

usage() {
	cat <<EOF
Usage: $(basename "$0") (--device <id> | --all --dry-run) [options]

Options:
  --device <id>        Device ID from configs/devices.json
  --all                Process all devices (only valid with --dry-run)
  --version <ver>      ImmortalWrt version or 'auto' (default: auto)
  --rootfs-size <MB>   EXT4 rootfs partition size in MB (default: 1024)
  --out-dir <dir>      Output directory (default: <repo>/dist)
  --work-dir <dir>     Working/cache directory (default: <repo>/.work)
  --dry-run            Validate config, URLs, and print resolved command without building
  -h, --help           Show this help
EOF
}

while [ "$#" -gt 0 ]; do
	case "$1" in
		--device)
			[ "$#" -ge 2 ] || { echo "Error: --device requires an argument" >&2; exit 1; }
			DEVICE="$2"
			shift 2
			;;
		--all)
			ALL_DEVICES=1
			shift
			;;
		--version)
			[ "$#" -ge 2 ] || { echo "Error: --version requires an argument" >&2; exit 1; }
			VERSION="$2"
			shift 2
			;;
		--rootfs-size)
			[ "$#" -ge 2 ] || { echo "Error: --rootfs-size requires an argument" >&2; exit 1; }
			ROOTFS_SIZE="$2"
			shift 2
			;;
		--out-dir)
			[ "$#" -ge 2 ] || { echo "Error: --out-dir requires an argument" >&2; exit 1; }
			OUT_DIR="$2"
			shift 2
			;;
		--work-dir)
			[ "$#" -ge 2 ] || { echo "Error: --work-dir requires an argument" >&2; exit 1; }
			WORK_DIR="$2"
			shift 2
			;;
		--dry-run)
			DRY_RUN=1
			shift
			;;
		-h|--help)
			usage
			exit 0
			;;
		*)
			echo "Error: unknown argument: $1" >&2
			usage >&2
			exit 1
			;;
	esac
done

if [ "${ALL_DEVICES}" -eq 1 ]; then
	if [ "${DRY_RUN}" -ne 1 ]; then
		echo "Error: --all is only supported together with --dry-run" >&2
		exit 1
	fi
	if [ -n "${DEVICE}" ]; then
		echo "Error: specify either --device or --all, not both" >&2
		exit 1
	fi
elif [ -z "${DEVICE}" ]; then
	echo "Error: --device <id> is required (or --all --dry-run)" >&2
	usage >&2
	exit 1
fi

case "${ROOTFS_SIZE}" in
	''|*[!0-9]*|0)
		echo "Error: --rootfs-size must be a positive integer (MB), got: ${ROOTFS_SIZE}" >&2
		exit 1
		;;
esac

if [ ! -f "${DEVICES_JSON}" ]; then
	echo "Error: missing ${DEVICES_JSON}" >&2
	exit 1
fi
if [ ! -f "${PACKAGES_FILE}" ]; then
	echo "Error: missing ${PACKAGES_FILE}" >&2
	exit 1
fi

if [ "${VERSION}" = "auto" ]; then
	VERSION="$("${SCRIPT_DIR}/resolve-version.sh" --series 25.12)"
fi
SERIES="$(echo "${VERSION}" | awk -F. '{print $1 "." $2}')"

check_url_200() {
	local url="$1"
	local label="$2"
	local code
	code="$(curl -sSLI -o /dev/null -w '%{http_code}' --retry 3 --retry-delay 2 "${url}")"
	if [ "${code}" != "200" ]; then
		echo "Error: ${label} check failed (HTTP ${code}): ${url}" >&2
		return 1
	fi
	echo "[OK] HTTP 200 ${label}: ${url}"
}

read_base_packages() {
	grep -vE '^[[:space:]]*(#|$)' "${PACKAGES_FILE}" | sed 's/^[[:space:]]*//;s/[[:space:]]*$//'
}

patch_config_flag() {
	local cfg="$1"
	local key="$2"
	local desired="$3"
	if [ "${desired}" = "y" ]; then
		if grep -qE "^(# ${key} is not set|${key}=.*)" "${cfg}"; then
			sed -i "s|^\(# ${key} is not set\|${key}=.*\)|${key}=y|" "${cfg}"
		else
			echo "${key}=y" >> "${cfg}"
		fi
	else
		if grep -qE "^(# ${key} is not set|${key}=.*)" "${cfg}"; then
			sed -i "s|^\(# ${key} is not set\|${key}=.*\)|# ${key} is not set|" "${cfg}"
		else
			echo "# ${key} is not set" >> "${cfg}"
		fi
	fi
}

get_device_meta() {
	local dev_id="$1"
	python3 - "${DEVICES_JSON}" "${dev_id}" <<'PY'
import json, sys
devices_file, dev_id = sys.argv[1], sys.argv[2]
with open(devices_file, "r", encoding="utf-8") as f:
    devices = json.load(f)
for d in devices:
    if d["id"] == dev_id:
        print(d["target"])
        print(d["subtarget"])
        print(d["arch"])
        print(d["profile"])
        print(" ".join(d.get("extra_packages", [])))
        sys.exit(0)
print(f"Device ID not found: {dev_id}", file=sys.stderr)
sys.exit(1)
PY
}

list_all_device_ids() {
	python3 - "${DEVICES_JSON}" <<'PY'
import json, sys
with open(sys.argv[1], "r", encoding="utf-8") as f:
    for d in json.load(f):
        print(d["id"])
PY
}

build_package_list() {
	local extra_pkgs="$1"
	local pkg
	local list=""
	while IFS= read -r pkg; do
		[ -n "${pkg}" ] || continue
		case "${pkg}" in
			*=*)
				echo "Error: package entry must not contain '=' (ImageBuilder 25.12 FormatPackages bug): ${pkg}" >&2
				exit 1
				;;
		esac
		list="${list:+${list} }${pkg}"
	done < <(read_base_packages)

	for pkg in ${extra_pkgs}; do
		case "${pkg}" in
			*=*)
				echo "Error: extra package must not contain '=': ${pkg}" >&2
				exit 1
				;;
		esac
		list="${list:+${list} }${pkg}"
	done
	printf '%s' "${list}"
}

declare -A CHECKED_URLS=()
check_url_once() {
	local url="$1"
	local label="$2"
	if [ -n "${CHECKED_URLS["${url}"]+x}" ]; then
		echo "[OK] (cached) ${label}: ${url}"
		return 0
	fi
	check_url_200 "${url}" "${label}"
	CHECKED_URLS["${url}"]=1
}

run_for_device() {
	local dev_id="$1"
	local meta_lines=()
	mapfile -t meta_lines < <(get_device_meta "${dev_id}")
	local target="${meta_lines[0]}"
	local subtarget="${meta_lines[1]}"
	local arch="${meta_lines[2]}"
	local profile="${meta_lines[3]}"
	local extra_pkgs="${meta_lines[4]:-}"

	local packages
	packages="$(build_package_list "${extra_pkgs}")"

	local ib_name="immortalwrt-imagebuilder-${VERSION}-${target}-${subtarget}.Linux-x86_64"
	local ib_tarball="${ib_name}.tar.zst"
	local ib_url="${IMMORTALWRT_BASE}/${VERSION}/targets/${target}/${subtarget}/${ib_tarball}"
	local pw_feed_url="${PASSWALL_FEED_BASE}/packages-${SERIES}/${arch}/passwall2/packages.adb"

	local ib_dir="${WORK_DIR}/${ib_name}"
	local stage_files="${WORK_DIR}/files-${dev_id}"

	if [ "${DRY_RUN}" -eq 1 ]; then
		echo "=== DRY RUN: ${dev_id} (${target}/${subtarget}, arch=${arch}, profile=${profile}) ==="
		check_url_once "${ib_url}" "ImageBuilder (${target}/${subtarget})"
		check_url_once "${pw_feed_url}" "PassWall 2 feed (${arch})"
		check_url_once "${PASSWALL_KEY_URL}" "PassWall 2 apk.pub"
		echo "Resolved packages: ${packages}"
		echo "Command: make -C \"${ib_dir}\" image PROFILE=\"${profile}\" PACKAGES=\"${packages}\" FILES=\"${stage_files}\" ROOTFS_PARTSIZE=\"${ROOTFS_SIZE}\""
		echo ""
		return 0
	fi

	mkdir -p "${WORK_DIR}" "${OUT_DIR}/${dev_id}"
	local cached_tarball="${WORK_DIR}/${ib_tarball}"
	if [ ! -f "${cached_tarball}" ]; then
		echo "Downloading ${ib_url} ..."
		curl -fsSL --retry 3 --retry-delay 2 -o "${cached_tarball}.part" "${ib_url}"
		mv "${cached_tarball}.part" "${cached_tarball}"
	else
		echo "Reusing cached tarball ${cached_tarball}"
	fi

	if [ ! -d "${ib_dir}" ]; then
		echo "Extracting ${cached_tarball} ..."
		tar --zstd -xf "${cached_tarball}" -C "${WORK_DIR}"
	fi

	mkdir -p "${ib_dir}/keys"
	curl -fsSL --retry 3 --retry-delay 2 -o "${ib_dir}/keys/openwrt-passwall-build.pem" "${PASSWALL_KEY_URL}"

	# IMPORTANT: Only append passwall2/packages.adb (UI & translations).
	# Do NOT add passwall_packages/packages.adb to avoid sing-box 1.14 vs HomeProxy 1.12 mismatch.
	if ! grep -qxF "${pw_feed_url}" "${ib_dir}/repositories"; then
		echo "${pw_feed_url}" >> "${ib_dir}/repositories"
	fi

	# Stage FILES overlay for this device
	rm -rf "${stage_files}"
	mkdir -p "${stage_files}"
	cp -a "${FILES_SRC}/." "${stage_files}/"
	mkdir -p "${stage_files}/etc/apk/keys" "${stage_files}/etc/apk/repositories.d"
	cp -f "${ib_dir}/keys/openwrt-passwall-build.pem" "${stage_files}/etc/apk/keys/openwrt-passwall-build.pem"
	printf '%s\n' "${pw_feed_url}" > "${stage_files}/etc/apk/repositories.d/passwall2.list"
	if [ -d "${stage_files}/etc/uci-defaults" ]; then
		chmod 0755 "${stage_files}/etc/uci-defaults/"*
	fi

	# Configure ImageBuilder for EXT4-only bootable images
	local cfg="${ib_dir}/.config"
	patch_config_flag "${cfg}" "CONFIG_TARGET_ROOTFS_EXT4FS" "y"
	patch_config_flag "${cfg}" "CONFIG_TARGET_ROOTFS_SQUASHFS" "n"
	patch_config_flag "${cfg}" "CONFIG_ISO_IMAGES" "n"
	patch_config_flag "${cfg}" "CONFIG_VDI_IMAGES" "n"
	patch_config_flag "${cfg}" "CONFIG_VMDK_IMAGES" "n"
	patch_config_flag "${cfg}" "CONFIG_QCOW2_IMAGES" "n"
	patch_config_flag "${cfg}" "CONFIG_VHDX_IMAGES" "n"
	patch_config_flag "${cfg}" "CONFIG_TARGET_ROOTFS_TARGZ" "n"

	echo "Building ${dev_id} (ImmortalWrt ${VERSION}, ROOTFS_PARTSIZE=${ROOTFS_SIZE}MB) ..."
	make -C "${ib_dir}" image \
		PROFILE="${profile}" \
		PACKAGES="${packages}" \
		FILES="${stage_files}" \
		ROOTFS_PARTSIZE="${ROOTFS_SIZE}"

	local bin_dir="${ib_dir}/bin/targets/${target}/${subtarget}"
	local dev_out="${OUT_DIR}/${dev_id}"
	rm -rf "${dev_out}"
	mkdir -p "${dev_out}"

	local copied=0
	shopt -s nullglob
	local f
	for f in "${bin_dir}"/*ext4*.img.gz; do
		case "$(basename "${f}")" in
			*-rootfs.img.gz) continue ;;
		esac
		cp -f "${f}" "${dev_out}/"
		copied=$((copied + 1))
	done
	for f in "${bin_dir}"/*.manifest; do
		cp -f "${f}" "${dev_out}/immortalwrt-${VERSION}-${dev_id}.manifest"
		break
	done
	shopt -u nullglob

	if [ "${copied}" -eq 0 ]; then
		echo "Error: no bootable *ext4*.img.gz images found in ${bin_dir}" >&2
		exit 1
	fi

	(
		cd "${dev_out}"
		sha256sum *.img.gz > sha256sums.txt
	)
	echo "Finished ${dev_id}: ${copied} image(s) written to ${dev_out}"
}

if [ "${ALL_DEVICES}" -eq 1 ]; then
	while IFS= read -r dev_id; do
		run_for_device "${dev_id}"
	done < <(list_all_device_ids)
else
	run_for_device "${DEVICE}"
fi
