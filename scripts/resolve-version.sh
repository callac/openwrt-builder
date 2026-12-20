#!/usr/bin/env bash
set -euo pipefail

SERIES="25.12"
FALLBACK=0
FALLBACK_VERSION="25.12.2"
RELEASES_URL="https://downloads.immortalwrt.org/releases/"

while [ "$#" -gt 0 ]; do
	case "$1" in
		--series)
			[ "$#" -ge 2 ] || { echo "Error: --series requires an argument" >&2; exit 1; }
			SERIES="$2"
			shift 2
			;;
		--fallback)
			FALLBACK=1
			shift
			;;
		-h|--help)
			cat <<EOF
Usage: $(basename "$0") [--series 25.12] [--fallback]
Resolve the latest ImmortalWrt point release in the given series.
EOF
			exit 0
			;;
		*)
			echo "Error: unknown argument: $1" >&2
			exit 1
			;;
	esac
done

ESCAPED_SERIES="${SERIES//./\\.}"
HTML=""
if ! HTML="$(curl -fsSL --retry 3 --retry-delay 2 "${RELEASES_URL}")"; then
	if [ "${FALLBACK}" -eq 1 ]; then
		echo "Warning: failed to query ${RELEASES_URL}; falling back to ${FALLBACK_VERSION}" >&2
		echo "${FALLBACK_VERSION}"
		exit 0
	fi
	echo "Error: failed to fetch ImmortalWrt releases index from ${RELEASES_URL}" >&2
	exit 1
fi

VERSION="$(printf '%s\n' "${HTML}" | grep -oE "${ESCAPED_SERIES}\\.[0-9]+" | sort -Vu | tail -n 1 || true)"
if [ -z "${VERSION}" ]; then
	if [ "${FALLBACK}" -eq 1 ]; then
		echo "Warning: no ${SERIES}.x release found; falling back to ${FALLBACK_VERSION}" >&2
		echo "${FALLBACK_VERSION}"
		exit 0
	fi
	echo "Error: could not resolve latest ${SERIES}.x release from ${RELEASES_URL}" >&2
	exit 1
fi

echo "${VERSION}"
