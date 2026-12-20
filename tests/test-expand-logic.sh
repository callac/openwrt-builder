#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
PT_SCRIPT="${REPO_ROOT}/files/etc/uci-defaults/70-rootpt-resize"
FS_SCRIPT="${REPO_ROOT}/files/etc/uci-defaults/80-rootfs-resize"
CUSTOM_SCRIPT="${REPO_ROOT}/files/etc/uci-defaults/99-custom-defaults"

TMP_ROOT="$(mktemp -d)"
ATTACHED_LOOPS=()

cleanup() {
	local dev
	for dev in "${ATTACHED_LOOPS[@]:-}"; do
		[ -n "${dev}" ] && losetup -d "${dev}" 2>/dev/null || true
	done
	rm -rf "${TMP_ROOT}"
}
trap cleanup EXIT

fail() {
	echo "FAIL: $1" >&2
	exit 1
}

pass() {
	echo "PASS: $1"
}

get_ext4_bytes() {
	local target="$1"
	dumpe2fs -h "${target}" 2>/dev/null | awk -F: '
		/^Block count:/ { gsub(/^[ \t]+/, "", $2); bc = $2 }
		/^Block size:/  { gsub(/^[ \t]+/, "", $2); bs = $2 }
		END {
			if (bc ~ /^[0-9]+$/ && bs ~ /^[0-9]+$/) print bc * bs
		}
	'
}

make_mock_env() {
	local case_dir="$1"
	local fstype="$2"
	local disk_name="$3"
	local part_name="$4"
	local part_num="$5"
	local root_start="$6"
	local root_size="$7"
	local disk_size="$8"
	local extra_sib_start="${9:-}"

	mkdir -p "${case_dir}/etc" "${case_dir}/tmp" "${case_dir}/dev" \
		"${case_dir}/sys/dev/block" \
		"${case_dir}/sys/block/${disk_name}/${part_name}"

	echo "${disk_size}" > "${case_dir}/sys/block/${disk_name}/size"
	echo "${part_num}" > "${case_dir}/sys/block/${disk_name}/${part_name}/partition"
	echo "${root_start}" > "${case_dir}/sys/block/${disk_name}/${part_name}/start"
	echo "${root_size}" > "${case_dir}/sys/block/${disk_name}/${part_name}/size"
	ln -sfn "../../block/${disk_name}/${part_name}" "${case_dir}/sys/dev/block/8:2"

	if [ -n "${extra_sib_start}" ]; then
		mkdir -p "${case_dir}/sys/block/${disk_name}/${disk_name}p3"
		echo "${extra_sib_start}" > "${case_dir}/sys/block/${disk_name}/${disk_name}p3/start"
	fi

	cat > "${case_dir}/mountinfo" <<EOF
1 0 0:1 / / rw - rootfs rootfs rw
2 1 8:2 / / rw,noatime - ${fstype} /dev/${part_name} rw
EOF
}

echo "=== 1. Syntax & config validation ==="
bash -n "${REPO_ROOT}/scripts/resolve-version.sh" \
	"${REPO_ROOT}/scripts/build.sh" \
	"${REPO_ROOT}/tests/test-expand-logic.sh"
sh -n "${PT_SCRIPT}" "${FS_SCRIPT}" "${CUSTOM_SCRIPT}"
python3 - "${REPO_ROOT}" <<'PY'
import json, os, sys, yaml

root = sys.argv[1]
with open(os.path.join(root, "configs", "devices.json"), "r", encoding="utf-8") as f:
    devices = json.load(f)
assert len(devices) == 6, f"Expected 6 devices, got {len(devices)}"
required = {"id", "name", "target", "subtarget", "arch", "profile", "extra_packages"}
for d in devices:
    assert required.issubset(d.keys()), f"Missing keys in {d}"
with open(os.path.join(root, ".github", "workflows", "build-firmware.yml"), "r", encoding="utf-8") as f:
    wf = yaml.safe_load(f)
assert "jobs" in wf and {"prepare", "build", "release"}.issubset(wf["jobs"].keys())
PY
pass "Syntax, JSON, and YAML checks"

echo "=== 2. Unit tests (mocked mountinfo & sysfs) ==="
# A: Non-ext4 rootfs skipped cleanly
CASE_A="${TMP_ROOT}/case-a"
make_mock_env "${CASE_A}" "squashfs" "sda" "sda2" "2" "34816" "262144" "524288"
MOUNTINFO_FILE="${CASE_A}/mountinfo" SYS_DEV_BLOCK="${CASE_A}/sys/dev/block" \
	MARKER_DIR="${CASE_A}/etc" TMP_DIR="${CASE_A}/tmp" DEV_PREFIX="${CASE_A}/dev" \
	DRY_RUN_REBOOT=1 sh "${PT_SCRIPT}" || fail "Case A exited non-zero"
