"""End-to-end: drive the real plugin headlessly against the fake MCP agent.

This exercises the exact wire format and the async (fast-event) callback path:
launch -> SSE settle event -> read -> collect files -> status done + notification.
All traffic stays on 127.0.0.1 and every payload is synthetic test data.
"""

import os
import queue
import subprocess
import sys
import tempfile
import threading
import time
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
FAKE = ROOT / "tests" / "fake_mcp.py"
NVIM = os.environ.get("NVIM", "nvim")
TMPROOT = Path(os.environ.get("T3COURIER_TEST_TMP", "/tmp/opencode"))


def read_ready(proc, sink=None):
    """Drain stdout on a thread so a silent server cannot block forever."""
    lines = queue.Queue()

    def drain():
        for raw in proc.stdout:
            text = raw.rstrip("\n")
            lines.put(text)
            if sink is not None:
                sink.append(text)

    threading.Thread(target=drain, daemon=True).start()
    values = {}
    deadline = time.time() + 10
    while time.time() < deadline:
        try:
            line = lines.get(timeout=0.2)
        except queue.Empty:
            if proc.poll() is not None:
                break
            continue
        if line.startswith("MCP_URL="):
            values["url"] = line.split("=", 1)[1]
        elif line.startswith("T3_MCP_TOKEN="):
            values["token"] = line.split("=", 1)[1]
        elif line == "READY":
            return values
    raise RuntimeError("fake MCP server did not become ready")


def write_mode_e2e():
    """Write task: worktree discovery, base capture, settle and notifications."""
    TMPROOT.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(prefix="t3courier-write-e2e-", dir=str(TMPROOT)) as td:
        work = Path(td)
        repo, worktree = work / "repo", work / "worktree"

        def sh(cmd):
            out = subprocess.check_output(cmd, shell=True, stderr=subprocess.STDOUT, text=True)
            return out.strip()

        sh("git init -q -b main %s" % repo)
        sh("git -C %s config user.email t@example.invalid" % repo)
        sh("git -C %s config user.name T3Test" % repo)
        (repo / "file.txt").write_text("base\n")
        sh("git -C %s add -A" % repo)
        sh("git -C %s commit -q -m init" % repo)
        sh("git -C %s worktree add -q -b t3e2e %s" % (repo, worktree))

        server = subprocess.Popen(
            [sys.executable, str(FAKE), "--worktree", str(worktree), "feature/e2e"],
            stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
            text=True, bufsize=1,
        )
        nvim = None
        try:
            values = read_ready(server)
            init = work / "init.lua"
            init.write_text(
                "vim.env.T3_MCP_URL = %r\nvim.env.T3_MCP_TOKEN = %r\n"
                "vim.opt.rtp:prepend(%r)\nrequire('t3courier').setup()\n"
                % (values["url"], values["token"], str(ROOT))
            )
            env = dict(os.environ)
            env["T3COURIER_E2E_REPO"] = str(repo)
            env.update(
                T3COURIER_E2E_ROOT=str(work),
                XDG_STATE_HOME=str(work / "state"), XDG_CACHE_HOME=str(work / "cache"),
                T3_MCP_URL=values["url"], T3_MCP_TOKEN=values["token"],
            )
            (work / "state").mkdir(exist_ok=True)
            (work / "cache").mkdir(exist_ok=True)
            lua = """
            local Threads = require('t3courier.threads')
            local State = require('t3courier.state')
            local root = os.getenv('T3COURIER_E2E_REPO') or os.getenv('T3COURIER_E2E_ROOT')
            Threads.launch('write', 'synthetic write task', {}, root, function(id)
              local f = assert(io.open(root .. '/launched', 'w')); f:write(tostring(id)); f:close()
            end)
            local done
            vim.wait(25000, function()
              for _, t in pairs(State.threads(root)) do
                if t.worktree and t.base_commit and t.status == 'done' then done = t return true end
              end
              return false
            end)
            if done then
              local f = assert(io.open(root .. '/result', 'w'))
              f:write(done.id .. '|' .. tostring(done.worktree) .. '|' .. tostring(done.base_commit)
                .. '|' .. done.status .. '|' .. tostring(done.reply)); f:close()
            end
            """
            nvim = subprocess.Popen(
                [NVIM, "--headless", "-u", str(init), "-c", "lua " + lua, "-c", "qa!"],
                env=env, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True,
            )
            deadline = time.time() + 25
            tid = None
            while time.time() < deadline and tid is None:
                if (repo / "launched").exists():
                    tid = (repo / "launched").read_text().strip()
                elif nvim.poll() is not None:
                    break
                time.sleep(0.05)
            assert tid, "write thread was never launched: %s" % nvim.stderr.read()
            server.stdin.write("reply %s synthetic write reply\n" % tid)
            server.stdin.write("settled %s completed\n" % tid)
            server.stdin.flush()
            out, err = nvim.communicate(timeout=45)
            assert (repo / "result").exists(), (
                "write thread never settled; stdout=%r stderr=%r" % (out, err)
            )
            parts = (repo / "result").read_text().split("|")
            assert parts[1] == str(worktree), "worktree path missing: %r" % parts
            assert parts[2], "base commit was not captured"
            assert parts[3] == "done", "unexpected status: %r" % parts
            assert "synthetic write reply" in parts[4], "reply not read: %r" % parts
            print("[PASS] plugin_e2e_write: worktree discovery -> base capture -> done")
        finally:
            if nvim and nvim.poll() is None:
                nvim.kill()
            server.stdin.write("quit\n")
            server.stdin.flush()
            try:
                server.wait(timeout=5)
            except subprocess.TimeoutExpired:
                server.kill()


