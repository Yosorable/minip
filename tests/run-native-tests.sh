#!/usr/bin/env bash
set -euo pipefail

minip_repo_root="$(cd "$(dirname "$0")/.." && pwd)"
minip_test_directory="$(mktemp -d "${TMPDIR:-/tmp}/minip-native-tests.XXXXXX")"
trap 'rm -rf "$minip_test_directory"' EXIT

swiftc -swift-version 5 -parse-as-library -lsqlite3 \
  "$minip_repo_root/ios/minip/Bridge/BridgeValue.swift" \
  "$minip_repo_root/ios/minip/Bridge/MinipError.swift" \
  "$minip_repo_root/ios/minip/Common/MinipAPIVersion.swift" \
  "$minip_repo_root/ios/minip/Models/AppInfo.swift" \
  "$minip_repo_root/ios/minip/Models/DevelopmentPackage.swift" \
  "$minip_repo_root/ios/minip/Manager/LegacyFileSystemPaths.swift" \
  "$minip_repo_root/ios/minip/Manager/FileSystemManager.swift" \
  "$minip_repo_root/ios/minip/DataStore/SQLite.swift" \
  "$minip_repo_root/tests/native/FileSystemTests.swift" \
  -o "$minip_test_directory/filesystem-tests"

"$minip_test_directory/filesystem-tests"
