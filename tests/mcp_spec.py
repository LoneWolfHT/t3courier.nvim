#!/usr/bin/env python3
"""Integration tests for tests/fake_mcp.py (stdlib only).

Starts the fake server as a subprocess, exercises the strict JSON-RPC header
validation, the tool results and the SSE event stream, and covers fault modes.
"""

from __future__ import annotations

import copy
import json
import os
import queue
import subprocess
import sys
import threading
import time
import traceback
import urllib.error
import urllib.request

HERE = os.path.dirname(os.path.abspath(__file__))
SERVER = os.path.join(HERE, "fake_mcp.py")

PROTOCOL_VERSION = "2026-07-28"
META_VERSION = "io.modelcontextprotocol/protocolVersion"
META_CAPS = "io.modelcontextprotocol/clientCapabilities"
CAPS_VALUE = {"extensions": {"io.modelcontextprotocol/events": {}}}

TOOL_NAMES = (
    "t3_thread_launch",
    "t3_worktree_status",
    "t3_worktree_list",
    "t3_thread_read",
    "t3_thread_send",
    "t3_thread_list",
    "t3_project_list",
    "t3_project_create",
)

AUTH_TOKEN = None


# ---------------------------------------------------------------------------
# helpers
# ---------------------------------------------------------------------------


def meta(protocol=PROTOCOL_VERSION, include_caps=True):
    value = {META_VERSION: protocol}
    if include_caps:
        value[META_CAPS] = copy.deepcopy(CAPS_VALUE)
    return value


def build_request(method, params=None, request_id=1, name=None, protocol=PROTOCOL_VERSION):
    """Build a *valid* stateless-MCP request: payload + required headers."""
    params = dict(params or {})
    params["_meta"] = meta(protocol)
    payload = {
        "jsonrpc": "2.0",
        "id": request_id,
        "method": method,
        "params": params,
    }
    headers = {
        "Content-Type": "application/json",
        "Accept": "application/json, text/event-stream",
        "Authorization": "Bearer " + (AUTH_TOKEN or "fake-token-t3courier"),
        "mcp-protocol-version": protocol,
        "mcp-method": method,
    }
    if name is not None:
        headers["mcp-name"] = name
    return payload, headers


def post(url, payload, headers, timeout=5):
    request = urllib.request.Request(
        url,
        data=json.dumps(payload).encode("utf-8"),
        headers=headers,
        method="POST",
    )
    try:
        with urllib.request.urlopen(request, timeout=timeout) as response:
            return response.status, response.read().decode("utf-8")
    except urllib.error.HTTPError as exc:
        return exc.code, exc.read().decode("utf-8")


def rpc(url, payload, headers, timeout=5):
    """post() plus JSON parsing (malformed bodies are returned verbatim)."""
    status, body = post(url, payload, headers, timeout)
    try:
        return status, json.loads(body)
    except ValueError:
        return status, {"__nonjson__": body}


