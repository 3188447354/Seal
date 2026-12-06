#!/usr/bin/env bash

# The single Xcode invocation used for every distributable iOS build.
# Version/build values are passed in by release-config.sh; optimization comes
# from Config/Release.xcconfig shared by the app and Live Activity targets.
seal_xcodebuild_release() {
  local root="$1"
  local derived_data="$2"
  local build_number="$3"
  local marketing_version="${4:-}"
  local display_name="${5:-Seal}"
  local -a version_override=()
  if [[ -n "$marketing_version" ]]; then
    version_override+=("MARKETING_VERSION=$marketing_version")
  fi

  xcodebuild build \
    -project "$root/Seal.xcodeproj" \
    -scheme SealRelease \
    -configuration Release \
    -sdk iphoneos \
    -destination 'generic/platform=iOS' \
    -derivedDataPath "$derived_data" \
    CODE_SIGNING_ALLOWED=NO \
    CODE_SIGNING_REQUIRED=NO \
    CODE_SIGN_IDENTITY='' \
    "${version_override[@]}" \
    "SEAL_DISPLAY_NAME=$display_name" \
    CURRENT_PROJECT_VERSION="$build_number"
}
