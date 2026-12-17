"""Agent pairing script must report a clean FAILED line when the CLI is missing,
and must discover the CLI from T3CODE_CLI_PATH (T3 Code's exported variable).
"""

import os
import subprocess
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
SCRIPT = ROOT / "scripts" / "pair-init.lua"
NVIM = os.environ.get("NVIM", "nvim")


def run_pair(env_overrides):
    env = os.environ.copy()
    env.pop("T3_BIN", None)
    env.pop("T3CODE_CLI_PATH", None)
    env.update(env_overrides)
    proc = subprocess.run(
        [
            NVIM, "--headless", "-u", "NONE", "-i", "NONE",
            "--cmd", f"set rtp^={ROOT}",
            "-c", f"luafile {SCRIPT}",
            "-c", "qa!",
        ],
        env=env,
        text=True,
        capture_output=True,
        timeout=20,
    )
    return [line for line in proc.stdout.splitlines() if line.strip()]


missing = run_pair({"T3_BIN": "/definitely/not/a/binary/t3"})
assert missing and missing[-1].startswith("FAILED"), missing
assert "T3 CLI could not be started" in missing[-1], missing
print("pair_cli: missing binary produces a FAILED line")

# /bin/echo accepts any args and prints no JSON, so the flow fails later with a
# different reason — proving the CLI was resolved from T3CODE_CLI_PATH.
exported = run_pair({"T3CODE_CLI_PATH": "/bin/echo"})
assert exported and exported[-1].startswith("FAILED"), exported
assert "CLI could not be started" not in exported[-1], exported
assert "No pairing code" in exported[-1], exported
print("pair_cli: T3CODE_CLI_PATH is used when T3_BIN is unset")
