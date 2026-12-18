#!/usr/bin/env python3
"""Fake T3 Code MCP server for t3courier.nvim integration testing.

Stdlib only. Serves JSON-RPC 2.0 over HTTP POST plus an SSE event stream that
mirrors the T3 Code stateless MCP transport (strict header/_meta validation).

Startup prints machine-readable connection details on stdout::

    MCP_URL=http://127.0.0.1:<port>/mcp
    T3_MCP_TOKEN=<dummy token>
    READY

All other diagnostic output is prefixed with ``[cmd]``, ``[event]``, ``[tool]``
or ``[server]`` so callers can parse the three startup lines.
"""

from __future__ import annotations

import argparse
import json
import os
import queue
import shlex
import signal
import sys
import threading
import time
from datetime import datetime, timezone
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

PROTOCOL_VERSION = "2026-07-28"
META_VERSION = "io.modelcontextprotocol/protocolVersion"
META_CAPS = "io.modelcontextprotocol/clientCapabilities"
CLIENT_CAPS = {"extensions": {"io.modelcontextprotocol/events": {}}}
VALID_FAULTS = ("http500", "malformed", "truncated", "drop")

TOOLS = [
    {
        "name": "t3_thread_launch",
        "description": "Start a new T3 Code thread.",
        "inputSchema": {
            "type": "object",
            "properties": {
                "title": {"type": "string"},
                "message": {"type": "string"},
                "projectId": {"type": "string"},
                "workspaceStrategy": {
                    "type": "object",
                    "properties": {"type": {"type": "string"}},
                },
            },
            "required": ["title", "message"],
        },
    },
    {
        "name": "t3_worktree_status",
        "description": "Get the worktree path and branch for a thread.",
        "inputSchema": {
            "type": "object",
            "properties": {"threadId": {"type": "string"}},
            "required": ["threadId"],
        },
    },
    {
        "name": "t3_worktree_list",
        "description": "List worktree refs for a thread's workspace.",
        "inputSchema": {
            "type": "object",
            "properties": {"threadId": {"type": "string"}},
            "required": ["threadId"],
        },
    },
    {
        "name": "t3_thread_read",
        "description": "Read messages in a thread.",
        "inputSchema": {
            "type": "object",
            "properties": {"threadId": {"type": "string"}},
            "required": ["threadId"],
        },
    },
    {
        "name": "t3_thread_send",
        "description": "Send a message to a thread.",
        "inputSchema": {
            "type": "object",
            "properties": {
                "threadId": {"type": "string"},
                "message": {"type": "string"},
                "mode": {"type": "string", "enum": ["auto", "queue", "steer", "restart"]},
            },
            "required": ["threadId", "message"],
        },
    },
    {
        "name": "t3_thread_list",
        "description": "List threads.",
        "inputSchema": {
            "type": "object",
            "properties": {"allProjects": {"type": "boolean"}},
            "required": ["allProjects"],
        },
    },
    {
        "name": "t3_project_list",
        "description": "List projects.",
        "inputSchema": {"type": "object", "properties": {}},
    },
    {
        "name": "t3_project_create",
        "description": "Register a project folder.",
        "inputSchema": {
            "type": "object",
            "properties": {
                "workspaceRoot": {"type": "string"},
                "title": {"type": "string"},
            },
            "required": ["workspaceRoot"],
        },
    },
]

TOOL_NAMES = {tool["name"] for tool in TOOLS}


def utc_now() -> str:
    return datetime.now(timezone.utc).isoformat(timespec="seconds").replace("+00:00", "Z")


def sse_frame(obj) -> str:
    return "data: " + json.dumps(obj, separators=(",", ":")) + "\n\n"


