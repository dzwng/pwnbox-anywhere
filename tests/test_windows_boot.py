"""Run the generated Windows-to-Ubuntu switch against PowerShell command mocks only."""
import json
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[1]
TEST_DIR = ROOT / ".local" / "boot-tests"
GUID = "{00000000-0000-0000-0000-000000000000}"
BCD_ORDER = f"""Firmware Boot Manager
---------------------
identifier              {{fwbootmgr}}
displayorder            {{bootmgr}}
                        {GUID}
timeout                 1
"""
BCD_REVERSED = BCD_ORDER.replace(f"displayorder            {{bootmgr}}\n                        {GUID}",
                                 f"displayorder            {GUID}\n                        {{bootmgr}}")
MOCK = r"""
param([string]$FixtureFile)
$script:fixture = Get-Content -LiteralPath $FixtureFile -Raw | ConvertFrom-Json
$script:reads = 0
function bcdedit.exe {
    if ($args[0] -eq '/enum') {
        $script:reads++
        $global:LASTEXITCODE = [int]$script:fixture.enum_code
        if ($script:reads -eq 1) { $script:fixture.before -split "`n" }
        else { $script:fixture.after -split "`n" }
    } elseif (($args -join ' ') -eq '/set {fwbootmgr} bootsequence {00000000-0000-0000-0000-000000000000}') {
        Write-Output 'MOCK_SET_BOOTNEXT'
        $global:LASTEXITCODE = [int]$script:fixture.set_code
    } else { throw 'Unexpected firmware mutation' }
}
function shutdown.exe {
    if (($args -join ' ') -ne '/r /t 0') { throw 'Unexpected power command' }
    Write-Output 'MOCK_REBOOT'
    $global:LASTEXITCODE = 0
}
"""


@unittest.skipUnless(os.name == "nt", "needs Windows PowerShell")
class WindowsBootTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.bash = os.environ.get("PWNBOX_TEST_BASH", "C:/Program Files/Git/bin/bash.exe")
        cls.powershell = shutil.which("powershell.exe")
        if not Path(cls.bash).is_file() or not cls.powershell:
            raise unittest.SkipTest("Git Bash and Windows PowerShell required")
        TEST_DIR.mkdir(parents=True, exist_ok=True)

    def execute(self, function, before=BCD_ORDER, after=BCD_ORDER, set_code=0, enum_code=0):
        generated = subprocess.run(
            [self.bash, "-c", f"source lib/power.sh; UBUNTU_BCD_GUID='{GUID}'; {function}"],
            cwd=ROOT, capture_output=True, text=True, timeout=15, check=True).stdout
        with tempfile.TemporaryDirectory(dir=TEST_DIR) as directory:
            directory = Path(directory)
            config = directory / "fixtures.json"
            config.write_text(json.dumps(dict(before=before, after=after, set_code=set_code, enum_code=enum_code)),
                              encoding="utf-8")
            script = directory / "test.ps1"
            script.write_text(MOCK + "\n" + generated, encoding="utf-8-sig")
            return subprocess.run([self.powershell, "-NoProfile", "-NonInteractive", "-ExecutionPolicy", "Bypass",
                                   "-File", str(script), str(config)], capture_output=True, text=True, timeout=30)

    def test_switch_sets_a_one_time_target_then_reboots(self):
        result = self.execute("windows_to_ubuntu_command")
        self.assertEqual(result.returncode, 0, result.stderr)
        output = result.stdout
        self.assertLess(output.index("MOCK_SET_BOOTNEXT"), output.index("MOCK_REBOOT"))
        self.assertIn("PWNBOX_ACCEPTED", output)

    def test_reordered_boot_order_cancels_the_reboot(self):
        result = self.execute("windows_to_ubuntu_command", after=BCD_REVERSED)
        self.assertEqual(result.returncode, 5)
        self.assertIn("Firmware BootOrder changed", result.stderr)
        self.assertNotIn("MOCK_REBOOT", result.stdout)
        self.assertNotIn("PWNBOX_ACCEPTED", result.stdout)

    def test_failed_bcdedit_does_not_reboot(self):
        result = self.execute("windows_to_ubuntu_command", set_code=5)
        self.assertEqual(result.returncode, 5)
        self.assertNotIn("MOCK_REBOOT", result.stdout)
        self.assertNotIn("PWNBOX_ACCEPTED", result.stdout)

    def test_unreadable_boot_order_changes_nothing(self):
        for fixtures in (dict(enum_code=5), dict(before="No firmware manager")):
            with self.subTest(fixtures=fixtures):
                result = self.execute("windows_to_ubuntu_command", **fixtures)
                self.assertNotEqual(result.returncode, 0)
                self.assertNotIn("MOCK_SET_BOOTNEXT", result.stdout)
                self.assertNotIn("MOCK_REBOOT", result.stdout)

    def test_boot_order_check_is_read_only(self):
        pending = BCD_ORDER + f"bootsequence            {GUID}\n"   # a pending one-time target is not the order
        for before, expected in ((pending, "true"), (BCD_REVERSED, "false")):
            result = self.execute("windows_first_command", before=before)
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertIn(f"PWNBOX_WINDOWS_FIRST={expected}", result.stdout)
            self.assertNotIn("MOCK_SET_BOOTNEXT", result.stdout)
            self.assertNotIn("MOCK_REBOOT", result.stdout)


if __name__ == "__main__":
    unittest.main()
