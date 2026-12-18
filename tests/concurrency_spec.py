"""A second live Neovim instance must refuse to operate instead of writing state."""

import os
import subprocess
import sys
import tempfile
import time
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
NVIM = os.environ.get("NVIM", "nvim")


def main():
    with tempfile.TemporaryDirectory(prefix="t3courier-concurrency-", dir="/tmp/opencode") as td:
        state = Path(td)
        keeper = subprocess.Popen([sys.executable, "-c", "import time; time.sleep(60)"])
        try:
            lock_dir = state / "nvim"
            lock_dir.mkdir(exist_ok=True)
            (lock_dir / "t3courier.lock").write_text(str(keeper.pid))
            init = state / "init.lua"
            init.write_text(
                "vim.env.T3_MCP_URL = 'http://127.0.0.1:1/mcp'\n"
                "vim.env.T3_MCP_TOKEN = 'fake'\n"
                "vim.opt.rtp:prepend(%r)\n" % str(ROOT)
                + "local seen = {}\n"
                + "vim.notify = function(msg) seen[#seen + 1] = tostring(msg) end\n"
                + "local State = require('t3courier.state')\n"
                + "local ok = require('t3courier').setup({ url = 'http://127.0.0.1:1/mcp', token = 'fake' })\n"
                + "local f = assert(io.open(os.getenv('RESULT'), 'w'))\n"
                + "f:write(('blocked=%s ready=%s messages=%s'):format(\n"
                + "  tostring(State.blocked()), tostring(ok), table.concat(seen, ' | ')))\n"
                + "f:close()\n"
            )
            env = dict(os.environ)
            env.update(XDG_STATE_HOME=str(state), XDG_CACHE_HOME=str(state / "cache"),
                       RESULT=str(state / "result"))
            proc = subprocess.run([NVIM, "--headless", "-u", str(init), "-c", "qa!"],
                                  env=env, text=True, capture_output=True, timeout=30)
            result = (state / "result").read_text()
            assert "blocked=true" in result, (result, proc.stderr)
            assert "ready=false" in result, (result, proc.stderr)
            assert "another Neovim instance" in result, (result, proc.stderr)
            print("concurrency: second instance refused with an error")
        finally:
            keeper.terminate()
            keeper.wait(timeout=5)


if __name__ == "__main__":
    main()