class Hub:
    """Shared, lock-protected state for all HTTP handler threads."""

    def __init__(self, fault=None, default_worktree=None, default_branch=None):
        self.lock = threading.RLock()
        self.fault = fault or None
        self.default_worktree = default_worktree
        self.default_branch = default_branch
        self.counter = 0
        self.event_counter = 0
        self.cursor = 0
        self.event_log = []  # cursor -> notification, for replay on reconnect
        self.threads = {}
        self.replies = {}
        self.worktrees = {}
        self.sent = []
        self.streams = []
        self._stopping = False
        self.request_shutdown = lambda: None

    @staticmethod
    def say(*parts):
        # Every diagnostic from this server is unmistakably synthetic: it is
        # never a real T3 Code request or response.
        print("[FAKE-MCP]", *parts, flush=True)

    def begin_shutdown(self) -> bool:
        with self.lock:
            if self._stopping:
                return False
            self._stopping = True
            return True

    def next_id(self, prefix: str) -> str:
        with self.lock:
            self.counter += 1
            return "%s_%04d" % (prefix, self.counter)

    def current_cursor(self):
        # Real T3 cursors are opaque strings.
        with self.lock:
            return "c%06d" % self.cursor

    def replay_after(self, cursor):
        with self.lock:
            return [message for message in self.event_log
                    if not cursor or message["params"].get("cursor", "") > cursor]

    # -- fake domain state -------------------------------------------------

    def create_thread(self, args: dict) -> dict:
        thread_id = self.next_id("thr")
        record = {
            "threadId": thread_id,
            "title": "[FAKE TEST] " + (args.get("title") or "Untitled T3 task"),
            "message": args.get("message") or "",
            "status": "running",
            "link": "https://t3.codes/FAKE-TEST/threads/" + thread_id,
            "projectId": args.get("projectId"),
            "workspaceStrategy": args.get("workspaceStrategy"),
        }
        with self.lock:
            self.threads[thread_id] = record
        self.say("[tool] t3_thread_launch -> %s" % thread_id)
        return record

    def ensure_thread(self, thread_id: str) -> dict:
        with self.lock:
            return self.threads.setdefault(
                thread_id,
                {"threadId": thread_id, "title": thread_id, "status": "running"},
            )

    def set_reply(self, thread_id: str, text: str) -> None:
        with self.lock:
            self.ensure_thread(thread_id)["reply"] = text
            self.replies[thread_id] = text
        self.say("[cmd] reply %s = %r" % (thread_id, text))

    def read_thread(self, thread_id: str) -> dict:
        with self.lock:
            record = self.ensure_thread(thread_id)
            messages = [
                {
                    "id": "msg_user",
                    "role": "user",
                    "text": record.get("message", ""),
                    "runId": record.get("runId"),
                }
            ]
            reply = self.replies.get(thread_id)
            if reply is not None:
                messages.append(
                    {
                        "id": "msg_assistant",
                        "role": "assistant",
                        "text": reply,
                        "runId": record.get("runId"),
                    }
                )
            run = record.get("runId")
            return {
                "threadId": thread_id,
                "messages": messages,
                "recentRuns": [{"runId": run, "status": "completed"}] if run else [],
            }

    def set_worktree(self, thread_id: str, path: str, branch=None) -> dict:
        entry = {
            "threadId": thread_id,
            "worktreePath": path,
            "branch": branch or ("t3courier/" + thread_id),
        }
        with self.lock:
            self.ensure_thread(thread_id)
            self.worktrees[thread_id] = entry
        self.say("[cmd] worktree %s = %s (%s)" % (thread_id, entry["worktreePath"], entry["branch"]))
        return entry

    def worktree_status(self, thread_id: str) -> dict:
        with self.lock:
            entry = self.worktrees.get(thread_id)
            if entry:
                return dict(entry)
        # Deterministic fallback so write-mode launches succeed without setup.
        return {
            "threadId": thread_id,
            "worktreePath": self.default_worktree or os.getcwd(),
            "branch": self.default_branch or ("t3courier/" + (thread_id or "unknown")),
        }

    def record_send(self, args: dict) -> dict:
        message_id = self.next_id("msg")
        entry = {
            "messageId": message_id,
            "runId": self.next_id("run"),
            "delivery": "started",
            "threadId": args.get("threadId"),
            "message": args.get("message"),
            "mode": args.get("mode", "auto"),
        }
        with self.lock:
            thread = self.ensure_thread(str(args.get("threadId")))
            thread["runId"] = entry["runId"]
            self.sent.append(entry)
        self.say("[tool] t3_thread_send %s -> %s" % (entry["threadId"], message_id))
        return entry

    def list_threads(self) -> dict:
        with self.lock:
            items = [
                {
                    "threadId": tid,
                    "title": rec.get("title"),
                    "status": rec.get("status"),
                    "link": rec.get("link"),
                }
                for tid, rec in self.threads.items()
            ]
        return {"threads": items, "items": items}

    # -- SSE stream registry -----------------------------------------------

    def add_stream(self, name) -> dict:
        stream = {"queue": queue.Queue(), "name": name, "alive": True}
        with self.lock:
            self.streams.append(stream)
        self.say("[server] stream connected name=%r (total=%d)" % (name, len(self.streams)))
        return stream

    def remove_stream(self, stream: dict) -> None:
        with self.lock:
            stream["alive"] = False
            if stream in self.streams:
                self.streams.remove(stream)
        self.say("[server] stream disconnected (total=%d)" % len(self.streams))

    def _targets(self, name):
        with self.lock:
            return [
                s
                for s in self.streams
                if s["alive"]
                and (not s["name"] or s["name"] in ("all", "*") or s["name"] == name)
            ]

    def emit_event(self, name: str, thread_id: str, data: dict) -> dict:
        with self.lock:
            self.event_counter += 1
            self.cursor += 1
            event_id = "evt_%06d" % self.event_counter
            cursor = "c%06d" % self.cursor
            message = {
                "jsonrpc": "2.0",
                "method": "notifications/events/event",
                "params": {
                    "eventId": event_id,
                    "name": name,
                    "timestamp": utc_now(),
                    "data": data,
                    "cursor": cursor,
                },
            }
            self.event_log.append(message)
            targets = [s for s in self.streams if s["alive"] and (
                not s["name"] or s["name"] in ("all", "*") or s["name"] == name
            )]
            for stream in targets:
                stream["queue"].put(message)
        self.say(
            "[event] %s %s thread=%s cursor=%s -> %d stream(s)"
            % (name, event_id, thread_id, cursor, len(targets))
        )
        return message

    def emit_control(self, method: str, params: dict, close: bool = False) -> dict:
        with self.lock:
            self.cursor += 1
            cursor = "c%06d" % self.cursor
            merged = dict(params)
            merged.setdefault("cursor", cursor)
            message = {"jsonrpc": "2.0", "method": method, "params": merged}
            self.event_log.append(message)
            targets = [s for s in self.streams if s["alive"]]
            for stream in targets:
                stream["queue"].put(message)
                if close:
                    stream["queue"].put(None)
        self.say("[event] %s cursor=%s -> %d stream(s)" % (method, cursor, len(targets)))
        return message

    # -- stdin commands -----------------------------------------------------

    def cmd_settled(self, thread_id: str, outcome: str = "completed", run_id=None) -> dict:
        with self.lock:
            record = self.ensure_thread(thread_id)
            if run_id:
                record["runId"] = run_id
            record["status"] = "done" if outcome == "completed" else "settled"
            record["outcome"] = outcome
            if thread_id not in self.replies:
                fallback = "Completed %s (%s)." % (thread_id, outcome)
                self.replies[thread_id] = fallback
                record["reply"] = fallback
            status = record["status"]
        data = {
            "threadId": thread_id,
            "runId": record.get("runId"),
            "outcome": outcome,
            "status": status,
            "name": "thread.run_settled",
        }
        return self.emit_event("thread.run_settled", thread_id, data)

    def cmd_input(self, thread_id: str) -> dict:
        request_id = self.next_id("req")
        with self.lock:
            self.ensure_thread(thread_id)["status"] = "input"
        data = {
            "threadId": thread_id,
            "requestId": request_id,
            "kind": "user_input",
            "name": "thread.needs_input",
        }
        return self.emit_event("thread.needs_input", thread_id, data)

    def status(self) -> None:
        with self.lock:
            threads = {tid: dict(rec) for tid, rec in self.threads.items()}
            replies = dict(self.replies)
            worktrees = dict(self.worktrees)
            sent = list(self.sent)
            streams = [s["name"] for s in self.streams]
            fault, cursor = self.fault, self.cursor
        self.say("[cmd] status: fault=%s cursor=%s" % (fault, cursor))
        self.say("[cmd] threads=%s" % json.dumps(threads, sort_keys=True))
        self.say("[cmd] replies=%s" % json.dumps(replies, sort_keys=True))
        self.say("[cmd] worktrees=%s" % json.dumps(worktrees, sort_keys=True))
        self.say("[cmd] sent=%s" % json.dumps(sent, sort_keys=True))
        self.say("[cmd] streams=%s" % json.dumps(streams))