[ ! -e "${CASE_A}/etc/rootpt-resize" ] || fail "Case A should not touch rootpt-resize"
pass "Case A: non-ext4 rootfs skipped"

# B: Sibling partition after root aborts safely
CASE_B="${TMP_ROOT}/case-b"
make_mock_env "${CASE_B}" "ext4" "nvme0n1" "nvme0n1p2" "2" "32768" "65536" "262144" "100000"
touch "${CASE_B}/dev/nvme0n1"
MOUNTINFO_FILE="${CASE_B}/mountinfo" SYS_DEV_BLOCK="${CASE_B}/sys/dev/block" \
	MARKER_DIR="${CASE_B}/etc" TMP_DIR="${CASE_B}/tmp" DEV_PREFIX="${CASE_B}/dev" \
	ALLOW_FILE_DISK=1 DRY_RUN_REBOOT=1 sh "${PT_SCRIPT}" || fail "Case B exited non-zero"
[ -e "${CASE_B}/etc/rootpt-resize" ] || fail "Case B should mark rootpt-resize"
[ ! -e "${CASE_B}/tmp/root-resize.rebooting" ] || fail "Case B should not trigger reboot"
pass "Case B: trailing sibling partition aborted safely"

# C: 80-rootfs-resize exits 1 before Boot 1 completes (no rootpt-resize marker)
CASE_C="${TMP_ROOT}/case-c"
make_mock_env "${CASE_C}" "ext4" "sda" "sda2" "2" "34816" "65536" "262144"
RC=0
MOUNTINFO_FILE="${CASE_C}/mountinfo" SYS_DEV_BLOCK="${CASE_C}/sys/dev/block" \
	MARKER_DIR="${CASE_C}/etc" TMP_DIR="${CASE_C}/tmp" DEV_PREFIX="${CASE_C}/dev" \
	SKIP_REMOUNT_RO=1 DRY_RUN_REBOOT=1 sh "${FS_SCRIPT}" || RC=$?
[ "${RC}" -eq 1 ] || fail "Case C expected exit 1, got ${RC}"
pass "Case C: 80-rootfs-resize exits 1 without rootpt-resize marker"

# D: 80-rootfs-resize exits 1 while root-resize.rebooting flag exists
touch "${CASE_C}/etc/rootpt-resize" "${CASE_C}/tmp/root-resize.rebooting"
RC=0
MOUNTINFO_FILE="${CASE_C}/mountinfo" SYS_DEV_BLOCK="${CASE_C}/sys/dev/block" \
	MARKER_DIR="${CASE_C}/etc" TMP_DIR="${CASE_C}/tmp" DEV_PREFIX="${CASE_C}/dev" \
	SKIP_REMOUNT_RO=1 DRY_RUN_REBOOT=1 sh "${FS_SCRIPT}" || RC=$?
[ "${RC}" -eq 1 ] || fail "Case D expected exit 1, got ${RC}"
pass "Case D: 80-rootfs-resize exits 1 during Boot 1 reboot window"

# E: Steady state exits 0 cleanly for both scripts
touch "${CASE_C}/etc/rootfs-resize"
rm -f "${CASE_C}/tmp/root-resize.rebooting"
MOUNTINFO_FILE="${CASE_C}/mountinfo" SYS_DEV_BLOCK="${CASE_C}/sys/dev/block" \
	MARKER_DIR="${CASE_C}/etc" TMP_DIR="${CASE_C}/tmp" DEV_PREFIX="${CASE_C}/dev" \
	DRY_RUN_REBOOT=1 sh "${PT_SCRIPT}" || fail "Case E (70) exited non-zero"
MOUNTINFO_FILE="${CASE_C}/mountinfo" SYS_DEV_BLOCK="${CASE_C}/sys/dev/block" \
	MARKER_DIR="${CASE_C}/etc" TMP_DIR="${CASE_C}/tmp" DEV_PREFIX="${CASE_C}/dev" \
	SKIP_REMOUNT_RO=1 DRY_RUN_REBOOT=1 sh "${FS_SCRIPT}" || fail "Case E (80) exited non-zero"
pass "Case E: steady state exits 0"

