import os
import subprocess
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
KOREADER = os.environ.get("KOREADER")


@unittest.skipUnless(KOREADER, "KOREADER isn't set")
class Wifi(unittest.TestCase):
    def test_wifi(self):
        with tempfile.TemporaryDirectory() as tmp:
            for folder in ("proc/net", "proc/self/fd", "proc/77/fd", "sys/class/net/wlan0/statistics"):
                (Path(tmp) / folder).mkdir(parents=True)
            (Path(tmp) / "proc/77/fd/3").symlink_to("socket:[4242]")
            done = subprocess.run(
                ["./luajit", ROOT / "tests/wifi.lua", ROOT / "patches/2-wifi-off-after-sync.lua", tmp],
                cwd=KOREADER, capture_output=True, text=True,
            )  # fmt: skip
        self.assertEqual(done.returncode, 0, done.stdout + done.stderr)


if __name__ == "__main__":
    unittest.main()
