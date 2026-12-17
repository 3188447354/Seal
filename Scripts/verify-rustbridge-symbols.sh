#!/bin/bash
set -euo pipefail

FRAMEWORK_PATH="${1:-Vendor/Minimuxer/RustBridge/lib/RustBridge.xcframework}"

if [[ "$(uname -s)" != "Darwin" ]]; then
  echo "RustBridge symbol verification requires macOS and Rust llvm-tools-preview." >&2
  exit 2
fi
if ! command -v rustc >/dev/null 2>&1; then
  echo "rustc is required to locate the matching Rust LLVM tools." >&2
  exit 2
fi
if [[ ! -d "$FRAMEWORK_PATH" ]]; then
  echo "RustBridge XCFramework not found: $FRAMEWORK_PATH" >&2
  exit 2
fi

RUST_HOST="$(rustc -vV | awk '/^host:/ { print $2 }')"
RUST_SYSROOT="$(rustc --print sysroot)"
LLVM_NM="${RUST_SYSROOT}/lib/rustlib/${RUST_HOST}/bin/llvm-nm"

if [[ -z "$RUST_HOST" || ! -x "$LLVM_NM" ]]; then
  echo "Rust llvm-nm was not found. Install llvm-tools-preview for the active Rust toolchain." >&2
  echo "Expected: $LLVM_NM" >&2
  exit 2
fi

echo "Using Rust-matched llvm-nm: $LLVM_NM"
"$LLVM_NM" --version

required_symbols=(
  rust_bridge_connection_log_initialize
  rust_bridge_connection_log_drain
  rust_bridge_idevice_verify_phone_identity
  rust_bridge_device_free
  rust_bridge_lockdown_free
  rust_bridge_afc_free
  rust_bridge_afc_stage_ipa
  rust_bridge_instproxy_free
  rust_bridge_misagent_free
  rust_bridge_debugserver_free
  rust_bridge_mounter_free
  rust_bridge_heartbeat_free
  rust_bridge_free_string
  rust_bridge_free_byte_array
  rust_bridge_location_set
  rust_bridge_location_stop
  rust_bridge_location_is_active
  rust_bridge_idevice_running_app_for_jit
  rust_bridge_idevice_return_to_running_jit_app
  rust_bridge_idevice_verify_live_container_process
  idevice_error_free
)

has_symbol() {
  local symbols_file="$1"
  local symbol="$2"

  # Do not pipe a large producer into grep -q while pipefail is enabled:
  # grep exits as soon as it finds a match and the producer then receives
  # SIGPIPE, which turns a successful match into a false failure.
  grep -Eq "(^|[[:space:]:])_${symbol}[[:space:]]" "$symbols_file"
}

archives_checked=0
failures=0
while IFS= read -r archive; do
  archives_checked=$((archives_checked + 1))
  echo "Checking exported FFI symbols in $archive"

  nm_output="$(mktemp)"
  nm_stderr="$(mktemp)"
  if ! "$LLVM_NM" \
      --defined-only \
      --extern-only \
      --quiet \
      --format=posix \
      "$archive" >"$nm_output" 2>"$nm_stderr"; then
    echo "ERROR: Rust llvm-nm could not inspect $archive" >&2
    cat "$nm_stderr" >&2
    rm -f "$nm_output" "$nm_stderr"
    failures=$((failures + 1))
    continue
  fi
  rm -f "$nm_stderr"

  for symbol in "${required_symbols[@]}"; do
    if ! has_symbol "$nm_output" "$symbol"; then
      echo "ERROR: missing exported symbol $symbol in $archive" >&2
      failures=$((failures + 1))
    fi
  done

  for symbol in rust_bridge_afc_remove rust_bridge_afc_mkdir rust_bridge_afc_file_write; do
    if has_symbol "$nm_output" "$symbol"; then
      echo "ERROR: obsolete AFC mutation API $symbol in $archive" >&2
      failures=$((failures + 1))
    fi
  done

  if has_symbol "$nm_output" "rust_bridge_free_pointer"; then
    echo "ERROR: unsafe generic rust_bridge_free_pointer is still exported by $archive" >&2
    failures=$((failures + 1))
  fi

  rm -f "$nm_output"
done < <(
  for active_slice in ios-arm64 ios-arm64_x86_64-simulator; do
    archive="$FRAMEWORK_PATH/$active_slice/librust_bridge.a"
    [[ -f "$archive" ]] && printf '%s\n' "$archive"
  done
)

if (( archives_checked == 0 )); then
  echo "ERROR: no RustBridge static libraries were found." >&2
  exit 2
fi

echo "Checked $archives_checked RustBridge archives; symbol failures: $failures"
(( failures == 0 ))
