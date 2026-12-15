"""Integration tests for the monitor using temporary fake power and lid inputs."""

from __future__ import annotations

import os
from pathlib import Path
import subprocess
import tempfile
import unittest


ROOT = Path(__file__).resolve().parents[1]
MONITOR = ROOT / "build" / "monitor-test"


class PowerMonitorTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        subprocess.run(["Scripts/swiftc.sh", "-DTESTING", "Sources/BatteryTimer.swift", "Sources/PowerEvents.swift",
                        "Sources/PowerMonitor.swift", "Tests/MonitorHarness.swift", "-o", str(MONITOR)],
                       cwd=ROOT, check=True)

    def setUp(self) -> None:
        self.temporary = tempfile.TemporaryDirectory(prefix="lid-awake-test-")
        self.root = Path(self.temporary.name)
        self.bin = self.root / "bin"
        self.support = self.root / "support"
        self.bin.mkdir()
        self.support.mkdir()
        (self.support / "override-active").write_text("0\n")
        self.state_file = self.root / "enabled"
        self.state_file.write_text("1\n")
        self.write("power", "AC Power")
        self.write("charge", "85")
        self.write("thermal", "0")
        self.write("checks", "")
        self.write("now", "1800000000")
        self.write("lid", "Yes")
        self.write("sleep-disabled", "0")
        self.write("ticks", "0")
        self.write("ioreg-count", "0")
        self.write("sleepnow-count", "0")
        self.write("changes", "")
        self.install_stubs()

    def tearDown(self) -> None:
        self.temporary.cleanup()

    def write(self, name: str, value: str) -> None:
        (self.root / name).write_text(value)

    def install_stubs(self) -> None:
        pmset = r'''#!/bin/sh
set -eu
case "${1-}:${2-}" in
    -g:)
        echo check >> "$TEST_ROOT/checks"
        printf 'System-wide power settings:\nCurrently in use:\n SleepDisabled %s\nINVOKE:\n' "$(cat "$TEST_ROOT/sleep-disabled")"
        ;;
    -a:disablesleep)
        printf '%s\n' "$3" >> "$TEST_ROOT/changes"
        printf '%s\n' "$3" > "$TEST_ROOT/sleep-disabled"
        ;;
    sleepnow:)
        count=$(cat "$TEST_ROOT/sleepnow-count")
        count=$((count + 1))
        printf '%s\n' "$count" > "$TEST_ROOT/sleepnow-count"
        if [ -f "$TEST_ROOT/fail-sleep-once" ]; then
            /bin/rm -f "$TEST_ROOT/fail-sleep-once"
            exit 1
        fi
        ;;
    *)
        echo "unexpected pmset args: $*" >&2
        exit 64
        ;;
esac
'''
        ioreg = r'''#!/bin/sh
set -eu
count=$(cat "$TEST_ROOT/ioreg-count")
count=$((count + 1))
printf '%s\n' "$count" > "$TEST_ROOT/ioreg-count"
if [ "$SCENARIO" = retry-lid-read ] && [ "$count" -eq 1 ]; then
    exit 1
fi
if [ "$SCENARIO" = reconnect ] && [ "$count" -eq 1 ]; then
    printf 'AC Power' > "$TEST_ROOT/power"
fi
printf '    | "AppleClamshellState" = %s\n' "$(cat "$TEST_ROOT/lid")"
'''
        tick = r'''#!/bin/sh
set -eu
count=$(cat "$TEST_ROOT/ticks")
count=$((count + 1))
printf '%s\n' "$count" > "$TEST_ROOT/ticks"
case "$SCENARIO:$count" in
    unplug-sleep:1|retry-lid-read:1|retry-sleep:1|lid-open:1|reconnect:1)
        printf 'Battery Power' > "$TEST_ROOT/power"
        ;;
esac
case "$SCENARIO:$count" in
    hot:1) printf '2' > "$TEST_ROOT/thermal" ;;
    critical:1) printf '3' > "$TEST_ROOT/thermal" ;;
    two-hours:1) printf '1800007200' > "$TEST_ROOT/now" ;;
    expire:1) printf '1800000300' > "$TEST_ROOT/now" ;;
    low:1) printf '20' > "$TEST_ROOT/charge" ;;
    low:2) printf '21' > "$TEST_ROOT/charge" ;;
    rearm:1) printf 'AC Power' > "$TEST_ROOT/power" ;;
    rearm:2) printf 'Battery Power' > "$TEST_ROOT/power" ;;
    lid-open:1) printf 'No' > "$TEST_ROOT/lid" ;;
    disable:1) printf '0\n' > "$TEST_ROOT/enabled" ;;
esac
/bin/sleep 0.01
'''
        for name, content in (("pmset", pmset), ("ioreg", ioreg), ("tick", tick)):
            path = self.bin / name
            path.write_text(content)
            path.chmod(0o755)

    def run_monitor(self, scenario: str, stop_after_ticks: int = 4) -> None:
        self.write("ticks", "0")
        env = os.environ.copy()
        env.update(
            TEST_ROOT=str(self.root),
            SCENARIO=scenario,
            STOP_AFTER_TICKS=str(stop_after_ticks),
        )
        process = subprocess.Popen(
            [str(MONITOR)],
            env=env,
            stdout=subprocess.DEVNULL,
            stderr=subprocess.PIPE,
            text=True,
        )
        try:
            _, stderr = process.communicate(timeout=5)
        except subprocess.TimeoutExpired:
            process.kill()
            _, stderr = process.communicate()
            self.fail(f"monitor did not stop within the test window: {stderr}")
        self.assertEqual(process.returncode, 0, stderr)

    def select_timer(self, minutes=5, mode="once"):
        self.state_file.write_text(f"1\n{minutes} 12345678-ABCD-ABCD-ABCD-123456789012 {mode}\n")

    def test_checkmarks_restart_and_countdown_boundaries(self):
        subprocess.run([str(MONITOR), "--check-menu"], check=True)

    def test_cancel_then_enabling_repeat_waits_for_next_unplug(self):
        self.select_timer(15)
        self.write("power", "Battery Power")
        self.run_monitor("settle", 1)
        self.select_timer(15, "idle")
        self.run_monitor("settle", 1)
        self.select_timer(15, "every")
        self.run_monitor("settle", 1)
        self.assertEqual((self.root / "sleep-disabled").read_text().strip(), "0")
        self.run_monitor("rearm", 3)
        self.assertEqual((self.support / "status").read_text().strip(), "timed")

    def test_once_does_not_rearm_after_expiry_then_unplug(self):
        self.select_timer(15)
        self.run_monitor("unplug-sleep", 2)
        self.write("now", "1800000900")
        self.run_monitor("rearm", 3)
        self.assertEqual((self.support / "status").read_text().strip(), "battery")
        self.assertEqual((self.root / "sleep-disabled").read_text().strip(), "0")

    def test_reconnecting_ends_one_time_session_early(self):
        self.select_timer(30)
        self.write("power", "Battery Power")
        self.run_monitor("rearm", 3)
        self.assertEqual((self.root / "changes").read_text(), "1\n0\n")

    def test_missing_session_cannot_restart_timer(self):
        self.select_timer()
        self.write("power", "Battery Power")
        self.run_monitor("expire", 2)
        (self.support / "battery-session").unlink()
        self.run_monitor("settle", 1)
        self.assertEqual((self.root / "changes").read_text(), "1\n0\n")

    def test_unreadable_preference_cannot_restart_timer(self):
        self.select_timer()
        self.write("power", "Battery Power")
        self.run_monitor("expire", 2)
        self.state_file.unlink()
        self.run_monitor("settle", 1)
        self.select_timer()
        self.run_monitor("settle", 1)
        self.assertEqual((self.root / "changes").read_text(), "1\n0\n")

    def test_expiry_restores_sleep_even_if_bookkeeping_is_read_only(self):
        self.select_timer()
        self.write("power", "Battery Power")
        self.run_monitor("settle", 1)
        self.write("now", "1800000301")
        self.support.chmod(0o555)
        try:
            self.run_monitor("settle", 1)
            self.assertEqual((self.root / "sleep-disabled").read_text().strip(), "0")
        finally:
            self.support.chmod(0o755)
        self.run_monitor("settle", 1)
        self.assertEqual((self.support / "override-active").read_text().strip(), "0")
        self.assertEqual((self.support / "status").read_text().strip(), "battery")

    def test_toggling_repeat_does_not_change_deadline_or_restart(self):
        self.select_timer(15)
        self.write("power", "Battery Power")
        self.run_monitor("settle", 1)
        self.write("now", "1800000100")
        self.select_timer(15, "every")
        self.run_monitor("settle", 1)
        self.assertTrue((self.support / "battery-session").read_text().endswith(" 1800000900\n"))
        self.write("now", "1800000900")
        self.run_monitor("settle", 1)
        self.select_timer(15, "once")
        self.run_monitor("settle", 1)
        self.assertEqual((self.root / "changes").read_text(), "1\n0\n")

    def test_legacy_expired_preference_stays_off(self):
        self.state_file.write_text("1\n15 12345678-ABCD-ABCD-ABCD-123456789012\n")
        self.write("power", "Battery Power")
        self.run_monitor("settle", 1)
        self.assertEqual((self.root / "changes").read_text(), "")

    def test_two_hour_deadline_and_precise_wakeup(self):
        self.select_timer(120)
        self.run_monitor("unplug-sleep", 2)
        self.write("now", "1800007199")
        self.run_monitor("settle", 1)
        self.assertEqual((self.root / "delay").read_text(), "1")
        self.assertEqual((self.root / "sleepnow-count").read_text(), "0")
        self.run_monitor("two-hours", 3)
        self.assertEqual((self.root / "sleepnow-count").read_text().strip(), "1")
        self.assertEqual((self.root / "changes").read_text(), "1\n0\n")

    def test_serious_heat_on_ac_pauses_until_nominal_and_lid_open(self):
        self.run_monitor("hot")
        self.assertEqual((self.support / "status").read_text().strip(), "thermal")
        self.assertEqual((self.root / "sleepnow-count").read_text().strip(), "1")
        self.write("thermal", "0")
        self.run_monitor("settle", 1)
        self.assertEqual((self.root / "changes").read_text(), "1\n0\n")
        self.write("lid", "No")
        self.run_monitor("settle", 1)
        self.assertEqual((self.root / "changes").read_text(), "1\n0\n1\n")

    def test_critical_heat_ends_timer_without_sleeping_open_laptop(self):
        self.select_timer(30)
        self.write("power", "Battery Power")
        self.write("lid", "No")
        self.run_monitor("critical")
        self.assertEqual((self.support / "status").read_text().strip(), "thermal")
        self.write("thermal", "0")
        self.run_monitor("settle", 1)
        self.assertEqual((self.root / "changes").read_text(), "1\n0\n")
        self.assertEqual((self.root / "sleepnow-count").read_text(), "0")

    def test_unchanged_events_do_not_spawn_more_power_checks(self):
        self.run_monitor("settle", 10)
        self.assertEqual(len((self.root / "checks").read_text().splitlines()), 3)
        self.assertEqual((self.root / "delay").read_text(), "60")

    def test_corrupt_recovery_does_not_overwrite_baseline(self):
        (self.support / "override-active").write_text("1")
        self.run_monitor("settle", 1)
        self.assertEqual((self.support / "status").read_text().strip(), "error")
        self.assertFalse((self.support / "baseline").exists())

    def test_unplug_defers_sleep_until_original_deadline_across_restart(self):
        self.select_timer()
        self.run_monitor("unplug-sleep", 2)
        self.assertEqual((self.support / "status").read_text().strip(), "timed")
        self.assertEqual((self.root / "changes").read_text(), "1\n")
        self.assertEqual((self.root / "sleepnow-count").read_text(), "0")
        self.write("now", "1800000299")
        self.run_monitor("expire", 3)
        self.assertEqual((self.root / "changes").read_text(), "1\n0\n")
        self.assertEqual((self.root / "sleepnow-count").read_text().strip(), "1")
        self.assertFalse((self.support / "pending-lid-sleep").exists())

    def test_timer_started_on_battery_expires_with_lid_open(self):
        self.select_timer()
        self.write("power", "Battery Power")
        self.write("lid", "No")
        self.run_monitor("expire")
        self.assertEqual((self.root / "changes").read_text(), "1\n0\n")
        self.assertEqual((self.root / "sleepnow-count").read_text(), "0")

    def test_low_charge_ends_session_until_next_unplug(self):
        self.select_timer(60, "every")
        self.write("power", "Battery Power")
        self.run_monitor("low", 3)
        self.assertEqual((self.root / "changes").read_text(), "1\n0\n")
        self.assertEqual((self.root / "sleepnow-count").read_text().strip(), "1")
        self.run_monitor("rearm", 3)
        self.assertEqual((self.support / "status").read_text().strip(), "timed")

    def test_disable_during_timer_restores_without_forcing_sleep(self):
        self.select_timer()
        self.write("power", "Battery Power")
        self.run_monitor("disable")
        self.assertEqual((self.root / "changes").read_text(), "1\n0\n")
        self.assertEqual((self.root / "sleepnow-count").read_text(), "0")
        self.assertFalse((self.support / "battery-session").exists())

    def test_cancel_then_restart_on_battery(self):
        self.select_timer()
        self.write("power", "Battery Power")
        self.write("lid", "No")
        self.run_monitor("settle", 1)
        self.state_file.write_text("1\n")
        self.run_monitor("settle", 1)
        self.assertEqual((self.root / "changes").read_text(), "1\n0\n")
        self.state_file.write_text("1\n15 ABCDEF12-ABCD-ABCD-ABCD-123456789012 once\n")
        self.run_monitor("settle", 1)
        self.assertEqual((self.root / "changes").read_text(), "1\n0\n1\n")
        self.assertTrue((self.support / "battery-session").read_text().endswith(" 1800000900\n"))

    def test_invalid_duration_cannot_enable_timer(self):
        self.select_timer(999)
        self.run_monitor("unplug-sleep")
        self.assertEqual((self.root / "sleepnow-count").read_text().strip(), "1")

    def test_missing_charge_prevents_timer(self):
        self.select_timer()
        self.write("charge", "")
        self.run_monitor("unplug-sleep")
        self.assertEqual((self.root / "sleepnow-count").read_text().strip(), "1")

    def test_unplug_with_closed_lid_restores_sleep_and_requests_sleep_once(self) -> None:
        self.run_monitor("unplug-sleep")
        self.assertEqual((self.root / "sleep-disabled").read_text().strip(), "0")
        self.assertEqual((self.root / "sleepnow-count").read_text().strip(), "1")
        self.assertEqual((self.support / "status").read_text().strip(), "battery")
        self.assertFalse((self.support / "pending-lid-sleep").exists())

    def test_transient_lid_read_failure_preserves_and_retries_sleep_request(self) -> None:
        self.run_monitor("retry-lid-read")
        self.assertEqual((self.root / "sleepnow-count").read_text().strip(), "1")
        self.assertGreaterEqual(int((self.root / "ioreg-count").read_text()), 3)
        self.assertFalse((self.support / "pending-lid-sleep").exists())

    def test_failed_sleep_request_is_retried(self) -> None:
        (self.root / "fail-sleep-once").touch()
        self.run_monitor("retry-sleep")
        self.assertEqual((self.root / "sleepnow-count").read_text().strip(), "2")
        self.assertFalse((self.support / "pending-lid-sleep").exists())

    def test_open_lid_clears_unplug_sleep_request(self) -> None:
        self.run_monitor("lid-open")
        self.assertEqual((self.root / "sleep-disabled").read_text().strip(), "0")
        self.assertEqual((self.root / "sleepnow-count").read_text().strip(), "0")
        self.assertFalse((self.support / "pending-lid-sleep").exists())

    def test_reconnected_power_clears_request_and_restores_awake_mode(self) -> None:
        self.run_monitor("reconnect", stop_after_ticks=2)
        self.assertEqual((self.root / "sleepnow-count").read_text().strip(), "0")
        self.assertEqual((self.root / "sleep-disabled").read_text().strip(), "1")
        self.assertFalse((self.support / "pending-lid-sleep").exists())

    def test_turning_switch_off_restores_the_saved_setting(self) -> None:
        self.run_monitor("disable", stop_after_ticks=2)
        self.assertEqual((self.root / "enabled").read_text().strip(), "0")
        self.assertEqual((self.root / "sleep-disabled").read_text().strip(), "0")
        self.assertEqual((self.root / "sleepnow-count").read_text().strip(), "0")

    def test_unplug_sleep_and_disable_preserve_a_preexisting_sleep_override(self) -> None:
        self.write("sleep-disabled", "1")
        self.run_monitor("unplug-sleep")
        self.assertEqual((self.root / "sleepnow-count").read_text().strip(), "1")
        self.assertEqual((self.root / "sleep-disabled").read_text().strip(), "0")
        self.assertEqual((self.support / "baseline").read_text().strip(), "1")

        self.state_file.write_text("0\n")
        self.run_monitor("settle", stop_after_ticks=1)
        self.assertEqual((self.root / "sleep-disabled").read_text().strip(), "1")
        self.assertEqual((self.support / "override-active").read_text().strip(), "0")


if __name__ == "__main__":
    unittest.main()