HELP = """[cmd] commands:
[cmd]   help
[cmd]   reply <threadId> <text...>
[cmd]   settled <threadId> [outcome]      (default: completed)
[cmd]   input <threadId>
[cmd]   emit <name> <threadId> <text...>   (arbitrary event stream)
[cmd]   worktree <threadId> <path> [branch]
[cmd]   error <text...>                  (notifications/events/error)
[cmd]   terminate [text...]              (notifications/events/terminated + close)
[cmd]   status
[cmd]   fail <http500|malformed|truncated|drop|off>
[cmd]   quit"""


def stdin_loop(hub: Hub) -> None:
    try:
        for raw in sys.stdin:
            line = raw.strip()
            if not line:
                continue
            try:
                parts = shlex.split(line)
            except ValueError:
                parts = line.split()
            if not parts:
                continue
            cmd = parts[0].lower()
            args = parts[1:]
            try:
                if cmd == "help":
                    hub.say(HELP)
                elif cmd == "reply":
                    if len(args) < 2:
                        hub.say("[cmd] usage: reply <threadId> <text...>")
                    else:
                        hub.set_reply(args[0], " ".join(args[1:]))
                elif cmd == "settled":
                    if not args:
                        hub.say("[cmd] usage: settled <threadId> [outcome]")
                    else:
                        hub.cmd_settled(args[0], args[1] if len(args) > 1 else "completed")
                elif cmd == "settledrun":
                    if len(args) < 2:
                        hub.say("[cmd] usage: settledrun <threadId> <runId> [outcome]")
                    else:
                        hub.cmd_settled(args[0], args[2] if len(args) > 2 else "completed",
                                        run_id=args[1])
                elif cmd == "input":
                    if not args:
                        hub.say("[cmd] usage: input <threadId>")
                    else:
                        hub.cmd_input(args[0])
                elif cmd == "emit":
                    if len(args) < 3:
                        hub.say("[cmd] usage: emit <name> <threadId> <text...>")
                    else:
                        hub.emit_event(args[0], args[1], {
                            "threadId": args[1], "outcome": "completed",
                            "text": " ".join(args[2:]),
                        })
                elif cmd == "worktree":
                    if len(args) < 2:
                        hub.say("[cmd] usage: worktree <threadId> <path> [branch]")
                    else:
                        hub.set_worktree(args[0], args[1], args[2] if len(args) > 2 else None)
                elif cmd == "error":
                    if not args:
                        hub.say("[cmd] usage: error <text...>")
                    else:
                        hub.emit_control(
                            "notifications/events/error",
                            {"error": {"code": -32000, "message": " ".join(args)}},
                        )
                elif cmd == "terminate":
                    hub.emit_control(
                        "notifications/events/terminated",
                        {
                            "error": {
                                "code": -32000,
                                "message": " ".join(args) or "stream terminated by fake_mcp",
                            }
                        },
                        close=True,
                    )
                elif cmd == "status":
                    hub.status()
                elif cmd == "fail":
                    if not args:
                        hub.say("[cmd] usage: fail <http500|malformed|truncated|drop|off>")
                    else:
                        mode = args[0].lower()
                        if mode in ("off", "none", "false"):
                            hub.fault = None
                        elif mode in VALID_FAULTS:
                            hub.fault = mode
                        else:
                            hub.say("[cmd] unknown fault mode: %s" % mode)
                            continue
                        hub.say("[cmd] fault mode = %s" % (hub.fault or "off"))
                elif cmd in ("quit", "exit"):
                    hub.say("[cmd] shutting down")
                    hub.request_shutdown()
                    break
                else:
                    hub.say("[cmd] unknown command: %s (try help)" % cmd)
            except Exception as exc:  # never let a bad command kill the thread
                hub.say("[cmd] error while running %r: %r" % (line, exc))
    except Exception as exc:
        hub.say("[cmd] stdin reader stopped: %r" % exc)


