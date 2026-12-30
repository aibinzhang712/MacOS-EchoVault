#!/bin/bash
# Run with synthetic audio, isolated directories and no real input monitoring.
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p build
tmp="$(mktemp -d "$PWD/build/EchoVault-tests.XXXXXXXX")"
trap 'rm -rf "$tmp"' EXIT
export TMPDIR="$tmp/" HOME="$tmp/home" CFFIXED_USER_HOME="$tmp/home"
export ECHOVAULT_APP_SUPPORT_DIR="$tmp/Support" PYTHONDONTWRITEBYTECODE=1
export CLANG_MODULE_CACHE_PATH="$tmp/ModuleCache" SWIFT_MODULE_CACHE_PATH="$tmp/ModuleCache"
mkdir -p "$HOME" "$CLANG_MODULE_CACHE_PATH"

run_test() {
  local test="$1"
  shift
  echo "==> $test"
  xcrun swiftc -warnings-as-errors -target arm64-apple-macos27.0 -j 1 -whole-module-optimization -O "$@" "scripts/${test}.swift" -o "$tmp/$test"
  "$tmp/$test" --offline
  echo "==> $test passed"
}

archiver=(Sources/Recorder/{AudioFileArchiver,RecordingRecovery,CrashTail,RecoverySplice,RecordingCatalog}.swift)
audio=(Sources/CoreAudio/{AudioDeviceMonitor,RingBuffer,VoiceLevelBalancer}.swift)
lifecycle=("${audio[@]}" "${archiver[@]}" Sources/Recorder/{RecordingCoordinator,RecordingDelivery,InboxAudioPreprocessor}.swift)
fixtures=(-D AUDIO_INTEGRITY "${lifecycle[@]}" scripts/lifecycle_test.swift)
run_test single_key_test Sources/UI/SingleKeyGesture.swift
run_test hold_timer_test Sources/UI/{SingleKeyGesture,SingleKeyMonitor}.swift
run_test call_logic_test Sources/CoreAudio/AudioDeviceMonitor.swift
run_test input_format_test -D OFFLINE_INPUT_FIXTURES Sources/CoreAudio/{AudioDeviceMonitor,RingBuffer,MicCaptureEngine,SystemAudioTap}.swift
run_test recovery_test "${archiver[@]}"
run_test lifecycle_test "${lifecycle[@]}"
run_test audio_integrity_test "${fixtures[@]}"
run_test resource_profile_test "${fixtures[@]}"
run_test crash_window_test "${fixtures[@]}"
run_test capture_failure_test -D CAPTURE_FAILURE "${fixtures[@]}"
run_test delivery_fault_test "${archiver[@]}" Sources/Recorder/{RecordingDelivery,InboxAudioPreprocessor}.swift
if [[ -n "${EV_TEST_SECOND_VOLUME:-}" ]]; then
  run_test disk_full_test "${fixtures[@]}"
else
  echo "[SKIP] disk_full_test requires a dedicated small test volume with a marker"
fi
run_test smoke_test "${audio[@]}" "${archiver[@]}" Sources/CoreAudio/MicCaptureEngine.swift Sources/Recorder/InboxAudioPreprocessor.swift
run_test long_audio_test "${archiver[@]}" Sources/Recorder/InboxAudioPreprocessor.swift
app=()
while IFS= read -r -d '' path; do app+=("$path"); done < <(find Sources -name '*.swift' -print0)
run_test ui_regression_test -D ECHOVAULT_UI_TEST "${app[@]}" -framework Carbon -framework LocalAuthenticationEmbeddedUI
echo "==> echovault-ctl"
xcrun swiftc -warnings-as-errors -target arm64-apple-macos27.0 -j 1 -whole-module-optimization -O \
  "${archiver[@]}" CLI/main.swift -o "$tmp/echovault-ctl"
export ECHOVAULT_TEST_CLI="$tmp/echovault-ctl"
run_test catalog_retitle_test -D ECHOVAULT_UI_TEST "${app[@]}" -framework Carbon -framework LocalAuthenticationEmbeddedUI