class FakeServer:
    def __init__(self, fail=None):
        cmd = [sys.executable, SERVER]
        if fail:
            cmd += ["--fail", fail]
        self.proc = subprocess.Popen(
            cmd,
            stdin=subprocess.PIPE,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
            bufsize=1,
        )
        self.lines = queue.Queue()
        threading.Thread(target=self._drain, daemon=True).start()
        self.url = None
        self.token = None
        deadline = time.monotonic() + 10
        while time.monotonic() < deadline:
            try:
                line = self.lines.get(timeout=0.2)
            except queue.Empty:
                if self.proc.poll() is not None:
                    raise RuntimeError("fake_mcp exited early: %s" % self.proc.stderr.read())
                continue
            line = line.strip()
            if line.startswith("MCP_URL="):
                self.url = line.split("=", 1)[1]
            elif line.startswith("T3_MCP_TOKEN="):
                self.token = line.split("=", 1)[1]
            elif line == "READY":
                break
        if not self.url or not self.token:
            self.close()
            raise RuntimeError("did not get startup lines from fake_mcp")
        global AUTH_TOKEN
        AUTH_TOKEN = self.token

    def _drain(self):
        try:
            for line in self.proc.stdout:
                self.lines.put(line)
        except Exception:
            pass

    def command(self, text):
        self.proc.stdin.write(text.rstrip("\n") + "\n")
        self.proc.stdin.flush()
        # Commands are consumed on the server's stdin thread; give it a short
        # turn before the next HTTP call depends on the state change.
        time.sleep(0.15)

    def call(self, method, params=None, request_id=1, name=None, tool=None):
        """Call a method with a valid stateless-MCP request and parse JSON."""
        if method == "tools/call":
            name = name or tool
        payload, headers = build_request(method, params, request_id, name)
        status, body = post(self.url, payload, headers)
        try:
            parsed = json.loads(body)
        except Exception:
            parsed = {"__nonjson__": body}
        return status, parsed

    def close(self):
        if self.proc.poll() is None:
            try:
                self.command("quit")
            except Exception:
                pass
            try:
                self.proc.wait(timeout=5)
            except subprocess.TimeoutExpired:
                self.proc.kill()
                self.proc.wait(timeout=5)
        for stream in (getattr(self, "_streams", None) or []):
            stream.close()

    def __enter__(self):
        return self

    def __exit__(self, *_):
        self.close()


class EventStream:
    """URL-opened SSE reader; frames are parsed into a queue."""

    def __init__(self, server, name, cursor=None, timeout=20):
        payload, headers = build_request(
            "events/stream",
            {"name": name, "cursor": cursor, "heartbeatMs": 30000},
            request_id=2,
            name=name,
        )
        request = urllib.request.Request(
            server.url,
            data=json.dumps(payload).encode("utf-8"),
            headers=headers,
            method="POST",
        )
        self.name = name
        self.response = urllib.request.urlopen(request, timeout=timeout)
        self.q = queue.Queue()
        self.thread = threading.Thread(target=self._read, daemon=True)
        self.thread.start()
        server._streams = getattr(server, "_streams", [])
        server._streams.append(self)

    def _read(self):
        data_lines = []
        try:
            for raw in self.response:
                line = raw.decode("utf-8", "replace").rstrip("\r\n")
                if line.startswith("data:"):
                    data_lines.append(line[5:].lstrip())
                elif line == "" and data_lines:
                    data = "\n".join(data_lines)
                    data_lines = []
                    if data and data != "[DONE]":
                        try:
                            self.q.put(json.loads(data))
                        except Exception:
                            self.q.put({"__malformed_frame__": data})
        except Exception as exc:
            self.q.put({"__reader_error__": repr(exc)})
        finally:
            self.q.put({"__eof__": True})

    def next(self, timeout=5):
        try:
            item = self.q.get(timeout=timeout)
        except queue.Empty:
            raise AssertionError("no SSE frame within %.1fs on stream %r" % (timeout, self.name))
        if "__reader_error__" in item or "__eof__" in item:
            raise AssertionError("stream ended: %s" % item)
        return item

    def expect_silence(self, timeout=0.5):
        try:
            item = self.q.get(timeout=timeout)
        except queue.Empty:
            return
        raise AssertionError("unexpected frame on stream %r: %s" % (self.name, item))

    def wait_eof(self, timeout=5):
        deadline = time.monotonic() + timeout
        while True:
            remaining = max(0.1, deadline - time.monotonic())
            try:
                item = self.q.get(timeout=remaining)
            except queue.Empty:
                raise AssertionError("stream %r did not close within %.1fs" % (self.name, timeout))
            if item == {"__eof__": True}:
                return
            if "__reader_error__" in item:
                raise AssertionError("stream %r reader error: %s" % (self.name, item))

    def close(self):
        try:
            self.response.close()
        except Exception:
            pass


def tool_payload(response):
    assert "result" in response, "expected result, got %s" % response
    result = response["result"]
    assert isinstance(result.get("content"), list), "result.content must be a list"
    text_item = result["content"][0]
    assert text_item["type"] == "text", "content[0].type must be text"
    structured = json.loads(text_item["text"])
    assert result.get("structuredContent") == structured, (
        "structuredContent must equal the JSON in content[0].text"
    )
    return structured