echo "=== 3. End-to-end MBR sparse disk expansion test ==="
MBR_DIR="${TMP_ROOT}/mbr"
MBR_IMG="${MBR_DIR}/dev/testmbr"
MBR_P2_START=34816
MBR_P2_INIT_SECTORS=65536 # 32 MiB
make_mock_env "${MBR_DIR}" "ext4" "testmbr" "testmbrp2" "2" \
	"${MBR_P2_START}" "${MBR_P2_INIT_SECTORS}" $((64 * 2048))

truncate -s 64M "${MBR_IMG}"
sfdisk "${MBR_IMG}" >/dev/null <<EOF
label: dos
unit: sectors

start=2048, size=32768, type=c, bootable
start=${MBR_P2_START}, size=${MBR_P2_INIT_SECTORS}, type=83
EOF

MBR_ID_BEFORE="$(sfdisk -d "${MBR_IMG}" | awk '/^label-id:/ {print $2}')"
MBR_EXT4="${TMP_ROOT}/mbr-part2.ext4"
truncate -s 32M "${MBR_EXT4}"
mkfs.ext4 -q -F -b 4096 "${MBR_EXT4}"
FS_BYTES_BEFORE="$(get_ext4_bytes "${MBR_EXT4}")"
dd if="${MBR_EXT4}" of="${MBR_IMG}" bs=512 seek="${MBR_P2_START}" conv=notrunc status=none

# Grow sparse disk from 64 MiB to 128 MiB
truncate -s 128M "${MBR_IMG}"
echo $((128 * 2048)) > "${MBR_DIR}/sys/block/testmbr/size"

MOUNTINFO_FILE="${MBR_DIR}/mountinfo" SYS_DEV_BLOCK="${MBR_DIR}/sys/dev/block" \
	MARKER_DIR="${MBR_DIR}/etc" TMP_DIR="${MBR_DIR}/tmp" DEV_PREFIX="${MBR_DIR}/dev" \
	ALLOW_FILE_DISK=1 DRY_RUN_REBOOT=1 sh "${PT_SCRIPT}" || fail "MBR 70-rootpt-resize failed"

[ -e "${MBR_DIR}/etc/rootpt-resize" ] || fail "MBR missing rootpt-resize marker"
[ -e "${MBR_DIR}/tmp/root-resize.rebooting" ] || fail "MBR missing rebooting marker"

MBR_ID_AFTER="$(sfdisk -d "${MBR_IMG}" | awk '/^label-id:/ {print $2}')"
[ "${MBR_ID_BEFORE}" = "${MBR_ID_AFTER}" ] || fail "MBR label-id changed: ${MBR_ID_BEFORE} -> ${MBR_ID_AFTER}"

