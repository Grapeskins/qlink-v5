#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/../../.." && pwd)"
BUILD_DIR="${SCRIPT_DIR}/build"
IOS_FRAMEWORK_NAME="EasytierMobile.xcframework"
IOS_BUILD_OUT="${BUILD_DIR}/${IOS_FRAMEWORK_NAME}"
IOS_INSTALL_OUT="${IOS_OUT:-${REPO_ROOT}/clients/ios/Frameworks/${IOS_FRAMEWORK_NAME}}"
ANDROID_BUILD_OUT="${BUILD_DIR}/android-jniLibs"
ANDROID_INSTALL_OUT="${ANDROID_OUT:-${REPO_ROOT}/clients/android/app/src/main/jniLibs}"
ANDROID_API="${ANDROID_API:-24}"
IOS_DEPLOYMENT_TARGET="${IPHONEOS_DEPLOYMENT_TARGET:-15.0}"

export PATH="${HOME}/.cargo/bin:/opt/homebrew/bin:/usr/local/bin:${PATH}"

TARGET="all"
INSTALL=1

for arg in "$@"; do
  case "${arg}" in
    ios|android|all)
      TARGET="${arg}"
      ;;
    --install)
      INSTALL=1
      ;;
    --no-install)
      INSTALL=0
      ;;
    -h|--help)
      echo "Usage: $0 [ios|android|all] [--install|--no-install]"
      exit 0
      ;;
    *)
      echo "Unknown argument: ${arg}" >&2
      echo "Usage: $0 [ios|android|all] [--install|--no-install]" >&2
      exit 1
      ;;
  esac
done

cd "${SCRIPT_DIR}"

find_android_ndk() {
  if [[ -n "${ANDROID_NDK_HOME:-}" && -d "${ANDROID_NDK_HOME}" ]]; then
    echo "${ANDROID_NDK_HOME}"
    return 0
  fi
  local sdk_root="${ANDROID_HOME:-${HOME}/Library/Android/sdk}"
  local ndk_parent="${sdk_root}/ndk"
  if [[ -d "${ndk_parent}" ]]; then
    local latest
    latest="$(ls -1 "${ndk_parent}" | sort -V | tail -n 1)"
    if [[ -n "${latest}" && -d "${ndk_parent}/${latest}" ]]; then
      echo "${ndk_parent}/${latest}"
      return 0
    fi
  fi
  echo "Android NDK not found. Set ANDROID_NDK_HOME or install NDK under ${ndk_parent}." >&2
  return 1
}

build_ios() {
  echo "==> Building EasyTier Mobile for iOS (deployment target ${IOS_DEPLOYMENT_TARGET})"
  local ios_sdk sim_sdk
  ios_sdk="$(xcrun --sdk iphoneos --show-sdk-path)"
  sim_sdk="$(xcrun --sdk iphonesimulator --show-sdk-path)"
  echo "    iphoneos SDK:        ${ios_sdk}"
  echo "    iphonesimulator SDK: ${sim_sdk}"

  export IPHONEOS_DEPLOYMENT_TARGET="${IOS_DEPLOYMENT_TARGET}"
  # Unset SDKROOT so cc-rs / rustc resolve the exact per-target SDK cleanly.
  unset SDKROOT || true

  echo "==> Compiling aarch64-apple-ios (device staticlib, full LTO, native Mach-O)..."
  cargo rustc --release --lib --target aarch64-apple-ios --crate-type staticlib

  echo "==> Compiling aarch64-apple-ios-sim (simulator staticlib, full LTO, native Mach-O)..."
  cargo rustc --release --lib --target aarch64-apple-ios-sim --crate-type staticlib

  local headers_dir="${BUILD_DIR}/ios-headers"
  rm -rf "${headers_dir}" "${IOS_BUILD_OUT}"
  mkdir -p "${headers_dir}"
  cp "${SCRIPT_DIR}/include/easytier_mobile.h" "${headers_dir}/easytier_mobile.h"
  cat > "${headers_dir}/module.modulemap" <<'EOF'
module EasytierMobile {
    header "easytier_mobile.h"
    export *
}
EOF

  echo "==> Packaging ${IOS_BUILD_OUT}..."
  xcodebuild -create-xcframework \
    -library "${SCRIPT_DIR}/target/aarch64-apple-ios/release/libeasytier_mobile.a" \
    -headers "${headers_dir}" \
    -library "${SCRIPT_DIR}/target/aarch64-apple-ios-sim/release/libeasytier_mobile.a" \
    -headers "${headers_dir}" \
    -output "${IOS_BUILD_OUT}"

  if [[ "${INSTALL}" -eq 1 ]]; then
    mkdir -p "$(dirname "${IOS_INSTALL_OUT}")"
    rm -rf "${IOS_INSTALL_OUT}"
    cp -R "${IOS_BUILD_OUT}" "${IOS_INSTALL_OUT}"
    echo "==> Installed iOS XCFramework -> ${IOS_INSTALL_OUT}"
  fi

  du -sh "${IOS_BUILD_OUT}" \
    "${SCRIPT_DIR}/target/aarch64-apple-ios/release/libeasytier_mobile.a" \
    "${SCRIPT_DIR}/target/aarch64-apple-ios-sim/release/libeasytier_mobile.a"
}