# ---------------------------------------------------------------------------
# tests
# ---------------------------------------------------------------------------


def test_startup_and_valid_request_shape():
    with FakeServer() as server:
        assert server.url.startswith("http://127.0.0.1:"), server.url
        assert server.token, "token was empty"
        payload, headers = build_request("tools/list", {}, name=None)
        assert headers["mcp-protocol-version"] == payload["params"]["_meta"][META_VERSION]
        assert headers["mcp-method"] == payload["method"]
        assert META_CAPS in payload["params"]["_meta"]
        status, response = rpc(server.url, payload, headers)
        assert status == 200, (status, response)
        assert response["jsonrpc"] == "2.0" and response["id"] == payload["id"]


def test_strict_header_validation():
    with FakeServer() as server:
        # Valid initialize is accepted.
        payload, headers = build_request("initialize", {}, request_id=10)
        status, response = rpc(server.url, payload, headers)
        assert status == 200, (status, response)
        assert response["result"]["protocolVersion"] == PROTOCOL_VERSION

        # Missing/wrong Authorization header -> 401.
        p, h = build_request("initialize", {}, request_id=9)
        h.pop("Authorization")
        status, response = rpc(server.url, p, h)
        assert status == 401, (status, response)
        p, h = build_request("initialize", {}, request_id=9)
        h["Authorization"] = "Bearer wrong-token"
        status, response = rpc(server.url, p, h)
        assert status == 401, (status, response)

        # Missing mcp-method -> 400 with a JSON-RPC error.
        p, h = build_request("initialize", {}, request_id=11)
        h.pop("mcp-method")
        status, response = rpc(server.url, p, h)
        assert status == 400, (status, response)
        assert response["error"]["code"] == -32600
        assert "mcp-method" in response["error"]["message"]

        # Missing mcp-protocol-version -> 400.
        p, h = build_request("initialize", {}, request_id=12)
        h.pop("mcp-protocol-version")
        status, response = rpc(server.url, p, h)
        assert status == 400, (status, response)
        assert "mcp-protocol-version" in response["error"]["message"]

        # Mismatched protocol version header -> 400.
        p, h = build_request("initialize", {}, request_id=13, protocol=PROTOCOL_VERSION)
        h["mcp-protocol-version"] = "1999-01-01"
        status, response = rpc(server.url, p, h)
        assert status == 400, (status, response)
        assert "mcp-protocol-version" in response["error"]["message"]

        # extensions.events encoded as an array (Neovim's empty-table default)
        # -> 400; real T3 Code requires an object here.
        p, h = build_request("initialize", {}, request_id=14)
        p["params"]["_meta"][META_CAPS]["extensions"]["io.modelcontextprotocol/events"] = []
        status, response = rpc(server.url, p, h)
        assert status == 400, (status, response)
        assert "object" in response["error"]["message"], response

        # Missing clientCapabilities _meta -> 400.
        p, h = build_request("initialize", {}, request_id=14)
        p["params"]["_meta"].pop(META_CAPS)
        status, response = rpc(server.url, p, h)
        assert status == 400, (status, response)
        assert META_CAPS in response["error"]["message"]

        # tools/call requires mcp-name matching params.name.
        p, h = build_request(
            "tools/call",
            {"name": "t3_thread_list", "arguments": {"allProjects": True}},
            request_id=15,
            name="t3_thread_list",
        )
        status, response = rpc(server.url, p, h)
        assert status == 200, (status, response)

        h.pop("mcp-name")
        status, response = rpc(server.url, p, h)
        assert status == 400, (status, response)
        assert "mcp-name" in response["error"]["message"]

        h["mcp-name"] = "wrong-tool-name"
        status, response = rpc(server.url, p, h)
        assert status == 400, (status, response)
        assert "mcp-name" in response["error"]["message"]


