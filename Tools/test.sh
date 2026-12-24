#!/bin/bash
# Run the unit tests. They are unhosted: the app and Find My are never launched.
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p build
xcodebuild test -project FollowMyFriendsOpt.xcodeproj -scheme FollowMyFriendsTests -configuration Debug \
  -destination 'platform=macOS' -derivedDataPath build/DerivedData \
  -clonedSourcePackagesDirPath build/SourcePackages -disableAutomaticPackageResolution "$@"
