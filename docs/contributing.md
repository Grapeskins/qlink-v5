# Contributing to SideLantern

The full SideLantern contributing guides live at the repository root:

- **English**: [CONTRIBUTING.md](../CONTRIBUTING.md)
- **简体中文**: [CONTRIBUTING.zh-CN.md](../CONTRIBUTING.zh-CN.md)

## Quick Reference

- **C/C++ style, Doxygen, and test conventions**: [AGENTS.md](../AGENTS.md) and [.clang-format](../.clang-format)
- **Architecture & protocol specifications**: [docs/superpowers/specs/](superpowers/specs/)
- **PR title check (Conventional Commits)**: [.github/semantic.yml](../.github/semantic.yml) — see [Pull Request Guidelines](../CONTRIBUTING.md#pull-request-guidelines)
- **CI workflow**: [.github/workflows/ci.yml](../.github/workflows/ci.yml)
- **License**: GNU General Public License v3.0 ([LICENSE](../LICENSE))

## Common Verification Commands

- **Desktop (`desktop/`)**: `cd desktop && npm ci && npm test`
- **Go (`tsnet` & `tsnet-mobile`)**: `go test -mod=readonly -race ./...` in `desktop/native/tsnet/` and `desktop/native/tsnet-mobile/`
- **Host Engine (`src/`)**: Build `sunshine` and `test_sunshine` in a `cmake-build-*` directory with CMake + Ninja (`-DBUILD_TESTS=ON -DBUILD_WERROR=ON`)
- **Native Player (`player/`)**: Build in `cmake-build-player` and run `ctest --test-dir cmake-build-player --output-on-failure`
- **Android (`clients/android/`)**: `cd clients/android && ./gradlew testNonRootDebugUnitTest`
- **iOS / iPadOS (`clients/ios/`)**: Build the `Moonlight` (iOS) and `Moonlight TV` (tvOS) schemes in `clients/ios/Moonlight.xcodeproj`
