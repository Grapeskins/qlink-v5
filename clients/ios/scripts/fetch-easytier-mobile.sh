#!/usr/bin/env bash
set -euo pipefail

if [[ "${SKIP_EASYTIER_FETCH:-0}" == "1" ]]; then
  echo "Skipping EasytierMobile.xcframework fetch (SKIP_EASYTIER_FETCH=1)."
  exit 0
fi

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"

EASYTIER_VERSION="${EASYTIER_VERSION:-easytier-mobile-v0.1.0}"
EASYTIER_DOWNLOAD_BASE_URL="${EASYTIER_DOWNLOAD_BASE_URL:-https://github.com/Xu-Perry/SideLantern/releases/download/${EASYTIER_VERSION}}"
EASYTIER_ARCHIVE="${EASYTIER_ARCHIVE:-EasytierMobile.xcframework.zip}"
EASYTIER_SHA256="${EASYTIER_SHA256:-21820f6707bebabc0a2fddd7a71a283c66cde2bf2cf6566f2461ed82c5f74d26}"

FRAMEWORKS_DIR="${REPO_ROOT}/Frameworks"
TARGET_DIR="${FRAMEWORKS_DIR}/EasytierMobile.xcframework"
STAMP_FILE="${FRAMEWORKS_DIR}/.easytier-mobile-sha256"
NATIVE_BUILD_SCRIPT="${REPO_ROOT}/../../desktop/native/easytier-mobile/build.sh"

# If EasytierMobile.xcframework is already installed locally:
# - If a stamp file exists and matches EASYTIER_SHA256, it is up to date.
# - If no stamp file exists, preserve the locally built artifact (e.g. via desktop/native/easytier-mobile/build.sh).
if [[ -d "${TARGET_DIR}" && -f "${TARGET_DIR}/Info.plist" ]]; then
  if [[ -f "${STAMP_FILE}" ]]; then
    CURRENT_SHA256="$(tr -d '[:space:]' < "${STAMP_FILE}")"
    if [[ "${CURRENT_SHA256}" == "${EASYTIER_SHA256}" ]]; then
      echo "EasytierMobile.xcframework (${EASYTIER_VERSION}) is up to date."
      exit 0
    fi
  else
    echo "EasytierMobile.xcframework is already present locally at ${TARGET_DIR}."
    exit 0
  fi
fi

# 1. Download & SHA256-verify if download URL variables are configured.
DOWNLOAD_URL=""
REQUIRE_SHA256=0
if [[ -n "${EASYTIER_DOWNLOAD_URL:-}" ]]; then
  DOWNLOAD_URL="${EASYTIER_DOWNLOAD_URL}"
elif [[ -n "${EASYTIER_DOWNLOAD_BASE_URL:-}" && -n "${EASYTIER_VERSION:-}" && -n "${EASYTIER_SHA256:-}" ]]; then
  BASE_URL="${EASYTIER_DOWNLOAD_BASE_URL%/}"
  if [[ "${BASE_URL}" == *"/${EASYTIER_VERSION}" ]]; then
    DOWNLOAD_URL="${BASE_URL}/${EASYTIER_ARCHIVE}"
  else
    DOWNLOAD_URL="${BASE_URL}/${EASYTIER_VERSION}/${EASYTIER_ARCHIVE}"
  fi
  REQUIRE_SHA256=1
fi

if [[ -n "${DOWNLOAD_URL}" ]]; then
  mkdir -p "${FRAMEWORKS_DIR}"
  TMP_ZIP="$(mktemp "${TMPDIR:-/tmp}/EasytierMobile.XXXXXX.zip")"
  trap 'rm -f "${TMP_ZIP}"' EXIT

  echo "Downloading ${DOWNLOAD_URL}..."
  curl -fsSL "${DOWNLOAD_URL}" -o "${TMP_ZIP}"

  ACTUAL_SHA256="$(shasum -a 256 "${TMP_ZIP}" | awk '{print $1}')"
  if [[ -n "${EASYTIER_SHA256:-}" ]]; then
    if [[ "${ACTUAL_SHA256}" != "${EASYTIER_SHA256}" ]]; then
      echo "ERROR: SHA256 mismatch for EasytierMobile.xcframework" >&2
      echo "  expected: ${EASYTIER_SHA256}" >&2
      echo "  actual:   ${ACTUAL_SHA256}" >&2
      exit 1
    fi
  elif [[ "${REQUIRE_SHA256}" -eq 1 ]]; then
    echo "ERROR: EASYTIER_SHA256 must be set when using EASYTIER_DOWNLOAD_BASE_URL." >&2
    exit 1
  fi

  rm -rf "${TARGET_DIR}"
  ditto -x -k "${TMP_ZIP}" "${FRAMEWORKS_DIR}"

  if [[ ! -d "${TARGET_DIR}" || ! -f "${TARGET_DIR}/Info.plist" ]]; then
    echo "ERROR: Extraction did not produce ${TARGET_DIR}" >&2
    exit 1
  fi

  printf '%s\n' "${ACTUAL_SHA256}" > "${STAMP_FILE}"
  echo "Installed EasytierMobile.xcframework."
  exit 0
fi

# 2. Fall back to building locally from desktop/native/easytier-mobile when cargo is available.
export PATH="${HOME}/.cargo/bin:/opt/homebrew/bin:/usr/local/bin:${PATH}"
if [[ -f "${NATIVE_BUILD_SCRIPT}" ]] && command -v cargo >/dev/null 2>&1; then
  echo "EasytierMobile.xcframework not found; building locally via ${NATIVE_BUILD_SCRIPT} ios..."
  bash "${NATIVE_BUILD_SCRIPT}" ios
  if [[ ! -d "${TARGET_DIR}" || ! -f "${TARGET_DIR}/Info.plist" ]]; then
    echo "ERROR: Local build completed but did not produce ${TARGET_DIR}." >&2
    exit 1
  fi
  echo "Built and installed EasytierMobile.xcframework."
  exit 0
fi

# 3. Fail loudly with actionable instructions because Moonlight hard-links EasytierMobile.xcframework.
cat >&2 <<EOF
ERROR: Missing ${TARGET_DIR}.
To resolve this, choose one of the following:
  1. Build locally (requires Rust + aarch64-apple-ios and aarch64-apple-ios-sim targets):
       bash "${NATIVE_BUILD_SCRIPT}" ios
  2. Download a prebuilt archive by setting EASYTIER_DOWNLOAD_URL (and optionally EASYTIER_SHA256),
     or by setting EASYTIER_DOWNLOAD_BASE_URL + EASYTIER_VERSION + EASYTIER_SHA256.
  3. Set SKIP_EASYTIER_FETCH=1 only if you intentionally manage EasytierMobile.xcframework externally.
EOF
exit 1