class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    wbufsize = 0
    hub: Hub = None
    token: str = ""

    def log_message(self, fmt, *args):
        # Keep stdout clean: only Hub.say writes there.
        return

    def do_GET(self):
        if self.path in ("/", "/health"):
            self._json(200, {"ok": True, "fake_mcp": True})
        else:
            self._json(404, {"error": "not found"})

    def do_POST(self):
        try:
            length = int(self.headers.get("Content-Length", "0"))
        except (TypeError, ValueError):
            length = 0
        raw = self.rfile.read(length) if length > 0 else b""
        try:
            request = json.loads(raw.decode("utf-8"))
        except Exception:
            request = None
        if not isinstance(request, dict):
            self._json(400, self._rpc_error(None, -32700, "Parse error: expected JSON object"))
            return

        request_id = request.get("id")
        method = request.get("method")

        # JSON-RPC notifications (no id) are acknowledged without validation.
        if request_id is None:
            self.send_response(202)
            self.send_header("Content-Length", "0")
            self.end_headers()
            return

        if self.headers.get("Authorization") != "Bearer " + self.token:
            self._json(401, self._rpc_error(request_id, -32001, "Unauthorized"))
            return

        errors = self._validate(request)
        if errors:
            self._json(
                400,
                self._rpc_error(request_id, -32600, "Bad Request: " + "; ".join(errors)),
            )
            return

        fault = self.hub.fault
        if method == "events/stream" and fault in ("truncated", "drop"):
            self._stream(request, fault)
            return
        if fault == "http500":
            self._json(
                500,
                self._rpc_error(request_id, -32603, "injected fault: http500"),
            )
            return
        if fault == "malformed":
            self._raw(200, b"this is not valid json {", "application/json")
            return

        if method == "initialize":
            result = {
                "protocolVersion": PROTOCOL_VERSION,
                "capabilities": {
                    "tools": {"listChanged": False},
                    "logging": {},
                    "extensions": {"io.modelcontextprotocol/events": {}},
                },
                "serverInfo": {"name": "fake-t3-mcp", "version": "0.1.0"},
            }
            self._json(200, self._rpc_result(request_id, result))
        elif method == "ping":
            self._json(200, self._rpc_result(request_id, {}))
        elif method == "tools/list":
            self._json(200, self._rpc_result(request_id, {"tools": TOOLS}))
        elif method == "tools/call":
            self._json(200, self._rpc_result(request_id, self._call_tool(request)))
        elif method == "events/stream":
            self._stream(request, None)
        else:
            self._json(
                200,
                self._rpc_error(request_id, -32601, "Method not found: %s" % method),
            )

    # -- validation --------------------------------------------------------

    def _validate(self, request: dict):
        errors = []
        params = request.get("params")
        if not isinstance(params, dict):
            return ["params must be an object"]
        meta = params.get("_meta")
        if not isinstance(meta, dict):
            return ["missing params._meta"]

        if META_VERSION not in meta:
            errors.append("missing params._meta[%r]" % META_VERSION)
        if META_CAPS not in meta:
            errors.append("missing params._meta[%r]" % META_CAPS)
        else:
            caps = meta[META_CAPS]
            if isinstance(caps, dict):
                ext = caps.get("extensions")
                if isinstance(ext, dict):
                    events = ext.get("io.modelcontextprotocol/events")
                    if events is not None and not isinstance(events, dict):
                        errors.append("clientCapabilities.events must be an object, not an array")

        method = request.get("method")
        header_method = self.headers.get("mcp-method")
        if header_method != method:
            errors.append(
                "mcp-method header %r does not match method %r" % (header_method, method)
            )

        header_version = self.headers.get("mcp-protocol-version")
        meta_version = meta.get(META_VERSION)
        if META_VERSION in meta and header_version != meta_version:
            errors.append(
                "mcp-protocol-version header %r does not match _meta value %r"
                % (header_version, meta_version)
            )

        if method in ("tools/call", "events/stream"):
            name = params.get("name")
            header_name = self.headers.get("mcp-name")
            if name is None:
                errors.append("%s requires params.name" % method)
            elif header_name != name:
                errors.append(
                    "mcp-name header %r does not match params.name %r" % (header_name, name)
                )
        return errors

    # -- tool dispatch -----------------------------------------------------

    def _call_tool(self, request: dict) -> dict:
        params = request.get("params") or {}
        name = params.get("name")
        args = params.get("arguments") or {}
        if not isinstance(args, dict):
            args = {}
        if name not in TOOL_NAMES:
            return {"isError": True, "content": [{"type": "text", "text": "Unknown tool: %s" % name}]}

        if name == "t3_project_list":
            result = {"projects": [], "nextCursor": None}
        elif name == "t3_project_create":
            result = {
                "id": "fake-project",
                "workspaceRoot": args.get("workspaceRoot"),
                "title": args.get("title") or "project",
            }
        elif name == "t3_thread_launch":
            record = self.hub.create_thread(args)
            result = {
                "threadId": record["threadId"],
                "id": record["threadId"],
                "link": record["link"],
                "title": record["title"],
                "status": "running",
            }
        elif name == "t3_worktree_status":
            result = self.hub.worktree_status(args.get("threadId"))
        elif name == "t3_worktree_list":
            status = self.hub.worktree_status(args.get("threadId"))
            result = {
                "isRepo": True,
                "refs": [{
                    "name": status.get("branch") or ("t3courier/" + str(args.get("threadId"))),
                    "current": True,
                    "worktreePath": status.get("worktreePath"),
                }],
                "totalCount": 1,
                "nextCursor": None,
            }
        elif name == "t3_thread_read":
            result = self.hub.read_thread(args.get("threadId"))
        elif name == "t3_thread_send":
            result = self.hub.record_send(args)
        elif name == "t3_thread_list":
            result = self.hub.list_threads()
        else:  # pragma: no cover - guarded by TOOL_NAMES
            result = {}

        return {
            "content": [{"type": "text", "text": json.dumps(result, separators=(",", ":"))}],
            "structuredContent": result,
        }

    # -- SSE ---------------------------------------------------------------

    def _stream(self, request: dict, fault) -> None:
        params = request.get("params") or {}
        name = params.get("name")
        heartbeat = params.get("heartbeatMs", 30000)
        self.send_response(200)
        self.send_header("Content-Type", "text/event-stream")
        self.send_header("Cache-Control", "no-cache")
        self.send_header("Connection", "keep-alive")
        self.send_header("X-Accel-Buffering", "no")
        self.end_headers()

        stream = self.hub.add_stream(name)
        try:
            active = {
                "jsonrpc": "2.0",
                "method": "notifications/events/active",
                "params": {
                    "cursor": self.hub.current_cursor(),
                    "truncated": fault == "truncated",
                    "heartbeatMs": heartbeat,
                },
            }
            self._write(sse_frame(active))
            # Replay events after the cursor the client passed, so reconnect
            # from an unchanged cursor really redelivers a failed event.
            for message in self.hub.replay_after(params.get("cursor")):
                if name in ("all", "*") or message["params"].get("name") == name:
                    self._write(sse_frame(message))
            if fault == "truncated":
                # Incomplete frame: exercises the client's tolerant SSE parser.
                self._write('data: {"jsonrpc":"2.0","method":"notifications/ev\n')
                return
            if fault == "drop":
                return

            last_keepalive = time.monotonic()
            while True:
                try:
                    message = stream["queue"].get(timeout=0.5)
                except queue.Empty:
                    if time.monotonic() - last_keepalive >= 10:
                        self._write(": keepalive\n\n")
                        last_keepalive = time.monotonic()
                    continue
                if message is None:
                    return
                self._write(sse_frame(message))
        except (BrokenPipeError, ConnectionResetError, OSError, ValueError):
            pass
        finally:
            self.hub.remove_stream(stream)
            # An SSE response has no Content-Length; force the socket closed so
            # clients observe EOF instead of waiting for another request.
            self.close_connection = True

    def _write(self, text: str) -> None:
        self.wfile.write(text.encode("utf-8"))
        self.wfile.flush()

    # -- response helpers --------------------------------------------------

    @staticmethod
    def _rpc_result(request_id, result) -> dict:
        return {"jsonrpc": "2.0", "id": request_id, "result": result}

    @staticmethod
    def _rpc_error(request_id, code, message) -> dict:
        return {
            "jsonrpc": "2.0",
            "id": request_id,
            "error": {"code": code, "message": message},
        }

    def _json(self, status: int, obj) -> None:
        body = json.dumps(obj, separators=(",", ":")).encode("utf-8")
        self._raw(status, body, "application/json")

    def _raw(self, status: int, body: bytes, content_type: str) -> None:
        self.send_response(status)
        self.send_header("Content-Type", content_type)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        try:
            self.wfile.write(body)
            self.wfile.flush()
        except (BrokenPipeError, ConnectionResetError, OSError):
            pass


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--host", default="127.0.0.1")
    parser.add_argument("--port", type=int, default=0, help="0 = ephemeral")
    parser.add_argument("--fail", choices=VALID_FAULTS, default=None)
    parser.add_argument("--token", default="fake-token-t3courier")
    parser.add_argument("--worktree", nargs=2, metavar=("PATH", "BRANCH"), default=None)
    args = parser.parse_args()

    hub = Hub(args.fail,
              default_worktree=args.worktree[0] if args.worktree else None,
              default_branch=args.worktree[1] if args.worktree else None)
    Handler.hub = hub
    Handler.token = args.token

    server = ThreadingHTTPServer((args.host, args.port), Handler)
    port = server.server_address[1]
    url = "http://%s:%d/mcp" % (args.host, port)

    print("[FAKE-MCP] SYNTHETIC TEST SERVER — NOT connected to T3 Code.")
    print("[FAKE-MCP] All tool calls, events and replies below are test data only.")
    print("MCP_URL=%s" % url)
    print("T3_MCP_TOKEN=%s" % args.token)
    print("READY")
    sys.stdout.flush()

    def stop():
        if hub.begin_shutdown():
            threading.Thread(target=server.shutdown, daemon=True).start()

    hub.request_shutdown = stop

    def on_signal(signum, _frame):
        hub.say("[server] signal %d received" % signum)
        stop()

    signal.signal(signal.SIGTERM, on_signal)
    signal.signal(signal.SIGINT, on_signal)

    threading.Thread(target=stdin_loop, args=(hub,), daemon=True).start()
    try:
        server.serve_forever(poll_interval=0.2)
    finally:
        server.server_close()
        hub.say("[server] stopped")
    return 0


if __name__ == "__main__":
    sys.exit(main())
