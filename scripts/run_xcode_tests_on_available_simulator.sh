#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

simulators_json="$(xcrun simctl list devices available --json)"

selected_device="$(
  SIMULATORS_JSON="$simulators_json" ruby <<'RUBY'
require "json"

devices = JSON.parse(ENV.fetch("SIMULATORS_JSON")).fetch("devices")
iphones = devices.values.flatten.select do |device|
  device["isAvailable"] &&
    device["name"].to_s.include?("iPhone") &&
    device["state"] != "Shutdown-Unavailable"
end

candidate = iphones.find { |device| device["state"] == "Booted" } || iphones.first
abort "No available iPhone Simulator found" unless candidate
puts [candidate.fetch("udid"), candidate.fetch("name")].join("\t")
RUBY
)"

IFS=$'\t' read -r device_udid device_name <<< "$selected_device"
echo "Running tests on simulator: ${device_name} (${device_udid})"

rm -rf "$ROOT_DIR/TestResults.xcresult"
test_log="$ROOT_DIR/xcodebuild-test.log"
xcrun simctl bootstatus "$device_udid" -b 2>&1 | tee "$test_log"

# Reuse build-for-testing products and run on the simulator that just booted.
xcodebuild test-without-building \
  -project "$ROOT_DIR/mdreader.xcodeproj" \
  -scheme mdreader \
  -configuration Debug \
  -sdk iphonesimulator \
  -destination "id=${device_udid}" \
  -destination-timeout 120 \
  -parallel-testing-enabled NO \
  -resultBundlePath "$ROOT_DIR/TestResults.xcresult" \
  -derivedDataPath "$ROOT_DIR/DerivedData" >> "$test_log" 2>&1 &
test_pid="$!"
test_timeout_seconds="${XCODEBUILD_TEST_TIMEOUT_SECONDS:-360}"
test_deadline="$((SECONDS + test_timeout_seconds))"
test_status=0

while kill -0 "$test_pid" 2>/dev/null; do
  if (( SECONDS >= test_deadline )); then
    echo "XCTest timed out after ${test_timeout_seconds} seconds."
    kill "$test_pid" 2>/dev/null || true
    sleep 5
    kill -9 "$test_pid" 2>/dev/null || true
    test_status=124
    break
  fi

  sleep 5
done

process_status=0
wait "$test_pid" 2>/dev/null || process_status=$?
if [[ "$test_status" -eq 0 ]]; then
  test_status="$process_status"
fi

if [[ "$test_status" -ne 0 ]]; then
  echo "XCTest failed with exit code ${test_status}. Last 200 xcodebuild log lines:"
  tail -n 200 "$test_log"
  failure_summary="$(tail -n 80 "$test_log" | awk '{ if (length($0) > 240) print substr($0, 1, 240) "..."; else print }')"
  if [[ -z "$failure_summary" ]]; then
    failure_summary="$(tail -n 40 "$test_log")"
  fi

  if [[ -n "${GITHUB_ACTIONS:-}" ]]; then
    escaped_failure_summary="${failure_summary//'%'/'%25'}"
    escaped_failure_summary="${escaped_failure_summary//$'\n'/'%0A'}"
    escaped_failure_summary="${escaped_failure_summary//$'\r'/'%0D'}"
    echo "::error title=XCTest failure::${escaped_failure_summary}"
  fi

  if [[ -n "${GITHUB_STEP_SUMMARY:-}" ]]; then
    {
      echo "## XCTest failure"
      echo
      echo "Exit code: ${test_status}"
      echo
      echo '```text'
      echo "$failure_summary"
      echo '```'
    } >> "$GITHUB_STEP_SUMMARY"
  fi

  exit "$test_status"
fi

tail -n 24 "$test_log"