read -r MBR_NEW_START MBR_NEW_SECTORS < <(sfdisk -d "${MBR_IMG}" | awk -F'[,= ]+' '
	/testmbr2/ || /testmbrp2/ {
		for (i=1; i<=NF; i++) {
			if ($i == "start") s = $(i+1)
			if ($i == "size") z = $(i+1)
		}
		print s, z
	}
')
[ "${MBR_NEW_START}" = "${MBR_P2_START}" ] || fail "MBR part2 start changed: ${MBR_P2_START} -> ${MBR_NEW_START}"
[ "${MBR_NEW_SECTORS}" -gt $((100 * 2048)) ] || fail "MBR part2 did not expand enough: ${MBR_NEW_SECTORS} sectors"
pass "MBR partition expanded cleanly (start=${MBR_NEW_START}, sectors=${MBR_NEW_SECTORS})"

# Simulate Boot 2 for MBR filesystem resize
rm -f "${MBR_DIR}/tmp/root-resize.rebooting"
echo "${MBR_NEW_SECTORS}" > "${MBR_DIR}/sys/block/testmbr/testmbrp2/size"
MBR_LOOP="$(losetup -f --show -o $((MBR_NEW_START * 512)) --sizelimit $((MBR_NEW_SECTORS * 512)) "${MBR_IMG}")"
ATTACHED_LOOPS+=("${MBR_LOOP}")
ln -sfn "${MBR_LOOP}" "${MBR_DIR}/dev/testmbrp2"

MOUNTINFO_FILE="${MBR_DIR}/mountinfo" SYS_DEV_BLOCK="${MBR_DIR}/sys/dev/block" \
	MARKER_DIR="${MBR_DIR}/etc" TMP_DIR="${MBR_DIR}/tmp" DEV_PREFIX="${MBR_DIR}/dev" \
	SKIP_REMOUNT_RO=1 DRY_RUN_REBOOT=1 sh "${FS_SCRIPT}" || fail "MBR 80-rootfs-resize failed"

[ -e "${MBR_DIR}/etc/rootfs-resize" ] || fail "MBR missing rootfs-resize marker"
MBR_FS_BYTES_AFTER="$(get_ext4_bytes "${MBR_LOOP}")"
[ "${MBR_FS_BYTES_AFTER}" -gt $((FS_BYTES_BEFORE * 3)) ] || fail "MBR ext4 did not grow enough: ${FS_BYTES_BEFORE} -> ${MBR_FS_BYTES_AFTER}"
e2fsck -fn "${MBR_LOOP}" >/dev/null || fail "MBR e2fsck -fn failed"
losetup -d "${MBR_LOOP}"
ATTACHED_LOOPS=()
pass "MBR ext4 resized cleanly (${FS_BYTES_BEFORE} -> ${MBR_FS_BYTES_AFTER} bytes) & e2fsck clean"

echo "=== 4. End-to-end GPT sparse disk expansion test (Rockchip/UEFI gap) ==="
GPT_DIR="${TMP_ROOT}/gpt"
GPT_IMG="${GPT_DIR}/dev/testgpt"
GPT_P1_START=32768 # Reserved U-Boot area (16 MiB)
GPT_P2_START=65536 # 32 MiB
GPT_P2_INIT_SECTORS=65536 # 32 MiB
make_mock_env "${GPT_DIR}" "ext4" "testgpt" "testgptp2" "2" \
	"${GPT_P2_START}" "${GPT_P2_INIT_SECTORS}" $((80 * 2048))

truncate -s 80M "${GPT_IMG}"
sgdisk -Z "${GPT_IMG}" >/dev/null
sgdisk -n 1:${GPT_P1_START}:+16M -t 1:EF00 -c 1:boot \
	-n 2:${GPT_P2_START}:+32M -t 2:8300 -c 2:rootfs "${GPT_IMG}" >/dev/null

GPT_P1_BEFORE="$(sgdisk -i 1 "${GPT_IMG}" | awk '/^First sector:/ {print $3}')"
GPT_P2_BEFORE="$(sgdisk -i 2 "${GPT_IMG}" | awk '/^First sector:/ {print $3}')"
GPT_UUID_BEFORE="$(sgdisk -i 2 "${GPT_IMG}" | awk '/^Partition unique GUID:/ {print $4}')"

GPT_EXT4="${TMP_ROOT}/gpt-part2.ext4"
truncate -s 32M "${GPT_EXT4}"
mkfs.ext4 -q -F -b 4096 "${GPT_EXT4}"
GPT_FS_BEFORE="$(get_ext4_bytes "${GPT_EXT4}")"
dd if="${GPT_EXT4}" of="${GPT_IMG}" bs=512 seek="${GPT_P2_START}" conv=notrunc status=none

# Grow sparse disk from 80 MiB to 144 MiB
truncate -s 144M "${GPT_IMG}"
echo $((144 * 2048)) > "${GPT_DIR}/sys/block/testgpt/size"

MOUNTINFO_FILE="${GPT_DIR}/mountinfo" SYS_DEV_BLOCK="${GPT_DIR}/sys/dev/block" \
	MARKER_DIR="${GPT_DIR}/etc" TMP_DIR="${GPT_DIR}/tmp" DEV_PREFIX="${GPT_DIR}/dev" \
	ALLOW_FILE_DISK=1 DRY_RUN_REBOOT=1 sh "${PT_SCRIPT}" || fail "GPT 70-rootpt-resize failed"

[ -e "${GPT_DIR}/etc/rootpt-resize" ] || fail "GPT missing rootpt-resize marker"
[ -e "${GPT_DIR}/tmp/root-resize.rebooting" ] || fail "GPT missing rebooting marker"

sgdisk -v "${GPT_IMG}" | grep -q "No problems found" || fail "GPT verification failed after resize"
GPT_P1_AFTER="$(sgdisk -i 1 "${GPT_IMG}" | awk '/^First sector:/ {print $3}')"
GPT_P2_AFTER="$(sgdisk -i 2 "${GPT_IMG}" | awk '/^First sector:/ {print $3}')"
GPT_UUID_AFTER="$(sgdisk -i 2 "${GPT_IMG}" | awk '/^Partition unique GUID:/ {print $4}')"
GPT_NEW_SECTORS="$(sgdisk -i 2 "${GPT_IMG}" | awk '/^Partition size:/ {print $3}')"

[ "${GPT_P1_BEFORE}" = "${GPT_P1_AFTER}" ] || fail "GPT part1 start changed: ${GPT_P1_BEFORE} -> ${GPT_P1_AFTER}"
[ "${GPT_P2_BEFORE}" = "${GPT_P2_AFTER}" ] || fail "GPT part2 start changed: ${GPT_P2_BEFORE} -> ${GPT_P2_AFTER}"
[ "${GPT_UUID_BEFORE}" = "${GPT_UUID_AFTER}" ] || fail "GPT part2 PARTUUID changed: ${GPT_UUID_BEFORE} -> ${GPT_UUID_AFTER}"
[ "${GPT_NEW_SECTORS}" -gt $((105 * 2048)) ] || fail "GPT part2 did not expand enough: ${GPT_NEW_SECTORS} sectors"
pass "GPT partition expanded cleanly (backup GPT fixed, starts & PARTUUID preserved, sectors=${GPT_NEW_SECTORS})"

# Simulate Boot 2 for GPT filesystem resize
rm -f "${GPT_DIR}/tmp/root-resize.rebooting"
echo "${GPT_NEW_SECTORS}" > "${GPT_DIR}/sys/block/testgpt/testgptp2/size"
GPT_LOOP="$(losetup -f --show -o $((GPT_P2_AFTER * 512)) --sizelimit $((GPT_NEW_SECTORS * 512)) "${GPT_IMG}")"
ATTACHED_LOOPS+=("${GPT_LOOP}")
ln -sfn "${GPT_LOOP}" "${GPT_DIR}/dev/testgptp2"

MOUNTINFO_FILE="${GPT_DIR}/mountinfo" SYS_DEV_BLOCK="${GPT_DIR}/sys/dev/block" \
	MARKER_DIR="${GPT_DIR}/etc" TMP_DIR="${GPT_DIR}/tmp" DEV_PREFIX="${GPT_DIR}/dev" \
	SKIP_REMOUNT_RO=1 DRY_RUN_REBOOT=1 sh "${FS_SCRIPT}" || fail "GPT 80-rootfs-resize failed"

[ -e "${GPT_DIR}/etc/rootfs-resize" ] || fail "GPT missing rootfs-resize marker"
GPT_FS_AFTER="$(get_ext4_bytes "${GPT_LOOP}")"
[ "${GPT_FS_AFTER}" -gt $((GPT_FS_BEFORE * 3)) ] || fail "GPT ext4 did not grow enough: ${GPT_FS_BEFORE} -> ${GPT_FS_AFTER}"
e2fsck -fn "${GPT_LOOP}" >/dev/null || fail "GPT e2fsck -fn failed"
losetup -d "${GPT_LOOP}"
ATTACHED_LOOPS=()
pass "GPT ext4 resized cleanly (${GPT_FS_BEFORE} -> ${GPT_FS_AFTER} bytes) & e2fsck clean"

echo "=== 5. Regression test for patch_config_flag in scripts/build.sh ==="
CFG_TEST="${TMP_ROOT}/test.config"
cat > "${CFG_TEST}" <<'EOF'
# CONFIG_TARGET_ROOTFS_EXT4FS is not set
CONFIG_TARGET_ROOTFS_SQUASHFS=y
CONFIG_QCOW2_IMAGES=y
EOF
PATCH_FN="$(sed -n '/^patch_config_flag()/,/^}/p' "${REPO_ROOT}/scripts/build.sh")"
[ -n "${PATCH_FN}" ] || fail "Could not extract patch_config_flag from build.sh"
eval "${PATCH_FN}"
patch_config_flag "${CFG_TEST}" "CONFIG_TARGET_ROOTFS_EXT4FS" "y"
patch_config_flag "${CFG_TEST}" "CONFIG_TARGET_ROOTFS_SQUASHFS" "n"
patch_config_flag "${CFG_TEST}" "CONFIG_QCOW2_IMAGES" "n"
grep -qx 'CONFIG_TARGET_ROOTFS_EXT4FS=y' "${CFG_TEST}" || fail "EXT4FS not enabled in patched config"
grep -qx '# CONFIG_TARGET_ROOTFS_SQUASHFS is not set' "${CFG_TEST}" || fail "SQUASHFS not disabled in patched config"
grep -qx '# CONFIG_QCOW2_IMAGES is not set' "${CFG_TEST}" || fail "QCOW2 not disabled in patched config"
! grep -qx 'CONFIG_TARGET_ROOTFS_SQUASHFS=y' "${CFG_TEST}" || fail "Stale SQUASHFS=y left in config"
! grep -qx 'CONFIG_QCOW2_IMAGES=y' "${CFG_TEST}" || fail "Stale QCOW2=y left in config"
pass "patch_config_flag regression test passed"

echo ""
echo "ALL TESTS PASSED"