def handler_failure_replay_e2e():
    """A throwing event handler must reconnect the stream and report the failure."""
    TMPROOT.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(prefix="t3courier-handler-e2e-", dir=str(TMPROOT)) as td:
        work = Path(td)
        server = subprocess.Popen(
            [sys.executable, str(FAKE)],
            stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
            text=True, bufsize=1,
        )
        lines = []
        nvim = None
        try:
            values = read_ready(server, lines)
            assert values.get("url"), "fake server did not start"

            init = work / "init.lua"
            init.write_text(
                "vim.env.T3_MCP_URL = %r\nvim.env.T3_MCP_TOKEN = %r\n"
                "vim.opt.rtp:prepend(%r)\nrequire('t3courier').setup()\n"
                % (values["url"], values["token"], str(ROOT))
            )
            env = dict(os.environ)
            env.update(
                T3COURIER_E2E_ROOT=str(work),
                XDG_STATE_HOME=str(work / "state"), XDG_CACHE_HOME=str(work / "cache"),
                T3_MCP_URL=values["url"], T3_MCP_TOKEN=values["token"],
            )
            (work / "state").mkdir(exist_ok=True)
            (work / "cache").mkdir(exist_ok=True)
            lua = """
            local MCP = require('t3courier.mcp')
            local root = os.getenv('T3COURIER_E2E_ROOT')
            local notes = {}
            vim.notify = function(msg) notes[#notes + 1] = tostring(msg) end
            local failed, delivered = false, 0
            MCP.subscribe('handler_failure_test', function()
              if not failed then
                failed = true
                error('synthetic handler failure')
              end
              delivered = delivered + 1
            end)
            local f = assert(io.open(root .. '/subscribed', 'w')); f:write('1'); f:close()
            vim.wait(8000, function() return delivered > 0 end)
            local out = assert(io.open(root .. '/notified', 'w'))
            out:write(table.concat(notes, '\\n')); out:close()
            local d = assert(io.open(root .. '/delivered', 'w'))
            d:write(tostring(delivered)); d:close()
            """
            nvim = subprocess.Popen(
                [NVIM, "--headless", "-u", str(init), "-c", "lua " + lua, "-c", "qa!"],
                env=env, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True,
            )
            deadline = time.time() + 15
            while time.time() < deadline and not (work / "subscribed").exists():
                if nvim.poll() is not None:
                    break
                time.sleep(0.05)
            assert (work / "subscribed").exists(), "stream was never subscribed"
            deadline = time.time() + 10
            while time.time() < deadline and not any(
                "stream connected name='handler_failure_test'" in line for line in lines
            ):
                time.sleep(0.05)
            assert any("stream connected name='handler_failure_test'" in line for line in lines), \
                "fake server never registered the stream"
            server.stdin.write("emit handler_failure_test thr_0001 synthetic failure payload\n")
            server.stdin.flush()
            nvim.communicate(timeout=30)

            connects = [x for x in lines if "stream connected name='handler_failure_test'" in x]
            assert len(connects) >= 2, "throwing handler did not reconnect the stream"
            notified = (work / "notified").read_text() if (work / "notified").exists() else ""
            assert "handler failed" in notified, "handler failure was not reported: " + notified
            delivered = (work / "delivered").read_text() if (work / "delivered").exists() else "0"
            assert int(delivered) >= 1, "failed event was not replayed after reconnect"
            print("[PASS] plugin_e2e_handler: failed event replayed after reconnect and reported")
        finally:
            if nvim and nvim.poll() is None:
                nvim.kill()
            server.stdin.write("quit\n")
            server.stdin.flush()
            try:
                server.wait(timeout=5)
            except subprocess.TimeoutExpired:
                server.kill()


