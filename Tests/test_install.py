"""Exercise install, upgrade and removal with isolated paths and stubbed launchd."""
import base64
from pathlib import Path
import plistlib
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[1]


class InstallTests(unittest.TestCase):
    def test_install_upgrade_remove(self):
        with tempfile.TemporaryDirectory(prefix="lid-install-") as temp:
            root = Path(temp)
            launch = root / "launch"
            launch.write_text("""#!/bin/sh
set -eu
case "$1" in
    print) test -e loaded ;;
    bootstrap) test -e "$3" && touch loaded ;;
    bootout) rm -f loaded ;;
    enable|disable) exit 0 ;;
    *) exit 1 ;;
esac
""")
            launch.chmod(0o755)

            def run(name, *args):
                script = (ROOT / "Resources" / name).read_text()
                script = (script.replace("/Library/", str(root) + "/Library/")
                          .replace("/bin/launchctl", str(launch))
                          .replace("/usr/bin/pmset", "/usr/bin/false")
                          .replace("/usr/sbin/chown root:wheel", "/usr/bin/true")
                          .replace("-o root -g wheel ", ""))
                subprocess.run(["/bin/sh", "-s", "--", *args], input=script, text=True, cwd=root, check=True)

            output = root / "helper"
            subprocess.run(["Scripts/swiftc.sh", "Sources/BatteryTimer.swift", "Sources/PowerEvents.swift", "Sources/PowerMonitor.swift",
                            "-o", str(output)], cwd=ROOT, check=True)
            binary = output.read_bytes()
            plist = plistlib.dumps({"Label": "test"})
            args = [base64.b64encode(data).decode() for data in (binary, plist)]
            for _ in range(2):
                run("install-helper.sh", *args)
                self.assertTrue((root / "loaded").exists())
                installed = next((root / "Library/PrivilegedHelperTools").iterdir())
                self.assertEqual(installed.read_bytes(), binary)
                self.assertEqual(next((root / "Library/LaunchDaemons").iterdir()).read_bytes(), plist)
            run("uninstall-helper.sh")
            self.assertFalse(installed.exists())
            self.assertFalse((root / "loaded").exists())
