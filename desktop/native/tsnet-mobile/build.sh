#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/../../.." && pwd)"
IOS_OUT="${IOS_OUT:-${REPO_ROOT}/clients/ios/Frameworks/TsnetMobile.xcframework}"
ANDROID_OUT="${ANDROID_OUT:-${REPO_ROOT}/clients/android/app/libs/tsnet-mobile.aar}"

export PATH="$(go env GOPATH)/bin:${PATH}"
export ANDROID_HOME="${ANDROID_HOME:-/Users/bytedance/Library/Android/sdk}"
export ANDROID_NDK_HOME="${ANDROID_NDK_HOME:-${ANDROID_HOME}/ndk/29.0.14206865}"

TARGET="${1:-all}"

cd "${SCRIPT_DIR}"

build_ios() {
  mkdir -p "$(dirname "${IOS_OUT}")"
  rm -rf "${IOS_OUT}"
  echo "Building iOS xcframework -> ${IOS_OUT}"
  gomobile bind \
    -target=ios,iossimulator \
    -iosversion=15.0 \
    -prefix SLTsnet \
    -ldflags="-s -w -checklinkname=0" \
    -o "${IOS_OUT}" \
    .
}

build_android() {
  mkdir -p "$(dirname "${ANDROID_OUT}")"
  rm -f "${ANDROID_OUT}"
  echo "Building Android AAR -> ${ANDROID_OUT}"
  gomobile bind \
    -target=android/arm64,android/arm,android/amd64 \
    -androidapi=21 \
    -javapkg com.sidelantern.tsnet \
    -ldflags="-s -w -checklinkname=0" \
    -o "${ANDROID_OUT}" \
    .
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
  *)
    echo "Usage: $0 [ios|android|all]" >&2
    exit 1
    ;;
esac