def main():
    TMPROOT.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(prefix="t3courier-e2e-", dir=str(TMPROOT)) as td:
        work = Path(td)
        init = work / "init.lua"
        server = subprocess.Popen(
            [sys.executable, str(FAKE)],
            stdin=subprocess.PIPE,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
            bufsize=1,
        )
        nvim = None
        try:
            values = read_ready(server)
            init.write_text(
                "vim.env.T3_MCP_URL = %r\n"
                "vim.env.T3_MCP_TOKEN = %r\n"
                "vim.opt.rtp:prepend(%r)\n"
                "require('t3courier').setup()\n"
                % (values["url"], values["token"], str(ROOT))
            )
            env = dict(os.environ)
            env.update(
                T3COURIER_E2E_ROOT=str(work),
                XDG_STATE_HOME=str(work / "state"),
                XDG_CACHE_HOME=str(work / "cache"),
                T3_MCP_URL=values["url"],
                T3_MCP_TOKEN=values["token"],
            )
            (work / "state").mkdir(exist_ok=True)
            (work / "cache").mkdir(exist_ok=True)
            lua = """
            local Threads = require('t3courier.threads')
            local State = require('t3courier.state')
            local root = os.getenv('T3COURIER_E2E_ROOT')
            local notified = {}
            vim.notify = function(msg) notified[#notified + 1] = tostring(msg) end
            Threads.launch('readonly', 'synthetic e2e task', {}, root, function(id)
              local f = assert(io.open(root .. '/launched', 'w'))
              f:write(tostring(id)); f:close()
              local comp = State.readonly(id)
              local l = assert(io.open(root .. '/lead-id', 'w'))
              l:write(tostring(comp and comp.thread_id)); l:close()
              local r = assert(io.open(root .. '/lead-run', 'w'))
              r:write(tostring(comp and comp.run_id)); r:close()
            end)
            local done
            vim.wait(25000, function()
              for _, t in pairs(State.threads(root)) do
                if t.status == 'done' then done = t return true end
              end
              return false
            end)
            -- Notifications are coalesced on a 150 ms timer; let it flush.
            vim.wait(400, function() return false end)
            if done then
              local f = assert(io.open(root .. '/done', 'w'))
              f:write(done.id .. ' ' .. done.status .. ' ' .. tostring(done.reply)); f:close()
              local n = assert(io.open(root .. '/notified', 'w'))
              n:write(table.concat(notified, '\\n')); n:close()
            end
            """
            nvim = subprocess.Popen(
                [NVIM, "--headless", "-u", str(init), "-c", "lua " + lua, "-c", "qa!"],
                env=env,
                stdout=subprocess.PIPE,
                stderr=subprocess.PIPE,
                text=True,
            )
            # Pretend to be the agent: wait for the launch, then emit a fake
            # settle event. Nothing here is a real T3 Code request.
            deadline = time.time() + 25
            tid = None
            while time.time() < deadline and tid is None:
                if (work / "launched").exists():
                    tid = (work / "launched").read_text().strip()
                elif nvim.poll() is not None:
                    break
                time.sleep(0.05)
            assert tid, "thread was never launched (nvim stderr: %s)" % nvim.stderr.read()
            deadline = time.time() + 10
            while time.time() < deadline and not (work / "lead-run").exists():
                time.sleep(0.05)
            assert (work / "lead-run").exists(), "readonly task had no lead run id"
            lead_id = (work / "lead-id").read_text().strip()
            run_id = (work / "lead-run").read_text().strip()
            server.stdin.write("reply %s synthetic agent reply\n" % lead_id)
            server.stdin.write("settledrun %s %s completed\n" % (lead_id, run_id))
            server.stdin.flush()

            out, err = nvim.communicate(timeout=45)
            assert (work / "done").exists(), (
                "thread never settled; nvim stdout=%r stderr=%r" % (out, err)
            )
            result = (work / "done").read_text().strip()
            assert "done" in result, "unexpected final state: " + result
            assert "synthetic agent reply" in result, "agent reply was not read: " + result
            notified = (work / "notified").read_text()
            assert "finished" in notified, "no completion notification: " + notified
            print("[PASS] plugin_e2e: launch -> fake settle -> done + notification")
        finally:
            if nvim and nvim.poll() is None:
                nvim.kill()
            server.stdin.write("quit\n")
            server.stdin.flush()
            try:
                server.wait(timeout=5)
            except subprocess.TimeoutExpired:
                server.kill()
    write_mode_e2e()
    handler_failure_replay_e2e()


if __name__ == "__main__":
    main()
