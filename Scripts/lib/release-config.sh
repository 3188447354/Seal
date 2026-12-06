#!/usr/bin/env bash

# Shared release metadata readers. Version.xcconfig is the only source of
# marketing/build versions; RELEASE_NOTES.md must describe that same release.

seal_read_xcconfig_value() {
  local file="$1"
  local key="$2"
  awk -v key="$key" '
    function trim(value) {
      sub(/^[[:space:]]+/, "", value)
      sub(/[[:space:]]+$/, "", value)
      return value
    }
    /^[[:space:]]*#/ { next }
    {
      line = $0
      sub(/[[:space:]]*\/\/.*/, "", line)
      separator = index(line, "=")
      if (!separator) next
      name = trim(substr(line, 1, separator - 1))
      if (name != key) next
      value = trim(substr(line, separator + 1))
      count++
    }
    END {
      if (count != 1 || value == "") exit 2
      print value
    }
  ' "$file"
}

seal_release_version() {
  local root="$1"
  local version notes_version
  if [[ -n "${SEAL_TEST_VERSION:-}" ]]; then
    version="$SEAL_TEST_VERSION"
    if [[ ! "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
      echo "测试包版本必须是四段数字，例如 1.0.3.1；收到：$version" >&2
      return 1
    fi
    printf '%s\n' "$version"
    return 0
  fi
  version="$(seal_read_xcconfig_value "$root/Config/Version.xcconfig" MARKETING_VERSION)" || {
    echo "Config/Version.xcconfig 必须且只能定义一个 MARKETING_VERSION。" >&2
    return 1
  }
  if [[ ! "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
    echo "无效的 MARKETING_VERSION：$version" >&2
    return 1
  fi
  notes_version="$(sed -n '1s/^# *//p' "$root/RELEASE_NOTES.md")"
  if [[ "$notes_version" != "$version" ]]; then
    echo "版本不一致。Config/Version.xcconfig 是 ${version}，RELEASE_NOTES.md 第一节是 ${notes_version}。" >&2
    return 1
  fi
  printf '%s\n' "$version"
}

seal_build_number() {
  local root="$1"
  local build_number
  build_number="$(seal_read_xcconfig_value "$root/Config/Version.xcconfig" CURRENT_PROJECT_VERSION)" || {
    echo "Config/Version.xcconfig 必须且只能定义一个 CURRENT_PROJECT_VERSION。" >&2
    return 1
  }
  if [[ "$build_number" != "1" || ( -n "${SEAL_BUILD_NUMBER:-}" && "$SEAL_BUILD_NUMBER" != "1" ) ]]; then
    echo "Seal 每个版本的构建号固定为 1；请将 Config/Version.xcconfig 与 SEAL_BUILD_NUMBER 设为 1。" >&2
    return 1
  fi
  printf '%s\n' "$build_number"
}