def test_tools():
    with FakeServer() as server:
        status, response = server.call("tools/list", {}, request_id=20)
        assert status == 200, (status, response)
        tools = response["result"]["tools"]
        names = [tool["name"] for tool in tools]
        for expected in TOOL_NAMES:
            assert expected in names, "missing tool %s in %s" % (expected, names)
        for tool in tools:
            assert tool["inputSchema"]["type"] == "object", tool
            assert isinstance(tool["inputSchema"]["properties"], dict), tool

        status, response = server.call(
            "tools/call",
            {
                "name": "t3_thread_launch",
                "arguments": {
                    "title": "Fix the bug",
                    "message": "Please fix it",
                    "workspaceStrategy": {"type": "worktree"},
                },
            },
            request_id=21,
            tool="t3_thread_launch",
        )
        assert status == 200, (status, response)
        launched = tool_payload(response)
        thread_id = launched["threadId"]
        assert thread_id and launched["link"], launched

        status, response = server.call(
            "tools/call",
            {"name": "t3_worktree_status", "arguments": {"threadId": thread_id}},
            request_id=22,
            tool="t3_worktree_status",
        )
        assert status == 200, (status, response)
        wt = tool_payload(response)
        assert wt["worktreePath"] and wt["branch"], wt

        server.command("worktree %s /tmp/opencode/fake-wt feature/fake" % thread_id)
        status, response = server.call(
            "tools/call",
            {"name": "t3_worktree_status", "arguments": {"threadId": thread_id}},
            request_id=23,
            tool="t3_worktree_status",
        )
        wt = tool_payload(response)
        assert wt["worktreePath"] == "/tmp/opencode/fake-wt", wt
        assert wt["branch"] == "feature/fake", wt

        status, response = server.call(
            "tools/call",
            {"name": "t3_worktree_list", "arguments": {"threadId": thread_id}},
            request_id=25,
            tool="t3_worktree_list",
        )
        assert status == 200, (status, response)
        listed = tool_payload(response)
        assert listed["refs"][0]["current"] is True, listed
        assert listed["refs"][0]["worktreePath"] == "/tmp/opencode/fake-wt", listed

        server.command("reply %s All done, looks good." % thread_id)
        status, response = server.call(
            "tools/call",
            {"name": "t3_thread_read", "arguments": {"threadId": thread_id}},
            request_id=24,
            tool="t3_thread_read",
        )
        assert status == 200, (status, response)
        messages = tool_payload(response)["messages"]
        assert any(
            m.get("role") in ("assistant", "agent")
            and "All done" in m.get("text", "")
            for m in messages
        ), messages

        status, response = server.call(
            "tools/call",
            {
                "name": "t3_thread_send",
                "arguments": {"threadId": thread_id, "message": "one more thing", "mode": "auto"},
            },
            request_id=25,
            tool="t3_thread_send",
        )
        assert status == 200, (status, response)
        assert tool_payload(response)["messageId"], response

        status, response = server.call(
            "tools/call",
            {"name": "t3_thread_list", "arguments": {"allProjects": True}},
            request_id=26,
            tool="t3_thread_list",
        )
        assert status == 200, (status, response)
        threads = tool_payload(response)["threads"]
        assert any(t["threadId"] == thread_id for t in threads), threads