build_android_abi() {
  local rust_target="$1"
  local abi="$2"
  local clang_prefix="$3"
  local extra_rustflags="$4"
  local toolchain_bin="$5"

  local cc_bin="${toolchain_bin}/${clang_prefix}${ANDROID_API}-clang"
  local cxx_bin="${toolchain_bin}/${clang_prefix}${ANDROID_API}-clang++"
  local ar_bin="${toolchain_bin}/llvm-ar"
  local strip_bin="${toolchain_bin}/llvm-strip"

  if [[ ! -x "${cc_bin}" ]]; then
    echo "Missing NDK compiler: ${cc_bin}" >&2
    exit 1
  fi

  local upper_target lower_target
  upper_target="$(echo "${rust_target}" | tr '[:lower:]-' '[:upper:]_')"
  lower_target="$(echo "${rust_target}" | tr '-' '_')"

  echo "==> Compiling ${rust_target} (${abi}, API ${ANDROID_API})..."
  env \
    "CARGO_TARGET_${upper_target}_LINKER=${cc_bin}" \
    "CC_${lower_target}=${cc_bin}" \
    "CXX_${lower_target}=${cxx_bin}" \
    "AR_${lower_target}=${ar_bin}" \
    "RANLIB_${lower_target}=${toolchain_bin}/llvm-ranlib" \
    "CARGO_TARGET_${upper_target}_RUSTFLAGS=${extra_rustflags}" \
    cargo rustc --release --lib --target "${rust_target}" --crate-type cdylib

  local src_so="${SCRIPT_DIR}/target/${rust_target}/release/libeasytier_mobile.so"
  local dst_dir="${ANDROID_BUILD_OUT}/${abi}"
  mkdir -p "${dst_dir}"
  cp "${src_so}" "${dst_dir}/libeasytier_mobile.so"
  "${strip_bin}" --strip-unneeded "${dst_dir}/libeasytier_mobile.so"

  if [[ "${INSTALL}" -eq 1 ]]; then
    mkdir -p "${ANDROID_INSTALL_OUT}/${abi}"
    cp "${dst_dir}/libeasytier_mobile.so" "${ANDROID_INSTALL_OUT}/${abi}/libeasytier_mobile.so"
  fi
}

build_android() {
  local ndk_home
  ndk_home="$(find_android_ndk)"
  local prebuilt_root="${ndk_home}/toolchains/llvm/prebuilt"
  local toolchain_bin=""
  for host_tag in darwin-arm64 darwin-x86_64 linux-x86_64; do
    if [[ -d "${prebuilt_root}/${host_tag}/bin" ]]; then
      toolchain_bin="${prebuilt_root}/${host_tag}/bin"
      break
    fi
  done
  if [[ -z "${toolchain_bin}" ]]; then
    echo "Could not locate LLVM prebuilt bin dir under ${prebuilt_root}" >&2
    exit 1
  fi

  echo "==> Building EasyTier Mobile for Android (NDK ${ndk_home}, API ${ANDROID_API})"
  rm -rf "${ANDROID_BUILD_OUT}"

  # Align LOAD segments to 16 KiB on 64-bit ABIs for Android 15+ / Google Play 16 KB page-size support.
  build_android_abi "aarch64-linux-android" "arm64-v8a" "aarch64-linux-android" "-C link-arg=-Wl,-z,max-page-size=16384" "${toolchain_bin}"
  build_android_abi "armv7-linux-androideabi" "armeabi-v7a" "armv7a-linux-androideabi" "" "${toolchain_bin}"
  build_android_abi "x86_64-linux-android" "x86_64" "x86_64-linux-android" "-C link-arg=-Wl,-z,max-page-size=16384" "${toolchain_bin}"

  if [[ "${INSTALL}" -eq 1 ]]; then
    echo "==> Installed Android jniLibs -> ${ANDROID_INSTALL_OUT}"
  fi

  ls -lh "${ANDROID_BUILD_OUT}"/*/libeasytier_mobile.so
}

case "${TARGET}" in
  ios)
    build_ios
    ;;
  android)
    build_android
    ;;
  all)
    build_ios
    build_android
    ;;
esac
