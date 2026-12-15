#!/usr/bin/env bash
set -euo pipefail

if [[ "${SKIP_TSNET_FETCH:-0}" == "1" ]]; then
  echo "Skipping TsnetMobile.xcframework fetch (SKIP_TSNET_FETCH=1)."
  exit 0
fi

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"

TSNET_VERSION="tsnet-mobile-v0.4.0"
TSNET_DOWNLOAD_BASE_URL="${TSNET_DOWNLOAD_BASE_URL:-https://github.com/Xu-Perry/SideLantern/releases/download/${TSNET_VERSION}}"
TSNET_ARCHIVE="TsnetMobile.xcframework.zip"
TSNET_SHA256="11bc00c18905e55baaf0961c9258aede916b18565d7a938c930ce5af4698899d"

FRAMEWORKS_DIR="${REPO_ROOT}/Frameworks"
TARGET_DIR="${FRAMEWORKS_DIR}/TsnetMobile.xcframework"
STAMP_FILE="${FRAMEWORKS_DIR}/.tsnet-mobile-sha256"

if [[ -d "${TARGET_DIR}" && -f "${STAMP_FILE}" ]]; then
  CURRENT_SHA256="$(tr -d '[:space:]' < "${STAMP_FILE}")"
  if [[ "${CURRENT_SHA256}" == "${TSNET_SHA256}" ]]; then
    echo "TsnetMobile.xcframework (${TSNET_VERSION}) is up to date."
    exit 0
  fi
fi

mkdir -p "${FRAMEWORKS_DIR}"
TMP_ZIP="$(mktemp "${TMPDIR:-/tmp}/TsnetMobile.XXXXXX.zip")"
trap 'rm -f "${TMP_ZIP}"' EXIT

URL="${TSNET_DOWNLOAD_BASE_URL%/}/${TSNET_ARCHIVE}"
echo "Downloading ${URL}..."
curl -fsSL "${URL}" -o "${TMP_ZIP}"

ACTUAL_SHA256="$(shasum -a 256 "${TMP_ZIP}" | awk '{print $1}')"
if [[ "${ACTUAL_SHA256}" != "${TSNET_SHA256}" ]]; then
  echo "ERROR: SHA256 mismatch for ${TSNET_ARCHIVE}" >&2
  echo "  expected: ${TSNET_SHA256}" >&2
  echo "  actual:   ${ACTUAL_SHA256}" >&2
  exit 1
fi

rm -rf "${TARGET_DIR}"
ditto -x -k "${TMP_ZIP}" "${FRAMEWORKS_DIR}"

if [[ ! -d "${TARGET_DIR}" ]]; then
  echo "ERROR: Extraction did not produce ${TARGET_DIR}" >&2
  exit 1
fi

printf '%s\n' "${TSNET_SHA256}" > "${STAMP_FILE}"
echo "Installed TsnetMobile.xcframework (${TSNET_VERSION})."