def test_event_stream():
    with FakeServer() as server:
        status, launch = server.call(
            "tools/call",
            {"name": "t3_thread_launch", "arguments": {"title": "Events", "message": "go"}},
            request_id=30,
            tool="t3_thread_launch",
        )
        assert status == 200, launch
        thread_id = tool_payload(launch)["threadId"]

        settled_stream = EventStream(server, "thread.run_settled")
        input_stream = EventStream(server, "thread.needs_input")

        active_settled = settled_stream.next()
        assert active_settled["method"] == "notifications/events/active", active_settled
        params = active_settled["params"]
        assert "cursor" in params and params["truncated"] is False, params
        assert params["heartbeatMs"] == 30000, params

        active_input = input_stream.next()
        assert active_input["method"] == "notifications/events/active", active_input

        server.command("settled %s completed" % thread_id)
        event = settled_stream.next()
        assert event["method"] == "notifications/events/event", event
        p = event["params"]
        for key in ("eventId", "name", "timestamp", "data", "cursor"):
            assert key in p, "event params missing %s: %s" % (key, p)
        assert p["name"] == "thread.run_settled", p
        assert p["data"]["threadId"] == thread_id, p
        assert p["data"]["outcome"] == "completed", p
        assert isinstance(p["cursor"], str) and p["cursor"] != params["cursor"], p
        input_stream.expect_silence()

        server.command("input %s" % thread_id)
        event = input_stream.next()
        assert event["method"] == "notifications/events/event", event
        p = event["params"]
        assert p["name"] == "thread.needs_input", p
        assert p["data"]["threadId"] == thread_id, p
        assert p["data"]["requestId"] and p["data"]["kind"], p
        assert p["cursor"] != active_input["params"]["cursor"], p
        settled_stream.expect_silence()

        # notifications/events/error and .../terminated are also supported.
        server.command("error something went wrong")
        error = settled_stream.next()
        assert error["method"] == "notifications/events/error", error
        assert "wrong" in error["params"]["error"]["message"], error

        server.command("terminate bye")
        terminated = settled_stream.next()
        assert terminated["method"] == "notifications/events/terminated", terminated
        assert "bye" in terminated["params"]["error"]["message"], terminated
        settled_stream.wait_eof(timeout=3)


def test_fault_http500_and_off():
    with FakeServer(fail="http500") as server:
        payload, headers = build_request("tools/list", {}, request_id=40)
        status, response = rpc(server.url, payload, headers)
        assert status == 500, (status, response)
        assert "injected fault" in response["error"]["message"], response

        server.command("fail off")
        # Give the stdin thread a moment to apply the change.
        deadline = time.monotonic() + 3
        while time.monotonic() < deadline:
            status, response = rpc(server.url, payload, headers)
            if status == 200:
                break
            time.sleep(0.05)
        assert status == 200, (status, response)
        assert "tools" in response["result"], response


def test_fault_malformed():
    with FakeServer(fail="malformed") as server:
        payload, headers = build_request("tools/list", {}, request_id=41)
        status, body = post(server.url, payload, headers)
        assert status == 200, (status, body)
        try:
            json.loads(body)
        except ValueError:
            pass
        else:
            raise AssertionError("malformed fault returned valid JSON: %r" % body)


def test_fault_truncated():
    with FakeServer(fail="truncated") as server:
        stream = EventStream(server, "thread.run_settled")
        frame = stream.next()
        assert frame["method"] == "notifications/events/active", frame
        assert frame["params"]["truncated"] is True, frame
        # Truncated streams close after an intentionally partial frame.
        stream.wait_eof(timeout=3)


def test_fault_drop_and_bad_commands():
    with FakeServer(fail="drop") as server:
        stream = EventStream(server, "thread.run_settled")
        frame = stream.next()
        assert frame["method"] == "notifications/events/active", frame
        stream.wait_eof(timeout=3)

        for command in (
            "not-a-command",
            "reply",
            "settled",
            "input",
            "worktree",
            "fail nonsense",
            "fail off",
            "status",
        ):
            server.command(command)
        # Server is still alive and serving after malformed stdin commands.
        payload, headers = build_request("tools/list", {}, request_id=42)
        status, response = rpc(server.url, payload, headers)
        assert status == 200 and "tools" in response["result"], (status, response)


TESTS = [
    test_startup_and_valid_request_shape,
    test_strict_header_validation,
    test_tools,
    test_event_stream,
    test_fault_http500_and_off,
    test_fault_malformed,
    test_fault_truncated,
    test_fault_drop_and_bad_commands,
]


def main():
    passed = failed = 0
    for test in TESTS:
        started = time.monotonic()
        try:
            test()
        except Exception:
            failed += 1
            print("[FAIL] %s (%.2fs)" % (test.__name__, time.monotonic() - started))
            print(traceback.format_exc(), end="")
        else:
            passed += 1
            print("[PASS] %s (%.2fs)" % (test.__name__, time.monotonic() - started))
    print("\nSummary: %d passed, %d failed" % (passed, failed))
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main())
