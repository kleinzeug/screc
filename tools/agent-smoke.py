#!/usr/bin/env python3
"""Drives the agent interface of a test build from outside, like a client.

    tools/agent-smoke.py path/to/agenttest.app [--only access,waiting]

The app must be a sandboxed Debug build with its own bundle identifier; how to
make one is described in plans/agent-interface.md. The script refuses anything
else, starts the app itself with synthetic pictures, and ends it by process ID.
Standard library only.
"""
import argparse
import base64
import concurrent.futures
import hashlib
import http.client
import json
import os
import plistlib
import re
import secrets
import signal
import shutil
import socket
import subprocess
import sys
import tempfile
import time
import tomllib
import urllib.parse

BUNDLE_ID = "app.screc.agenttest"
PORT = 47935
TOOLS = ["claude-code", "codex"]
TOKENS = {tool: "screc_" + secrets.token_urlsafe(32) for tool in TOOLS}
MODERN, LEGACY = "2026-07-28", "2025-06-18"

failures = []
checks = 0


def check(name, passed, detail=""):
    global checks
    checks += 1
    print(f"{'  ok  ' if passed else ' FAIL '} {name}" + ("" if passed else f"   {detail}"), flush=True)
    if not passed:
        failures.append(name)
    return passed


# --- The app -----------------------------------------------------------------

class App:
    """The test build, running or not."""

    def __init__(self, path):
        self.path = os.path.realpath(path)
        self.executable = os.path.join(self.path, "Contents/MacOS/screc")
        with open(os.path.join(self.path, "Contents/Info.plist"), "rb") as file:
            identifier = plistlib.load(file)["CFBundleIdentifier"]
        entitlements = subprocess.run(["codesign", "-d", "--entitlements", "-", self.path],
                                      capture_output=True, text=True)
        if identifier != BUNDLE_ID or "app-sandbox" not in entitlements.stdout + entitlements.stderr:
            sys.exit("Refusing: not a sandboxed build with its own bundle identifier.")

    def pids(self):
        listing = subprocess.run(["ps", "-axo", "pid=,comm="], capture_output=True, text=True).stdout
        return [int(pid) for pid, command in
                (line.strip().split(None, 1) for line in listing.splitlines() if line.strip())
                if command == self.executable]

    def launch(self, *extra, enabled=True, waits=True):
        assert not self.pids(), "already running"
        hashes = ",".join(hashlib.sha256(TOKENS[tool].encode()).hexdigest() for tool in TOOLS)
        # No test may reach the internet, whatever is left of an earlier one.
        for name, value in {"-liveStreamingEnabled": "NO", "-liveRelays": "ws://127.0.0.1:9",
                            "-liveBind": "127.0.0.1"}.items():
            if name not in extra:
                extra += (name, value)
        subprocess.run(["open", "-n", "-g", self.path, "--args",
                        "-hasCompletedOnboarding", "YES", "-debugMode", "YES",
                        # Finishing a recording would ask to send notifications.
                        "-notifyOnFinish", "NO",
                        "-agentPort", str(PORT), "-agentTestTokenHashes", hashes,
                        "-agentInterfaceEnabled", "YES" if enabled else "NO", *extra], check=True)
        until(lambda: self.pids(), "the app to start")
        if enabled and waits:
            until(lambda: reachable(), "the port")

    def quit(self):
        for pid in self.pids():
            os.kill(pid, signal.SIGTERM)
        until(lambda: not self.pids(), "the app to quit")

    def listeners(self):
        """Addresses this process listens on."""
        pid = self.pids()[0]
        out = subprocess.run(["lsof", "-nP", "-a", "-p", str(pid), "-iTCP", "-sTCP:LISTEN", "-Fn"],
                             capture_output=True, text=True).stdout
        return sorted({line[1:] for line in out.splitlines() if line.startswith("n")})


def until(condition, what, timeout=15.0):
    end = time.monotonic() + timeout
    while time.monotonic() < end:
        result = condition()
        if result:
            return result
        time.sleep(0.05)
    raise TimeoutError(f"waited {timeout:.0f} s for {what}")


def listening_socket():
    """Another program on the port. Connections winding down do not count."""
    taken = socket.socket()
    taken.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    taken.bind(("127.0.0.1", PORT))
    taken.listen()
    return taken


def reachable():
    try:
        socket.create_connection(("127.0.0.1", PORT), 1).close()
        return True
    except OSError:
        return False


# --- HTTP and MCP --------------------------------------------------------------

def http_request(method, path, headers=None, body=None, timeout=20):
    """(status, headers, body). `headers` replace the defaults, None drops one."""
    connection = http.client.HTTPConnection("127.0.0.1", PORT, timeout=timeout)
    merged = {"Host": f"127.0.0.1:{PORT}", "Authorization": f"Bearer {TOKENS['claude-code']}"}
    merged.update(headers or {})
    try:
        connection.putrequest(method, path, skip_host=True, skip_accept_encoding=True)
        for name, value in merged.items():
            if value is not None:
                connection.putheader(name, value)
        if body is not None:
            connection.putheader("Content-Length", str(len(body)))
        connection.endheaders(body)
        response = connection.getresponse()
        return response.status, {k.lower(): v for k, v in response.getheaders()}, response.read()
    finally:
        connection.close()


def debug(command, tool="claude-code"):
    status, _, body = http_request("POST", f"/debug/{command}",
                                   {"Authorization": f"Bearer {TOKENS[tool]}"})
    assert status == 200, f"debug {command}: {status} {body}"
    return body


def counters():
    return json.loads(debug("counters"))


class Client:
    """One MCP client, of either protocol era."""

    def __init__(self, tool="claude-code", era=MODERN):
        self.tool, self.era, self.next_id = tool, era, 0

    def open(self, method, params=None, **options):
        """(connection, response). A wait answers only when it has something to say."""
        connection = self.send(method, params, **options)
        return connection, connection.getresponse()

    def send(self, method, params=None, notification=False, request_id=None, timeout=20):
        params = dict(params or {})
        headers = {
            "Host": f"127.0.0.1:{PORT}", "Authorization": f"Bearer {TOKENS[self.tool]}",
            "Content-Type": "application/json", "Accept": "application/json, text/event-stream",
        }
        if method != "initialize":
            headers["MCP-Protocol-Version"] = self.era
        if self.era == MODERN:
            headers["Mcp-Method"] = method
            if "name" in params:
                headers["Mcp-Name"] = params["name"]
            meta = {"io.modelcontextprotocol/protocolVersion": MODERN,
                    "io.modelcontextprotocol/clientCapabilities": {},
                    "io.modelcontextprotocol/clientInfo": {"name": "smoke", "version": "1"}}
            params["_meta"] = {**meta, **params.get("_meta", {})}
        message = {"jsonrpc": "2.0", "method": method, "params": params}
        if not notification:
            self.next_id += 1
            message["id"] = self.next_id if request_id is None else request_id
        connection = http.client.HTTPConnection("127.0.0.1", PORT, timeout=timeout)
        connection.request("POST", "/mcp", json.dumps(message), headers)
        return connection

    def rpc(self, method, params=None, on_message=None, **options):
        """The JSON-RPC response; notifications before it go to on_message."""
        connection, response = self.open(method, params, **options)
        try:
            if "text/event-stream" not in response.getheader("Content-Type", ""):
                body = response.read()
                return json.loads(body) if body else {"status": response.status}
            data = []
            for line in response:
                line = line.decode().rstrip("\r\n")
                if line.startswith("data:"):
                    data.append(line[5:].strip())
                elif not line and data:
                    text, data = "\n".join(data), []
                    if not text:
                        continue
                    message = json.loads(text)
                    if "id" in message and ("result" in message or "error" in message):
                        return message
                    if on_message:
                        on_message(message)
            raise ConnectionError("the stream ended without a response")
        finally:
            connection.close()

    def call(self, tool, arguments=None, **options):
        """(result, is_error) of a tool call."""
        params = {"name": tool, "arguments": arguments or {}}
        if "progress" in options:
            params["_meta"] = {"progressToken": options.pop("progress")}
        response = self.rpc("tools/call", params, **options)
        result = response.get("result")
        assert result is not None, f"{tool}: {response}"
        structured = result.get("structuredContent")
        texts = [part["text"] for part in result["content"] if part["type"] == "text"]
        assert structured == json.loads(texts[0]), "text and structured content differ"
        return structured, result.get("isError", False)

    def ok(self, tool, arguments=None, **options):
        result, is_error = self.call(tool, arguments, **options)
        assert not is_error, f"{tool}: {result}"
        return result

    def error(self, tool, arguments=None, **options):
        result, is_error = self.call(tool, arguments, **options)
        return result["error"] if is_error else {"code": None, "message": f"no error: {result}"}

    def cursor(self):
        return self.ok("get_status")["cursor"]


# --- Checks ----------------------------------------------------------------------

def test_off(app):
    app.launch(enabled=False)
    time.sleep(1.5)
    check("switched off: no listener", app.listeners() == [], app.listeners())
    check("switched off: connection refused", not reachable())


def test_access(app):
    app.launch()
    check("switched on: only on 127.0.0.1", app.listeners() == [f"127.0.0.1:{PORT}"], app.listeners())
    # The machine's other addresses.
    try:
        probe = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        probe.connect(("192.0.2.1", 9))
        other = probe.getsockname()[0]
        probe.close()
        sock = socket.socket()
        sock.settimeout(2)
        refused = sock.connect_ex((other, PORT)) != 0
        sock.close()
        check("not reachable on the network address", refused)
    except OSError:
        print("  --   no network address to try")

    body = json.dumps({"jsonrpc": "2.0", "id": 1, "method": "tools/list"}).encode()
    json_headers = {"Content-Type": "application/json",
                    "Accept": "application/json, text/event-stream"}

    def post(**headers):
        named = {name.replace("_", "-"): value for name, value in headers.items()}
        return http_request("POST", "/mcp", {**json_headers, **named}, body)

    check("with the token: 200", post()[0] == 200, post())
    check("localhost as host: 200", post(Host=f"localhost:{PORT}")[0] == 200)
    for name, value in [("none", None), ("wrong", "Bearer screc_nope"), ("basic", "Basic eDp5"),
                        ("empty", "Bearer "), ("a hash", "Bearer " + hashlib.sha256(
                            TOKENS["codex"].encode()).hexdigest())]:
        check(f"401 for token: {name}", post(Authorization=value)[0] == 401)
    for host in [None, "evil.example", f"evil.example:{PORT}", "127.0.0.1", f"127.0.0.1:{PORT + 1}",
                 f"[::1]:{PORT}"]:
        check(f"421 for host: {host}", post(Host=host)[0] == 421)
    for origin in ["https://evil.example", f"http://127.0.0.1:{PORT}", "null", ""]:
        check(f"403 for origin: {origin!r}", post(Origin=origin)[0] == 403)
    check("host is checked before the token", post(Host="x", Authorization=None)[0] == 421)
    status, headers, _ = http_request("OPTIONS", "/mcp", {
        "Authorization": None, "Origin": "https://evil.example",
        "Access-Control-Request-Method": "POST",
        "Access-Control-Request-Headers": "authorization,content-type"})
    check("preflight refused, no CORS headers",
          status == 403 and not any(name.startswith("access-control") for name in headers),
          (status, headers))
    status, headers, _ = post()
    check("no CORS headers on success either",
          not any(name.startswith("access-control") for name in headers), headers)
    check("404 elsewhere", http_request("GET", "/")[0] == 404)
    check("401 elsewhere without a token", http_request("GET", "/", {"Authorization": None})[0] == 401)
    check("405 for GET /mcp", http_request("GET", "/mcp")[0] == 405)
    check("400 for broken JSON", http_request("POST", "/mcp", json_headers, b"{")[0] == 400)
    check("431 for huge headers", http_request("GET", "/mcp", {"X": "a" * 40000})[0] == 431)
    check("the caller cannot name its tool",
          http_request("POST", "/mcp", {**json_headers, "X-Screc-Tool": "nobody"}, body)[0] == 200)

    # A client that never finishes its request.
    slow = socket.create_connection(("127.0.0.1", PORT))
    slow.settimeout(15)
    slow.sendall(b"POST /mcp HTTP/1.1\r\n")
    started = time.monotonic()
    ended = slow.recv(100) == b""
    waited = time.monotonic() - started
    slow.close()
    check("a request that does not arrive is dropped after 10 s", ended and 8 < waited < 13, waited)

    idle = [socket.create_connection(("127.0.0.1", PORT)) for _ in range(64)]
    time.sleep(0.3)
    extra = socket.create_connection(("127.0.0.1", PORT))
    extra.settimeout(3)
    try:
        dropped = extra.recv(10) == b""
    except ConnectionError:
        dropped = True
    except TimeoutError:
        dropped = False
    check("the 65th connection is dropped", dropped)
    extra.close()
    for sock in idle:
        sock.close()
    until(lambda: get_status_works(), "connections to be free again", 5)
    check("and there is room again afterwards", True)


def get_status_works():
    try:
        return Client().ok("get_status") is not None
    except (OSError, http.client.HTTPException):
        return False


def test_protocol(app):
    app.launch()
    legacy = Client("codex", LEGACY)
    response = legacy.rpc("initialize", {"protocolVersion": LEGACY, "capabilities": {},
                                         "clientInfo": {"name": "smoke", "version": "1"}})
    result = response.get("result", {})
    check("handshake era: initialize", result.get("protocolVersion") == LEGACY, response)
    check("instructions stand alone in 512 characters", 0 < len(result.get("instructions", "")) <= 512)
    check("no list-changed promise", not result.get("capabilities", {}).get("tools", {}).get("listChanged"))
    connection, reply = legacy.open("notifications/initialized", notification=True)
    check("handshake era: initialized", reply.status == 202, reply.status)
    connection.close()
    old = legacy.rpc("tools/list").get("result", {}).get("tools", [])
    modern = Client()
    response = modern.rpc("server/discover")
    check("current era: server/discover", MODERN in json.dumps(response.get("result", {})), response)
    new = modern.rpc("tools/list").get("result", {}).get("tools", [])
    names = [tool["name"] for tool in new]
    check("both eras list the same tools", [t["name"] for t in old] == names and names, names)
    order = ["get_status", "list_targets", "start_recording", "control_recording",
             "change_settings", "list_recordings", "wait_for_event", "get_frame",
             "open_live_stream", "show_card"]
    check("in the documented order", names == [n for n in order if n in names], names)
    read_only = {"get_status", "list_targets", "list_recordings", "wait_for_event", "get_frame",
                 "open_live_stream"}
    check("annotations", all(
        tool["annotations"].get("openWorldHint") is False
        and bool(tool["annotations"].get("readOnlyHint")) == (tool["name"] in read_only)
        and (tool["annotations"].get("destructiveHint") is False)
        == (tool["name"] in {"start_recording", "change_settings", "show_card"})
        for tool in new), [t["annotations"] for t in new])
    check("schemas are closed", all(t["inputSchema"].get("additionalProperties") is False for t in new))
    for client in (legacy, modern):
        status = client.ok("get_status")
        check(f"get_status ({client.era})", status["status"]["state"] == "idle"
              and "Small MP4" in status["presets"] and "-" in status["cursor"], status)
        check(f"settings have every field ({client.era})", set(status["status"]["settings"]) == {
            "preset", "format", "max_width", "max_height", "fps", "video_kbps", "ring_buffer_s"},
            status["status"]["settings"])
        error = client.error("get_status", {"bogus": 1})
        check(f"unknown arguments ({client.era})", error["code"] == "invalid_arguments"
              and "bogus" in error["message"], error)
        check(f"unknown tools ({client.era})", "error" in client.rpc(
            "tools/call", {"name": "delete_everything", "arguments": {}}))


def test_switching(app):
    app.launch()
    for pause in (0, 0.5):
        # Right after traffic, so that connections are still winding down.
        for _ in range(5):
            Client().ok("get_status")
        before = Client().cursor()
        debug(f"off-and-on?s={pause}")
        if pause:
            until(lambda: app.listeners() == [], "the port to be free", 3)
            check("switching off frees the port", not reachable())
            listening_socket().close()
        else:
            time.sleep(0.3)
        until(get_status_works, "the port to be back", 5)
        check(f"off and on again after {pause} s", Client().cursor() != before)
    check("one listener", app.listeners() == [f"127.0.0.1:{PORT}"], app.listeners())
    debug("revoke?tool=codex")
    status = http_request("POST", "/mcp", {"Authorization": f"Bearer {TOKENS['codex']}"}, b"{}")[0]
    check("a revoked tool gets 401", status == 401, status)
    check("the other one does not notice", get_status_works())

    app.quit()
    with listening_socket():
        started = time.strftime("%Y-%m-%d %H:%M:%S")
        app.launch(waits=False)
        pid = app.pids()[0]
        time.sleep(2)
        log = subprocess.run(["log", "show", "--start", started, "--style", "compact", "--predicate",
                              f'processID == {pid} AND subsystem == "app.screc" AND category == "agent"'],
                             capture_output=True, text=True).stdout
        check("a taken port is reported", "portInUse" in log, log[-300:])
        check("and the app has not taken another one", app.listeners() == [], app.listeners())


def test_downloads(app):
    app.launch()
    claude, codex = Client("claude-code"), Client("codex", LEGACY)
    claude.ok("change_settings", {"preset": "Small MP4", "ring_buffer_s": 0})
    cursor = claude.cursor()
    recording = claude.ok("start_recording", {"mode": "display"})["recording_id"]
    time.sleep(3)
    claude.ok("control_recording", {"action": "stop", "recording_id": recording})
    finished, _ = wait_for(claude, cursor, "recording.finished")
    file = finished["file"]
    with open(file["path"], "rb") as handle:
        original = handle.read()
    base = f"http://127.0.0.1:{PORT}"
    url = file["download_url"]
    check("the event has an address", url.startswith(base + "/files/"), url)
    path = url[len(base):]
    ticket = path.split("/")[2]

    def get(path, method="GET", **headers):
        """Like curl: without a token."""
        return http_request(method, path, {"Authorization": None, **headers})

    status, headers, body = get(path)
    check("identical checksum", status == 200
          and hashlib.sha256(body).digest() == hashlib.sha256(original).digest(), (status, len(body)))
    check("type and length", headers["content-type"] == "video/mp4"
          and int(headers["content-length"]) == len(original) == file["bytes"], headers)
    curl = subprocess.run(["curl", "-sSf", url], capture_output=True)
    check("curl", curl.returncode == 0 and curl.stdout == original, curl.stderr)
    probed = subprocess.run(["ffprobe", "-v", "error", "-show_entries", "format=duration", "-of",
                             "csv=p=0", url], capture_output=True, text=True)
    check("ffprobe <url>", probed.returncode == 0 and not probed.stderr
          and abs(float(probed.stdout) - file["duration_s"]) < 0.1, (probed.stdout, probed.stderr))
    status, headers, body = get(path, "HEAD")
    check("HEAD", status == 200 and body == b"" and int(headers["content-length"]) == len(original))
    size = len(original)
    for header, first, last in (("bytes=0-0", 0, 1), ("bytes=100-299", 100, 300),
                                (f"bytes={size - 10}-", size - 10, size), ("bytes=-7", size - 7, size),
                                (f"bytes=5-{size * 2}", 5, size)):
        status, headers, body = get(path, Range=header)
        check(f"range {header}", status == 206 and body == original[first:last]
              and headers["content-range"] == f"bytes {first}-{last - 1}/{size}", (status, headers))
    status, headers, _ = get(path, Range=f"bytes={size}-")
    check("a range behind the end: 416", status == 416 and headers["content-range"] == f"bytes */{size}")
    check("several ranges: the whole file", get(path, Range="bytes=0-1,4-5")[::2] == (200, original))

    for name in ("", "/", "/other.mp4", "/../../../../etc/passwd", "/%2e%2e%2f%2e%2e%2fetc%2fpasswd",
                 "/a/b/c", "/x?path=/etc/passwd", "/%00"):
        status, _, body = get(f"/files/{ticket}{name}")
        check(f"the name changes nothing: {name!r}", status == 200 and body == original, status)
    for bad in ("/files/", "/files//x.mp4", "/files/invented/x.mp4", f"/files/{ticket}x/x.mp4",
                f"/files/{ticket[:-1]}/x.mp4", f"/files/../files/{ticket}/x.mp4", "/files/%2e%2e/x"):
        check(f"404: {bad.replace(ticket, 'T')}", get(bad)[0] == 404)
    check("a ticket opens nothing else", get("/mcp", "POST")[0] == 401)
    check("405 for POST", get(path, "POST")[0] == 405)
    check("421 with another host", get(path, Host="evil.example")[0] == 421)
    check("403 for web pages", get(path, Origin="https://evil.example")[0] == 403)

    def address(client):
        files = client.ok("list_recordings", {"file_id": file["file_id"]})["files"]
        return files[0]["download_url"][len(base):]

    mine, theirs = address(claude), address(codex)
    check("every tool gets its own address", len({path, mine, theirs}) == 3)
    debug("revoke?tool=codex")
    check("revoked: 404", get(theirs)[0] == 404)
    check("the other tool's still works", get(mine)[0] == 200)
    debug("expire-tickets")
    check("expired: 404", get(mine)[0] == 404)
    fresh = address(claude)
    check("asking again gives a new one", get(fresh)[0] == 200)
    os.rename(file["path"], file["path"] + ".moved")
    check("a file that is gone: 404", get(fresh)[0] == 404)
    os.rename(file["path"] + ".moved", file["path"])
    debug("off-and-on")
    time.sleep(1)
    until(get_status_works, "the port to be back", 5)
    check("switching off voids all tickets", get(fresh)[0] == 404)


def frontmost():
    """Asked from outside the app; needs no permission."""
    front = subprocess.run(["lsappinfo", "front"], capture_output=True, text=True).stdout.strip()
    return subprocess.run(["lsappinfo", "info", "-only", "name", front], capture_output=True,
                          text=True).stdout.strip()


def test_cards(app):
    app.launch()
    claude, codex = Client("claude-code"), Client("codex", LEGACY)

    def panel():
        return json.loads(debug("panel"))

    def answer(card, **values):
        query = "&".join(f"{k}={urllib.parse.quote(v)}" for k, v in values.items())
        debug(f"answer-card?card_id={card}&{query}")

    try:
        front = frontmost()
        check("no window without cards", not panel()["is_on_screen"])
        cursor = claude.cursor()
        card = claude.ok("show_card", {"state": "working", "title": "Trimming the recording"})["card_id"]
        time.sleep(0.6)
        shown = panel()
        check("a card has a window", shown["is_on_screen"] and shown["cards"] == [card], shown)
        check("at the status bar level", shown["level"] == shown["status_bar_level"] == 25, shown)
        check("top right", shown["gap_right"] == shown["gap_top"] == 0 and 60 < shown["height"] < 200, shown)
        check("it does not take the keyboard", not shown["is_key"] and not shown["app_is_active"], shown)
        # Behind a locked screen no app can come to the front, whatever it does.
        is_locked = not front or "loginwindow" in front
        if is_locked:
            print("  --   NOT VERIFIED, the screen is locked: the frontmost app stays the same")
        else:
            check("the frontmost app is unchanged", frontmost() == front, (front, frontmost()))

        claude.ok("show_card", {"card_id": card, "state": "question", "title": "Upload it?",
                                "buttons": ["Upload", "Keep"], "text_field": {"placeholder": "Or…"}})
        time.sleep(0.4)
        taller = panel()
        check("a question is taller and still not key", taller["height"] > shown["height"]
              and not taller["is_key"], taller)
        waits = [in_background(c.ok, "wait_for_event", {"cursor": cursor, "timeout_s": 3}, timeout=20)
                 for c in (claude, codex)]
        time.sleep(0.5)
        answer(card, button="Upload", text="as draft")
        mine, theirs = (wait.result() for wait in waits)
        event = mine["events"][0]
        check("the answer arrives", event["type"] == "panel.reply" and event["card_id"] == card
              and event["button"] == "Upload" and event["text"] == "as draft" and event["by"] == "user",
              event)
        check("only at the tool that asked", theirs["events"] == [] and theirs["timed_out"], theirs)
        check("an answered question is gone", not panel()["is_on_screen"])
        check("answering twice does nothing", len(claude.ok("wait_for_event", {
            "cursor": mine["cursor"], "timeout_s": 0})["events"]) == 0)

        done = claude.ok("show_card", {"card_id": card, "state": "done", "title": "Uploaded"})["card_id"]
        check("the same card goes on", done == card and panel()["cards"] == [card])
        answer(card, text="Thanks, now a GIF")
        reply, cursor = wait_for(claude, mine["cursor"], "panel.reply")
        check("a reply to a finished card", reply["text"] == "Thanks, now a GIF" and "button" not in reply, reply)
        card = claude.ok("show_card", {"state": "error", "title": "ffmpeg failed", "text": "Exit 1"})["card_id"]
        debug(f"answer-card?card_id={card}&dismiss=1")
        gone, cursor = wait_for(claude, cursor, "panel.dismissed")
        check("dismissing is an event", gone["card_id"] == card, gone)
        card = claude.ok("show_card", {"state": "done", "title": "Short"})["card_id"]
        time.sleep(10)
        still = panel()["cards"]
        time.sleep(3.5)
        check("a finished card leaves after 12 s", still == [card] and panel()["cards"] == [], still)

        # Limits and disconnecting.
        for number in range(5):
            claude.ok("show_card", {"state": "working", "title": f"Job {number}"})
        check("the sixth: too_many_cards", claude.error("show_card", {
            "state": "working", "title": "One more"})["code"] == "too_many_cards")
        theirs = codex.ok("show_card", {"state": "question", "title": "Codex asks", "buttons": ["OK"]})["card_id"]
        shown = panel()
        check("three are visible, the question first", len(shown["cards"]) == 3
              and shown["cards"][0] == theirs and shown["more"] == 3, shown)
        check("a foreign card is unknown", claude.error("show_card", {
            "card_id": theirs, "state": "closed"})["code"] == "invalid_arguments")
        debug("revoke?tool=codex")
        shown = panel()
        check("disconnecting removes the tool's cards", theirs not in shown["cards"] and shown["more"] == 2, shown)

        # Recordings.
        debug("exclusion?is=unknown")
        check("hidden while nobody knows whether they would be recorded", not panel()["is_on_screen"])
        debug("exclusion?is=no")
        check("hidden if they would be", not panel()["is_on_screen"])
        check("and new ones are refused", claude.error("show_card", {
            "state": "done", "title": "x"})["code"] == "unavailable")
        debug("exclusion")
        check("back afterwards", until(lambda: panel()["is_on_screen"], "the panel", 2))
        started = claude.ok("start_recording", {"mode": "display"})["recording_id"]
        check("shown during a recording that leaves screc out",
              until(lambda: panel()["is_on_screen"], "the panel", 2))
        claude.ok("control_recording", {"action": "stop", "recording_id": started})
        wait_for(claude, cursor, "recording.finished")
        if not is_locked:
            check("the frontmost app is still the same", frontmost() == front, (front, frontmost()))
        debug("off-and-on")
        time.sleep(1)
        until(get_status_works, "the port to be back", 5)
        check("switching off removes all cards", not panel()["is_on_screen"] and panel()["cards"] == [])
    finally:
        if app.pids():
            debug("off-and-on")


def test_setup(app):
    """The generated commands, run by the real `claude` and `codex` with
    configuration folders of their own."""
    app.launch()
    folder = tempfile.mkdtemp(prefix="screc-setup-")
    home, claude_dir, codex_dir = (os.path.join(folder, name) for name in ("home", "claude", "codex"))
    os.mkdir(home)
    # Nothing of the caller's environment that could lead to the real ones.
    environment = {"PATH": os.environ["PATH"], "HOME": home, "CLAUDE_CONFIG_DIR": claude_dir,
                   "CODEX_HOME": codex_dir, "TMPDIR": folder, "TERM": "dumb", "DISABLE_AUTOUPDATER": "1",
                   "CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC": "1"}

    def run(script, shell="/bin/zsh"):
        return subprocess.run([shell, "-c", script], env=environment, cwd=folder, capture_output=True,
                              text=True, timeout=60)

    def read(*path):
        with open(os.path.join(*path)) as file:
            return file.read()

    def token(text):
        return text.split("Bearer ")[1].split('"')[0]

    def setup(tool):
        text = debug(f"setup?tool={tool}").decode()
        TOKENS[tool] = token(text)  # the one before has stopped working
        return text

    def works(text):
        status = http_request("POST", "/mcp", {"Authorization": f"Bearer {token(text)}"}, b"{}")[0]
        return status != 401

    try:
        skill = debug("setup?tool=codex&skill=1").decode()
        check("the skill is in the app", skill.startswith("---\nname: screc\n"), skill[:80])

        # Entries of the user's that have to survive.
        os.mkdir(claude_dir)
        os.mkdir(codex_dir)
        run("claude mcp add-json --scope user other '{\"type\":\"http\",\"url\":\"http://127.0.0.1:9/\"}'")
        with open(os.path.join(codex_dir, "config.toml"), "w") as file:
            file.write('model = "kept"\n\n[mcp_servers.other]\ncommand = "true"')
        os.chmod(os.path.join(codex_dir, "config.toml"), 0o644)

        for tool, skill_path in (("claude-code", (claude_dir, "skills/screc/SKILL.md")),
                                 ("codex", (home, ".agents/skills/screc/SKILL.md"))):
            if not shutil.which(tool.split("-")[0]):
                print(f"  --   {tool} is not installed")
                continue
            first = setup(tool)
            for shell in ("/bin/zsh", "/bin/bash"):
                done = run(first, shell)
                check(f"{tool}: the setup runs in {shell}", done.returncode == 0, done.stderr or done.stdout)
            check(f"{tool}: the skill is installed", read(*skill_path).strip() == skill.strip())
            check(f"{tool}: its token works", works(first))
            second = setup(tool)
            check(f"{tool}: a new setup ends the old token", works(second) and not works(first))
            done = run(second)
            check(f"{tool}: running it replaces the entry", done.returncode == 0, done.stderr or done.stdout)
            if tool == "claude-code":
                servers = json.loads(read(claude_dir, ".claude.json"))["mcpServers"]
                check("claude: one entry, the other is untouched", set(servers) == {"other", "screc"}
                      and servers["screc"]["headers"]["Authorization"] == "Bearer " + token(second)
                      and servers["screc"]["timeout"] == 3600000, list(servers))
                # A health check: connects for real, without a model.
                listed = run("claude mcp get screc")
                check("claude connects", "Connected" in listed.stdout, listed.stdout.replace(token(second), "…"))
            else:
                config = tomllib.loads(read(codex_dir, "config.toml"))
                check("codex: one entry, the rest is untouched", config["model"] == "kept"
                      and set(config["mcp_servers"]) == {"other", "screc"}
                      and config["mcp_servers"]["screc"]["tool_timeout_sec"] == 3600
                      and token(second) in config["mcp_servers"]["screc"]["http_headers"]["Authorization"],
                      list(config["mcp_servers"]))
                mode = os.stat(os.path.join(codex_dir, "config.toml")).st_mode & 0o777
                check("codex: only the user can read the token", mode == 0o600, oct(mode))
                listed = run("codex mcp get screc")
                check("codex lists it", listed.returncode == 0 and f":{PORT}/mcp" in listed.stdout, listed.stderr)
            done = run(debug(f"setup?tool={tool}&remove=1").decode())
            check(f"{tool}: the removal runs", done.returncode == 0, done.stderr)
            check(f"{tool}: no skill left", not os.path.exists(os.path.dirname(os.path.join(*skill_path))))
        servers = json.loads(read(claude_dir, ".claude.json"))["mcpServers"]
        check("claude: only screc's entry is gone", set(servers) == {"other"}, list(servers))
        config = tomllib.loads(read(codex_dir, "config.toml"))
        check("codex: only screc's entry is gone", config == {
            "model": "kept", "mcp_servers": {"other": {"command": "true"}}}, config)

        # No folders and files at all yet.
        shutil.rmtree(codex_dir)
        done = run(setup("codex"))
        check("codex: works without a configuration", done.returncode == 0
              and "screc" in tomllib.loads(read(codex_dir, "config.toml"))["mcp_servers"], done.stderr)
        debug("revoke?tool=codex")
        check("the other tool is still connected", get_status_works())
    finally:
        shutil.rmtree(folder, ignore_errors=True)


def in_background(function, *arguments, **options):
    return POOL.submit(function, *arguments, **options)


def wait_for(client, cursor, kind, timeout=30, **arguments):
    """Loops over wait_for_event like an agent; (event, new cursor)."""
    end = time.monotonic() + timeout
    while time.monotonic() < end:
        result = client.ok("wait_for_event", {"cursor": cursor, "timeout_s": 5, **arguments},
                           timeout=timeout)
        cursor = result["cursor"]
        for event in result["events"]:
            if event["type"] == kind:
                return event, cursor
    raise TimeoutError(f"no {kind}")


def test_reading(app):
    app.launch()
    client = Client()
    targets = client.ok("list_targets")
    check("one main display", [d["main"] for d in targets["displays"]].count(True) == 1, targets["displays"])
    check("displays have every field", all(
        set(d) == {"display_id", "name", "width", "height", "main"} for d in targets["displays"]))
    check("windows have every field", all(
        set(w) == {"window_id", "app", "title", "width", "height"} for w in targets["windows"]))
    check("screc's own windows are not offered", all(w["app"] != "screc" for w in targets["windows"]
          if not other_screc_running(app)))
    # Whatever an earlier run has left.
    client.ok("change_settings", {"preset": "small mp4", "ring_buffer_s": 0})
    before = {f["file_id"] for f in client.ok("list_recordings", {"limit": 50})["files"]}
    cursor = client.cursor()
    debug("user-record")
    started, cursor = wait_for(client, cursor, "recording.started")
    check("a recording started by the user", started["by"] == "user" and started["mode"] == "display"
          and started["recording_id"], started)
    time.sleep(4)
    status = client.ok("get_status")["status"]
    recording = status.get("recording", {})
    check("status while recording", status["state"] == "recording"
          and recording.get("started_by") == "user" and recording.get("duration_s", 0) >= 2
          and recording.get("bytes", 0) > 0 and recording.get("width", 0) > 0
          and "paused_by" not in recording and "ring_buffer" not in status, status)
    debug("user-pause")
    paused, cursor = wait_for(client, cursor, "recording.paused")
    check("paused by the user", paused["reason"] == "user", paused)
    status = client.ok("get_status")["status"]
    check("status while paused", status["state"] == "paused"
          and status["recording"]["paused_by"] == "user", status)
    debug("user-pause")
    resumed, cursor = wait_for(client, cursor, "recording.resumed")
    check("resumed by the user", resumed["reason"] == "user", resumed)
    debug("user-save")
    saved, cursor = wait_for(client, cursor, "clip.saved")
    time.sleep(1)
    debug("user-stop")
    finished, cursor = wait_for(client, cursor, "recording.finished")
    check("finished with a file", finished["outcome"] == "saved" and finished["file"]["bytes"] > 0, finished)
    files = [f for f in client.ok("list_recordings", {"limit": 50})["files"] if f["file_id"] not in before]
    check("both files are listed, newest first",
          [f["file_id"] for f in files] == [finished["file"]["file_id"], saved["file"]["file_id"]], files)
    check("files have every field", all(set(f) == {
        "file_id", "recording_id", "name", "path", "download_url", "format", "bytes", "duration_s", "width", "height",
        "created_at", "recovered"} for f in files), files)
    check("list by file_id", [f["file_id"] for f in client.ok(
        "list_recordings", {"file_id": files[1]["file_id"]})["files"]] == [files[1]["file_id"]])
    check("list by recording_id", len(client.ok(
        "list_recordings", {"recording_id": started["recording_id"]})["files"]) == 2)
    check("limit", len(client.ok("list_recordings", {"limit": 1})["files"]) == 1)
    check("an unknown file_id lists nothing", client.ok("list_recordings", {"file_id": "x"})["files"] == [])


def other_screc_running(app):
    listing = subprocess.run(["ps", "-axo", "comm="], capture_output=True, text=True).stdout
    return any(line.endswith("/screc") and line != app.executable for line in listing.splitlines())


def test_waiting(app):
    app.launch()
    claude, codex = Client("claude-code", MODERN), Client("codex", LEGACY)
    claude.ok("change_settings", {"preset": "small mp4", "ring_buffer_s": 0})

    # Both with the same JSON-RPC ID, as two clients that count from 1 have.
    waits = [in_background(c.ok, "wait_for_event", {"timeout_s": 20}, request_id=77, timeout=30)
             for c in (claude, codex)]
    until(lambda: counters()["waits"] == 2, "two waits")
    latencies = []
    for _ in range(20):
        started = time.monotonic()
        claude.ok("get_status")
        latencies.append(time.monotonic() - started)
    check("open waits do not hold up other calls", max(latencies) < 0.5, max(latencies))
    sent = time.monotonic()
    debug("user-record")
    results = [wait.result() for wait in waits]
    elapsed = time.monotonic() - sent
    check("an event ends a wait within 1 s", elapsed < 1, elapsed)
    check("both tools get it", all([e["type"] for e in r["events"]] == ["recording.started"]
                                   for r in results), results)
    check("with the status", all(r["status"]["state"] == "recording" and not r["timed_out"]
                                 and not r["truncated"] for r in results), results)

    # Events between two waits, with other calls in between.
    cursor = results[0]["cursor"]
    debug("user-pause")
    claude.ok("get_status")
    claude.ok("list_recordings")
    debug("user-pause")
    claude.ok("list_targets")
    missed = claude.ok("wait_for_event", {"cursor": cursor, "timeout_s": 5})
    check("nothing is lost between two waits",
          [e["type"] for e in missed["events"]] == ["recording.paused", "recording.resumed"], missed)
    again = claude.ok("wait_for_event", {"cursor": cursor, "timeout_s": 5})
    check("the same cursor gives the same events",
          [e["id"] for e in again["events"]] == [e["id"] for e in missed["events"]])
    filtered = claude.ok("wait_for_event", {"cursor": cursor, "types": ["recording.resumed"]})
    check("types filter, the cursor passes the rest",
          [e["type"] for e in filtered["events"]] == ["recording.resumed"]
          and filtered["cursor"] == missed["cursor"], filtered)
    idle = claude.ok("wait_for_event", {"cursor": missed["cursor"], "timeout_s": 0})
    check("no event: timed_out", idle["timed_out"] and idle["events"] == []
          and idle["cursor"] == missed["cursor"], idle)

    # A client that hangs up.
    connection = claude.send("tools/call", {"name": "wait_for_event", "arguments": {}})
    until(lambda: counters()["waits"] == 1, "the wait")
    connection.close()
    started = time.monotonic()
    until(lambda: counters()["waits"] == 0, "the waiter to be freed", 5)
    check("hanging up frees the waiter", time.monotonic() - started < 2)

    connection, response = claude.open("tools/call", {
        "name": "wait_for_event", "arguments": {}, "_meta": {"progressToken": "p0"}}, timeout=30)
    response.readline()
    check("a wait with progress answers as a stream",
          response.getheader("Content-Type", "").startswith("text/event-stream"))
    response.close()
    connection.close()
    until(lambda: counters()["waits"] == 0, "the waiter to be freed", 5)
    check("hanging up in the middle of the stream frees it too", True)

    # Revoking.
    wait = codex.send("tools/call", {"name": "wait_for_event", "arguments": {}}, timeout=30)
    until(lambda: counters()["waits"] == 1, "the wait")
    debug("revoke?tool=codex")
    check("disconnecting ends the wait, without an answer", in_flight(wait) is None)
    check("and frees the waiter", counters()["waits"] == 0)

    # 90 s, while recording.
    ticks = []
    begun = time.monotonic()
    result = claude.ok("wait_for_event", {"cursor": idle["cursor"], "timeout_s": 90}, progress="p1",
                       on_message=lambda m: ticks.append((time.monotonic() - begun, m)), timeout=120)
    progress = [m["params"] for _, m in ticks if m.get("method") == "notifications/progress"]
    check("a 90 s wait reports progress at least 4 times", len(progress) >= 4
          and all(p["progressToken"] == "p1" for p in progress), ticks)
    values = [p["progress"] for p in progress]
    check("and it increases", values == sorted(set(values)), values)
    check("and ends on time", result["timed_out"] and 89 < time.monotonic() - begun < 93)
    recording = result["status"]["recording"]
    check("the recording went on meanwhile", recording["duration_s"] > 85, recording)

    debug("user-stop")
    finished, cursor = wait_for(claude, cursor, "recording.finished")
    check("and was saved", finished["outcome"] == "saved" and finished["file"]["duration_s"] > 85, finished)

    app.quit()
    app.launch()
    after = claude.ok("wait_for_event", {"cursor": cursor, "timeout_s": 20})
    check("a cursor from before a restart: truncated", after["truncated"] and not after["timed_out"]
          and after["status"]["state"] == "idle" and after["cursor"] != cursor, after)


def test_control(app):
    app.launch()
    claude, codex = Client("claude-code", MODERN), Client("codex", LEGACY)
    # Kept by the test build between launches.
    settings = claude.ok("change_settings", {"preset": "small mp4", "ring_buffer_s": 0})
    check("a preset by name", settings["settings"]["preset"] == "Small MP4"
          and settings["applies_to"] == "next_recording", settings)

    cursor = claude.cursor()
    started = claude.ok("start_recording", {"mode": "display", "request_id": "r1"})
    recording = started["recording_id"]
    check("start", started["outcome"] == "recording" and recording, started)
    event, cursor = wait_for(claude, cursor, "recording.started")
    check("the event names it and who started it", event["recording_id"] == recording
          and event["by"] == "claude-code", event)
    again = claude.ok("start_recording", {"mode": "display", "request_id": "r1"})
    check("the same request_id: the same answer", again == started, again)
    error = codex.error("start_recording", {"mode": "display", "request_id": "r1"})
    check("the same request_id from the other tool is its own", error["code"] == "busy"
          and error["status"]["state"] == "recording", error)

    def act(action, client=claude, **more):
        return client.ok("control_recording", {"action": action, "recording_id": recording, **more})

    time.sleep(2)
    result = act("pause", codex)
    check("pause, by the other tool", result["outcome"] == "done"
          and result["status"]["state"] == "paused"
          and result["status"]["recording"]["paused_by"] == "agent", result)
    check("pause again: already", act("pause")["outcome"] == "already")
    event, cursor = wait_for(claude, cursor, "recording.paused")
    check("reason: agent", event["reason"] == "agent" and event["by"] == "codex", event)
    result = act("resume")
    check("resume", result["outcome"] == "done" and result["status"]["state"] == "recording", result)
    check("resume again: already", act("resume")["outcome"] == "already")
    debug("user-pause")
    check("agents can lift the user's pause", act("resume")["outcome"] == "done")

    # Settings during a recording.
    before = claude.ok("get_status")["status"]
    changed = claude.ok("change_settings", {"format": "hevc", "max_width": 1280, "max_height": 720,
                                            "fps": 24, "video_kbps": 900, "ring_buffer_s": 60})
    history = json.loads(debug("history"))
    check("changed settings are in the history", history[0] == changed["settings"]
          and history[0]["format"] == "hevc", history)
    after = claude.ok("get_status")["status"]
    check("status shows them as the settings", after["settings"] == changed["settings"])
    check("the running recording keeps its own", after["state"] == "recording"
          and after["recording"]["fps"] == before["recording"]["fps"] == 30
          and after["recording"]["width"] == before["recording"]["width"]
          and "ring_buffer" not in after, after)

    time.sleep(2)
    first = act("save_clip", request_id="s1")
    second = act("save_clip", request_id="s1")
    check("save", first["outcome"] == second["outcome"] == "saving", first)
    clip, cursor = wait_for(claude, cursor, "clip.saved")
    time.sleep(2)
    result = act("stop")
    check("stop", result["outcome"] == "done", result)
    finished, cursor = wait_for(claude, cursor, "recording.finished")
    check("finished by", finished["by"] == "claude-code" and finished["outcome"] == "saved", finished)
    files = claude.ok("list_recordings", {"recording_id": recording})["files"]
    check("a repeated save made one clip", len(files) == 2, files)
    for file, name in ((clip["file"], "the clip"), (finished["file"], "the file")):
        probe(file, name, "h264")
    check("stop again: already", act("stop")["outcome"] == "already")
    check("pause afterwards: not_recording", claude.error("control_recording", {
        "action": "pause", "recording_id": recording})["code"] == "not_recording")
    check("a made-up ID: unknown_recording", claude.error("control_recording", {
        "action": "stop", "recording_id": "nope"})["code"] == "unknown_recording")
    check("the finished recording's request_id still answers",
          claude.ok("start_recording", {"mode": "display", "request_id": "r1"}) == started
          and claude.ok("get_status")["status"]["state"] == "idle")

    # The next one uses the new settings, and a stale stop leaves it alone.
    old, started = recording, claude.ok("start_recording", {"mode": "last"})
    recording = started["recording_id"]
    check("`last` starts directly", started["outcome"] == "recording" and recording != old, started)
    time.sleep(3)
    stale = claude.ok("control_recording", {"action": "stop", "recording_id": old})
    check("a stale stop changes nothing", stale["outcome"] == "already"
          and stale["status"]["state"] == "recording"
          and stale["status"]["recording"]["recording_id"] == recording, stale)
    check("the next recording has the new settings", stale["status"]["recording"]["fps"] == 24
          and stale["status"]["ring_buffer"]["capacity_s"] == 60, stale)
    act("stop")
    finished, cursor = wait_for(claude, cursor, "recording.finished")
    probe(finished["file"], "with them", "hevc")
    check("format in the file entry", finished["file"]["format"] == "hevc", finished)

    # A short one, stopped by an agent, is kept.
    claude.ok("change_settings", {"preset": "Small MP4", "ring_buffer_s": 0})
    recording = claude.ok("start_recording", {"mode": "display"})["recording_id"]
    time.sleep(1)
    act("stop")
    finished, cursor = wait_for(claude, cursor, "recording.finished")
    check("an agent's one-second recording is kept", finished["outcome"] == "saved", finished)

    for round_ in range(3):
        both = [in_background(client.call, "start_recording", {"mode": "display"})
                for client in (claude, codex)]
        results = [future.result()[0] for future in both]
        outcomes = sorted(r.get("outcome") or r["error"]["code"] for r in results)
        check(f"two at once: one recording, one busy ({round_ + 1})",
              outcomes == ["busy", "recording"], results)
        states = [r["error"]["status"]["state"] for r in results if "error" in r]
        check("the busy one is not told `idle`", "idle" not in states, states)
        recording = next(r["recording_id"] for r in results if "recording_id" in r)
        act("stop")
        _, cursor = wait_for(claude, cursor, "recording.finished")

    cursor = claude.cursor()
    both = [in_background(claude.ok, "start_recording", {"mode": "display", "request_id": "r2"})
            for _ in range(4)]
    results = [future.result() for future in both]
    check("four copies of one request: one recording", all(r == results[0] for r in results), results)
    recording = results[0]["recording_id"]
    act("stop")
    wait_for(claude, cursor, "recording.finished")
    events = claude.ok("wait_for_event", {"cursor": cursor, "timeout_s": 1})["events"]
    check("and one started event", [e["type"] for e in events].count("recording.started") == 1, events)


def probe(file, name, codec):
    output = subprocess.run(["ffprobe", "-v", "error", "-select_streams", "v", "-show_entries",
                             "stream=codec_name,width,height:format=duration", "-of", "json",
                             file["path"]], capture_output=True, text=True)
    found = json.loads(output.stdout or "{}")
    stream = (found.get("streams") or [{}])[0]
    check(f"ffprobe: {name}", output.returncode == 0 and not output.stderr
          and stream.get("codec_name") == codec
          and (stream.get("width"), stream.get("height")) == (file["width"], file["height"])
          and abs(float(found["format"]["duration"]) - file["duration_s"]) < 0.1,
          (output.stderr, found, file))


def test_targets(app):
    app.launch()
    client = Client()
    client.ok("change_settings", {"preset": "Small MP4", "ring_buffer_s": 0})
    display = next(d for d in client.ok("list_targets")["displays"] if d["main"])

    def refused(name, code, **arguments):
        error = client.error("start_recording", arguments)
        check(name, error["code"] == code, error)

    refused("an unknown display", "target_not_found", mode="display", display_id=4000000000)
    refused("an unknown window", "target_not_found", mode="window", window_id=4000000000)
    refused("a region outside the display", "invalid_arguments", mode="region",
            region={"x": display["width"] - 50, "y": 0, "width": 100, "height": 100})
    refused("a region that is too small", "invalid_arguments", mode="region",
            region={"x": 0, "y": 0, "width": 4, "height": 100})
    refused("a target that does not fit the mode", "invalid_arguments", mode="display", window_id=1)
    refused("no mode", "invalid_arguments")
    for name, arguments in (("nothing", {}), ("an unknown preset", {"preset": "x"}),
                            ("fps out of range", {"fps": 61}), ("a short ring", {"ring_buffer_s": 5}),
                            ("an unknown field", {"microphone": True})):
        error = client.error("change_settings", arguments)
        check(f"settings: {name}", error["code"] == "invalid_arguments", error)
    check("refused calls changed nothing", client.ok("get_status")["status"]["state"] == "idle"
          and client.ok("get_status")["status"]["settings"]["preset"] == "Small MP4")

    def run(name, mode, **arguments):
        cursor = client.cursor()
        started = client.ok("start_recording", {**arguments, "mode": mode})
        check(f"{name} starts directly", started["outcome"] == "recording", started)
        time.sleep(1)
        client.ok("control_recording", {"action": "stop", "recording_id": started["recording_id"]})
        wait_for(client, cursor, "recording.finished")

    run("a region", "region", region={"x": 100, "y": 100, "width": 400, "height": 300},
        display_id=display["display_id"])
    remembered = client.ok("list_targets")["remembered"].get("region")
    check("and is remembered", remembered and remembered["width"] == 400, remembered)
    run("the last target", "last")
    windows = client.ok("list_targets")["windows"]
    if windows:
        run("a window", "window", window_id=windows[0]["window_id"])
    else:
        print("  --   no window to try")
    run("the focused window", "focused_window")

    # Pickers. Each is cancelled at once.
    for mode in ("region", "window"):
        for who in ("user", "agent"):
            cursor = client.cursor()
            begun = time.monotonic()
            pick = client.ok("start_recording", {"mode": mode})
            elapsed = time.monotonic() - begun
            check(f"{mode} without a target: awaiting_user in {elapsed:.2f} s",
                  pick["outcome"] == "awaiting_user" and elapsed < 1, pick)
            check("the state is selecting", client.ok("get_status")["status"]["state"] == "selecting")
            check("busy meanwhile", client.error("start_recording", {"mode": "last"})["code"] == "busy")
            if who == "user":
                debug("user-cancel")
            else:
                client.ok("control_recording", {"action": "stop", "recording_id": pick["recording_id"]})
            failed, _ = wait_for(client, cursor, "recording.start_failed")
            check(f"cancelled by the {who}", failed["reason"] == f"cancelled_by_{who}"
                  and failed["recording_id"] == pick["recording_id"], failed)
            check("idle again", client.ok("get_status")["status"]["state"] == "idle")

    # An alert that waits for the user.
    debug("block?s=9")
    time.sleep(0.5)
    begun = time.monotonic()
    late = in_background(client.error, "start_recording", {"mode": "display"})
    status = client.ok("get_status")
    check("get_status answers during an alert", time.monotonic() - begun < 2
          and status["status"]["state"] == "idle")
    check("a command is refused then", late.result()["code"] == "busy")
    time.sleep(5)
    check("and does not take effect later", client.ok("get_status")["status"]["state"] == "idle")

    app.quit()
    app.launch("-countdownEnabled", "YES")
    cursor = client.cursor()
    started = client.ok("start_recording", {"mode": "display"})
    check("the countdown applies to agents", started["outcome"] == "countdown", started)
    client.ok("control_recording", {"action": "stop", "recording_id": started["recording_id"]})
    failed, cursor = wait_for(client, cursor, "recording.start_failed")
    check("and can be cancelled by them", failed["reason"] == "cancelled_by_agent", failed)
    started = client.ok("start_recording", {"mode": "display"})
    event, cursor = wait_for(client, cursor, "recording.started")
    check("and leads to the recording it named", event["recording_id"] == started["recording_id"])
    client.ok("control_recording", {"action": "stop", "recording_id": started["recording_id"]})
    wait_for(client, cursor, "recording.finished")


POOL = concurrent.futures.ThreadPoolExecutor(8)


def jpeg_size(data):
    """(width, height) from the frame header."""
    at = 2
    while data[at] == 0xFF:
        kind, length = data[at + 1], int.from_bytes(data[at + 2:at + 4], "big")
        if 0xC0 <= kind <= 0xC3:
            return int.from_bytes(data[at + 7:at + 9], "big"), int.from_bytes(data[at + 5:at + 7], "big")
        at += 2 + length
    raise ValueError("no frame header")


def drawn_numbers(data):
    """The numbers in synthetic pictures, any number of JPEGs in a row."""
    raw = subprocess.run(["ffmpeg", "-v", "error", "-f", "mjpeg", "-i", "-", "-vf",
                          "crop=iw:ih/8:0:ih/16,scale=20:1:flags=area", "-f", "rawvideo",
                          "-pix_fmt", "gray", "-"], input=data, capture_output=True).stdout
    return [int("".join("1" if value > 127 else "0" for value in raw[at:at + 20]), 2)
            for at in range(0, len(raw), 20)]


def look(client, **arguments):
    """(details, JPEG or None) of get_frame."""
    result = client.rpc("tools/call", {"name": "get_frame", "arguments": arguments})["result"]
    details = json.loads(result["content"][-1]["text"])
    assert not result.get("isError"), details
    pictures = [part for part in result["content"] if part["type"] == "image"]
    if not pictures:
        return details, None
    assert "structuredContent" not in result, "a client could overlook the picture"
    assert pictures[0]["mimeType"] == "image/jpeg"
    return details, base64.b64decode(pictures[0]["data"])


def item():
    """The status item."""
    return json.loads(debug("item"))


def agent_zone():
    return next((zone for zone in item()["zones"] if zone["name"] == "agent"), None)


def unwatched():
    return "watching" not in item()["label"]


def state(client):
    return client.ok("get_status")["status"]["state"]


def record(client):
    """Started by the user."""
    debug("user-record")
    until(lambda: state(client) == "recording", "the recording")


def stop(client):
    debug("user-stop")
    until(lambda: state(client) == "idle", "the end")


def test_frames(app):
    # The picture stands still after one second.
    app.launch("-debugFrameLimit", "30")
    claude, codex = Client(), Client("codex", LEGACY)
    claude.ok("change_settings", {"preset": "small mp4", "ring_buffer_s": 0})
    check("not recording", claude.error("get_frame")["code"] == "not_recording")
    check("nobody is shown for that", agent_zone() is None)
    check("max_edge out of range", claude.error("get_frame", {"max_edge": 3000})["code"] == "invalid_arguments")
    record(claude)
    time.sleep(2)
    first, picture = look(claude)
    check("a frozen screen: a picture at once", first["changed"] and picture is not None
          and drawn_numbers(picture) == [29], first)
    check("of the size it says", jpeg_size(picture) == (first["width"], first["height"]) == (1280, 720), first)
    check("under 700 KB", len(picture) < 700_000, len(picture))
    same, picture = look(claude, after_frame=first["frame"])
    check("after_frame: no picture without a change", picture is None and same["changed"] is False
          and same["frame"] == first["frame"], same)
    small, picture = look(codex, max_edge=320)
    check("max_edge", jpeg_size(picture) == (320, 180) == (small["width"], small["height"]), small)
    check("both tools get the same number", small["frame"] == first["frame"], small)
    stop(claude)
    record(claude)
    time.sleep(2)
    second, picture = look(claude, after_frame=first["frame"])
    check("a number from an earlier recording is never 'unchanged'", second["changed"]
          and picture is not None and second["frame"] > first["frame"], second)
    app.quit()

    app.launch()
    record(claude)
    early, picture = look(claude)
    check("right after the start", picture is not None, early)
    time.sleep(0.5)
    later, second = look(claude, after_frame=early["frame"])
    check("a moving screen: a newer picture", later["changed"] and later["frame"] > early["frame"]
          and drawn_numbers(second)[0] > drawn_numbers(picture)[0], (early, later))
    debug("user-pause")
    error = claude.error("get_frame")
    check("paused", error["code"] == "paused" and error["status"]["state"] == "paused", error)
    time.sleep(3)
    before = drawn_numbers(second)[0]
    check("still paused", claude.error("get_frame")["code"] == "paused")
    debug("user-pause")
    resumed, picture = look(claude)
    # The source went on counting: 3 s are 90 pictures.
    number = drawn_numbers(picture)[0]
    check("after a pause, nothing from inside it", number <= before + 15 or number >= before + 85,
          (before, number))
    debug("block?s=8")
    time.sleep(0.5)
    started = time.monotonic()
    error = claude.error("get_frame")
    check("while screc cannot show it: busy, no picture", error["code"] == "busy"
          and time.monotonic() - started < 7, error)


def test_item(app):
    app.launch()
    claude, codex = Client(), Client("codex", LEGACY)
    claude.ok("change_settings", {"preset": "small mp4", "ring_buffer_s": 0})
    record(claude)
    plain = item()
    check("nobody watches: one button", plain["zones"] == [] and plain["children"] == [], plain)

    def click(x, wait=0.4, **options):
        debug("click-item?" + urllib.parse.urlencode({"x": x, **options}))
        time.sleep(wait)

    def on_agent(**options):
        zone = agent_zone()
        click((zone["from"] + zone["to"]) / 2, **options)

    def on_main(**options):
        click(item()["width"] - 8, **options)

    look(claude)
    shown = item()
    zone = agent_zone()
    check("a look shows who", "Claude Code is watching" in shown["label"]
          and "Claude Code is watching" in zone["tool_tip"], shown)
    check("the item grows by the zone and nothing else",
          shown["width"] - plain["width"] == zone["to"] - zone["from"], (plain, shown))
    check("tooltip elsewhere as always", shown["main_tool_tip"] == plain["main_tool_tip"], shown)
    children = shown["children"]
    check("two parts for assistive tools", [c["label"] for c in children]
          == ["Claude Code is watching", "Stop recording"]
          and all(c["role"] == "AXButton" for c in children)
          and children[0]["to"] == children[1]["from"] and children[1]["to"] == shown["width"], children)
    look(codex)
    check("both are named", "Claude Code and Codex are watching" in item()["label"], item())

    # A click on the agents' zone opens their popover and does nothing else.
    for name, options in {"click": {}, "right click": {"right": 1}, "⌥": {"alt": 1},
                          "⌥⇧": {"alt": 1, "shift": 1}, "top edge": {"y": 0.5},
                          "bottom edge": {"y": 32}}.items():
        look(claude)
        on_agent(**options)
        check(f"agents' zone, {name}: opens", item()["popover"] != [] and state(claude) == "recording")
        on_agent(**options)
        check(f"agents' zone, {name} again: closes", item()["popover"] == [] and state(claude) == "recording")
    look(claude)
    zone = agent_zone()
    if debug(f"click-item?copy=1&x={(zone['from'] + zone['to']) / 2}") == b"one display\n":
        print("  --   NOT VERIFIED, there is one display: a click on the item's copy")
    else:
        time.sleep(0.4)
        check("a click on the zone of a copy: opens", item()["popover"] != [] and state(claude) == "recording")
        debug(f"click-item?copy=1&x={(zone['from'] + zone['to']) / 2}")
        time.sleep(0.4)
        check("again: closes", item()["popover"] == [] and state(claude) == "recording")
        debug(f"click-item?copy=1&x={item()['width'] - 8}")
        until(lambda: state(claude) == "idle", "the end")
        check("a click on the main zone of a copy stops", True)
        record(claude)
        look(claude)
    zone = agent_zone()
    click(zone["to"] - 0.5)
    check("its last point", item()["popover"] != [] and state(claude) == "recording")
    click(zone["to"] - 0.5)

    # The main zone, in every state, with one click each.
    situations = {
        "nobody watching": lambda: until(unwatched, "nobody watching"),
        "agent watching": lambda: look(claude),
        "popover open": lambda: (look(claude), on_agent(), item()["popover"] or 1 / 0),
        "question": lambda: (until(unwatched, "nobody watching"),
                             claude.ok("show_card", {"state": "question", "title": "?", "buttons": ["OK"]})
                             if agent_zone() is None else None),
    }
    for name, prepare in situations.items():
        prepare()
        on_main(alt=1)
        check(f"{name}: ⌥ pauses, once", state(claude) == "paused")
        on_main(alt=1)
        check(f"{name}: ⌥ resumes, once", state(claude) == "recording")
        if name == "popover open":
            prepare()
        time.sleep(0.5)
        cursor = claude.cursor()
        on_main(alt=1, shift=1)
        clip, cursor = wait_for(claude, cursor, "clip.saved")
        time.sleep(0.5)
        more = claude.ok("wait_for_event", {"cursor": cursor, "timeout_s": 0})["events"]
        check(f"{name}: ⌥⇧ saves, once", more == [] and state(claude) == "recording", more)
        # "Saved" is being shown now.
        on_main()
        check(f"{name}: a click stops, also while 'saved' is shown", state(claude) in ("finishing", "idle"))
        until(lambda: state(claude) == "idle", "the end")
        check(f"{name}: nothing is left of it", item()["zones"] == [] and item()["popover"] == [], item())
        record(claude)
        prepare()
        on_main(alt=1)
        if name == "popover open":
            on_agent() if agent_zone() else None
        on_main()
        check(f"{name}: a click stops while paused", state(claude) in ("finishing", "idle"))
        until(lambda: state(claude) == "idle", "the end")
        record(claude)
        prepare()
        on_main(right=1, y=0.5)
        check(f"{name}: a right click at the top edge stops", state(claude) in ("finishing", "idle"))
        until(lambda: state(claude) == "idle", "the end")
        record(claude)

    # The question that is open now.
    check("an open question has the zone", "1 agent question" in item()["label"], item())
    look(claude)
    zone = agent_zone()
    click((zone["from"] + zone["to"]) / 2)
    check("its popover lists both", item()["popover"] == ["Claude Code is watching", "Agent Questions (1)"], item())
    front = frontmost()
    debug("choose?answer")
    panel = json.loads(debug("panel"))
    check("which closes it", item()["popover"] == [] and state(claude) == "recording", panel)
    if not front or "loginwindow" in front:
        print("  --   NOT VERIFIED, the screen is locked: the card gets the keyboard")
    else:
        check("the card gets the keyboard", panel["is_key"] is True, panel)
        # `NSApp.isActive` is true by then (macOS 27.2), but nothing comes to the front.
        check("the front app stays in front", frontmost() == front, (front, frontmost()))
    debug(f"answer-card?card_id={panel['cards'][0]}&button=OK")
    check("the keyboard is given back", json.loads(debug("panel"))["is_key"] is False)

    # The zone goes away between pressing and releasing.
    until(lambda: agent_zone() is None, "nobody watching")
    look(claude)
    on_agent(only="down", wait=0)
    time.sleep(11.5)
    debug("click-item?x=20&only=up")
    time.sleep(0.5)
    check("released after the zone has gone: nothing happens", state(claude) == "recording"
          and agent_zone() is None, item())

    # Every zone there can be, as assistive tools see it.
    everything = json.loads(debug("render-item?describe=1&state=recording&viewers=12&waiting=3&link=ready&agent=watching"))
    children = everything["children"]
    check("all zones have a label and are buttons", [c["label"] for c in children] == [
        "12 watching live, 3 waiting to be let in", "Copy live streaming link", "Claude Code is watching",
        "Stop recording"] and all(c["role"] == "AXButton" for c in children), children)
    check("their frames meet and cover the item", children[0]["from"] == 0
          and children[-1]["to"] == everything["width"]
          and all(a["to"] == b["from"] for a, b in zip(children, children[1:])), children)
    waiting = json.loads(debug("render-item?describe=1&state=recording&link=ready&waiting=1&door=2"))["children"]
    check("waiting and at the door", waiting[0]["label"]
          == "Nobody is watching live, 1 waiting to be let in, 2 at the door", waiting)

    # Assistive tools.
    look(claude)
    debug("press-item?index=0")
    time.sleep(0.4)
    check("pressing the agents' part opens the popover", item()["popover"] != [] and state(claude) == "recording")
    debug("press-item?index=1")
    time.sleep(0.4)
    check("pressing the other part stops", state(claude) in ("finishing", "idle"))
    until(lambda: state(claude) == "idle", "the end")

    # Idle: the row in the menu.
    check("no row without questions", not any("Agent Questions" in t for t in item()["menu"]))
    claude.ok("show_card", {"state": "question", "title": "?", "buttons": ["OK"]})
    codex.ok("show_card", {"state": "question", "title": "?", "text_field": {}})
    shown = item()
    check("a row with their number, and no zone while idle", "Agent Questions (2)" in shown["menu"]
          and shown["zones"] == [], shown)

    # Disconnect, last because it takes the tool's token away.
    record(claude)
    look(codex)
    on_agent()
    debug("choose?disconnect=codex")
    check("Disconnect", http_request("POST", "/mcp", {"Authorization": f"Bearer {TOKENS['codex']}"},
                                     b"{}")[0] == 401 and state(claude) == "recording"
          and "Codex" not in item()["label"], item())


def live(**options):
    return debug("live?" + urllib.parse.urlencode(options)).decode().strip()


def test_live(app):
    """Live streaming's part of the status item, with visitors that do not exist."""
    app.launch()
    claude = Client()
    claude.ok("change_settings", {"preset": "small mp4", "ring_buffer_s": 0})
    live(clear=1)
    assert live(clipboard=1) == "", "not a clipboard of its own"
    before = item()
    check("off: no row in the menu", "Copy Live Streaming Link" not in before["menu"], before["menu"])
    record(claude)
    plain = item()
    check("off: nothing to see while recording", plain["zones"] == [] and plain["children"] == [], plain)
    stop(claude)

    live(on=1)
    menu = item()["menu"]
    row = menu.index("Copy Live Streaming Link")
    check("on: the row is between Start Recording and the recordings",
          menu.index("Start Recording") < row < menu.index("Recent Recordings")
          and [t for t in menu if t != "Copy Live Streaming Link"][:row] == before["menu"][:row], menu)
    live(copy="permanent")
    permanent = live(clipboard=1)
    check("it copies the permanent link", permanent == live(permanent=1) and "#" in permanent)

    def zone(name):
        return next((zone for zone in item()["zones"] if zone["name"] == name), None)

    def names():
        return [zone["name"] for zone in item()["zones"]]

    def click(x, wait=0.4, **options):
        debug("click-item?" + urllib.parse.urlencode({"x": x, **options}))
        time.sleep(wait)

    def on(name, **options):
        place = zone(name)
        click((place["from"] + place["to"]) / 2, **options)

    def on_main(**options):
        click(item()["width"] - 8, **options)

    def popover():
        return item().get("viewers_popover")

    # What Settings does, without a recording.
    live(remember=3)
    names_before = live(remembered=1).split("|")
    live(forget=1)
    check("Remove takes one of the accounts that are always allowed away", len(names_before) == 3
          and live(remembered=1).split("|") == names_before[1:], names_before)
    live(reset=1)
    old, permanent = permanent, live(permanent=1)
    check("Reset makes another link and keeps the accounts", permanent != old and "#" in permanent
          and live(remembered=1).split("|") == names_before[1:], live(remembered=1))

    live(forget=1)
    live(forget=1)

    # The real session. Its relay does not answer.
    record(claude)
    time.sleep(1)
    shown = item()
    check("recording, nobody there: the audience and the link", names() == ["viewers", "link"]
          and [child["label"] for child in shown["children"][:2]]
          == ["Nobody is watching live", "Copy live streaming link"], shown)
    check("the item grows by the two zones", shown["width"] - plain["width"] == 44, shown)
    live(clear=1)
    on("link", wait=0.2)
    link = live(clipboard=1)
    check("a click copies the link of this recording", "#" in link and link != permanent
          and state(claude) == "recording")
    check("and shows it", item()["children"][1]["label"] == "Live streaming link copied"
          and item()["width"] == shown["width"], item())
    time.sleep(1.6)
    check("for a moment", item()["children"][1]["label"].startswith("Copy live streaming link"), item())
    time.sleep(4)
    shown = item()
    check("no relay for 5 s: says why", "no relay can be reached" in shown["children"][1]["label"]
          and "no relay can be reached" in shown["zones"][1]["tool_tip"], shown)
    for name, options in {"click": {}, "⌥": {"alt": 1}, "⌥⇧": {"alt": 1, "shift": 1},
                          "top edge": {"y": 0.5}, "bottom edge": {"y": 32}}.items():
        live(clear=1)
        on("link", **options)
        check(f"link, {name}: copies the same link and nothing else",
              live(clipboard=1) == link and state(claude) == "recording" and popover() is None)
    on("link", right=1)
    check("link, right click: opens the popover", popover() == [] and state(claude) == "recording")
    on("link", right=1)
    check("and closes it", popover() is None and state(claude) == "recording")
    on("viewers")
    check("the audience symbol opens it, too, with nobody there", popover() == [] and state(claude) == "recording")
    on("viewers")
    check("and closes it again", popover() is None and state(claude) == "recording")
    live(clear=1)
    debug("press-item?index=1")
    time.sleep(0.3)
    check("pressing the link copies it", live(clipboard=1) == link)
    debug("press-item?index=1&menu=1")
    time.sleep(0.3)
    check("its menu action opens the popover", popover() == [])
    live(clear=1, copy="permanent")
    check("where the permanent link is, too", live(clipboard=1) == permanent and popover() is None)

    # Visitors.
    live(pretend=1, waiting=1)
    check("somebody waits, nobody watches", names() == ["viewers", "link"]
          and item()["children"][0]["label"] == "Nobody is watching live, 1 waiting to be let in", item())
    live(pretend=1, door=2)
    check("two at the door", item()["children"][0]["label"] == "Nobody is watching live, 2 at the door", item())
    live(pretend=1, waiting="0,1", viewers="2,3,4")
    shown = item()
    check("both", shown["children"][0]["label"] == "3 watching live, 2 waiting to be let in", shown)
    for name, options in {"click": {}, "right click": {"right": 1}, "⌥⇧": {"alt": 1, "shift": 1},
                          "top edge": {"y": 0.5}}.items():
        on("viewers", **options)
        check(f"viewers, {name}: opens", popover() == ["waiting"] * 2 + ["connected"] * 3
              and state(claude) == "recording", popover())
        on("viewers", **options)
        check(f"viewers, {name} again: closes", popover() is None and state(claude) == "recording")
    on("viewers")
    live(allow=0)
    check("Allow", popover()[0] == "connecting", popover())
    live(deny=1)
    check("Deny", popover()[1] == "denied", popover())
    live(kick=2)
    check("Kick", popover()[2] == "kicked", popover())
    time.sleep(1)
    live(pretend=1, waiting="5,6", viewers="0,3")
    check("nobody else moves", popover() == ["connected", "denied", "kicked", "connected", "left",
                                             "waiting", "waiting"], popover())
    live(allow=5)
    check("a newcomer's button does not count at once", popover()[5] == "waiting", popover())
    time.sleep(0.8)
    live(allow=5)
    check("but then", popover()[5] == "connecting", popover())
    look(claude)
    check("an agent as well: three zones", names() == ["viewers", "link", "agent"], item())
    on("agent")
    check("one popover at a time", popover() is None and item()["popover"] != [], item())
    on("viewers")
    check("and back", popover() is not None and item()["popover"] == [], item())
    live(clear=1)
    on("link")
    check("the link copies while a popover is open", live(clipboard=1) == link and popover() is None
          and state(claude) == "recording")

    # The card that asks. Nobody clicks on what has just appeared.
    def card():
        return json.loads(live(card=1))

    live(pretend=1)
    check("nobody waits: no card", card()["names"] == [] and not card()["is_on_screen"], card())
    live(pretend=1, door=3)
    check("nor for people at the door", card()["names"] == [], card())
    live(pretend=1, waiting="0,1,3,4,5", verified="1,")
    asking = card()
    check("five wait: three on a card, and how many more", len(asking["names"]) == 3 and asking["more"] == 2
          and asking["verified"] == [False, True, False], asking)
    check("it takes neither the keyboard nor the front", not asking["is_key"] and not asking["app_is_active"], asking)
    check("it is at the top right", asking["gap_right"] == 0 and asking["gap_top"] == 0, asking)
    if not frontmost() or "loginwindow" in frontmost():
        print("  --   NOT VERIFIED, the screen is locked: the card is on screen")
    else:
        check("it is on screen", asking["is_on_screen"], asking)
    live(**{"card-allow": 0})
    check("a button that has just appeared does not count", card()["names"] == asking["names"], card())
    time.sleep(0.8)
    live(**{"card-allow": 0})
    after = card()
    check("but then: the next one moves up", after["names"][:2] == asking["names"][1:] and after["more"] == 1, after)
    live(**{"card-deny": 0})
    check("where a second click does not count", card()["names"] == after["names"], card())
    on("viewers")
    check("the open popover shows them instead", len(popover()) == 5 and card()["names"] == [], card())
    on("viewers")
    time.sleep(0.6)
    check("closed without a decision: the card is back", popover() is None and len(card()["names"]) == 3, card())
    live(pretend=1, waiting=2)
    live(**{"card-dismiss": 1})
    live(pretend=1, waiting=4)
    check("closed: stays away, also for others", card()["names"] == [] and state(claude) == "recording"
          and item()["children"][0]["label"].endswith("4 waiting to be let in"), card())

    # Stop has to work in every state, with one click.
    crowd = {"pretend": 1, "waiting": 3, "viewers": 12}

    def watch():
        # There is no picture to look at while paused; the zone stays for a while.
        if state(claude) == "recording":
            look(claude)

    situations = {
        "nobody there": lambda: live(pretend=1),
        "somebody waits": lambda: live(pretend=1, waiting=1),
        "a crowd": lambda: live(**crowd),
        "popover open": lambda: (live(**crowd), on("viewers"), popover() or 1 / 0),
        "popover open, everybody gone": lambda: (live(**crowd), on("viewers"), live(pretend=1)),
        "link just copied": lambda: (live(**crowd), on("link", wait=0.1)),
        "no relay": lambda: (live(pretend=1, relays=0), time.sleep(5.3)),
        "sharing stopped": lambda: live(pretend=1, relays=0, stopped=1),
        "an agent watches": lambda: (live(**crowd), watch()),
        "all at once": lambda: (live(**crowd), watch(), on("link", wait=0.1), on("viewers", wait=0.2)),
    }
    for name, prepare in situations.items():
        prepare()
        on_main(alt=1)
        check(f"{name}: ⌥ pauses, once", state(claude) == "paused")
        prepare()
        on_main(alt=1)
        check(f"{name}: ⌥ resumes, once", state(claude) == "recording")
        time.sleep(0.5)
        prepare()
        cursor = claude.cursor()
        on_main(alt=1, shift=1)
        clip, cursor = wait_for(claude, cursor, "clip.saved")
        check(f"{name}: ⌥⇧ saves and continues", state(claude) == "recording")
        prepare()
        on_main()
        check(f"{name}: a click stops", state(claude) in ("finishing", "idle"))
        until(lambda: state(claude) == "idle", "the end")
        check(f"{name}: nothing is left of it", item()["zones"] == [] and popover() is None, item())
        record(claude)
        prepare()
        on_main(right=1, y=0.5)
        check(f"{name}: a right click at the top edge stops", state(claude) in ("finishing", "idle"))
        until(lambda: state(claude) == "idle", "the end")
        record(claude)

    live(**crowd)
    on("viewers", only="down", wait=0.2)
    live(pretend=1)
    click(20, only="up")
    check("released after everybody has gone: does not stop", state(claude) == "recording"
          and popover() == [], item())
    on("viewers")

    # Stop Sharing and the switch, with the real session.
    live(real=1)
    time.sleep(0.3)
    on("link")
    old = live(clipboard=1)
    on("link", right=1)
    live(**{"stop-sharing": 1})
    time.sleep(6)
    shown = item()
    check("Stop Sharing closes the links, and no relay is missed", shown["open_links"] == []
          and shown["children"][1]["label"] == "Copy live streaming link" and state(claude) == "recording"
          and popover() is None, shown)
    on("link")
    new = live(clipboard=1)
    check("the link button then makes a new one", new not in (old, "") and "#" in new
          and item()["open_links"] == ["recording"], item())
    on("link", right=1)
    live(off=1)
    time.sleep(0.3)
    shown = item()
    check("switched off while recording: as if it had never been on", shown["zones"] == []
          and shown["children"] == [] and shown["width"] == plain["width"] and popover() is None
          and state(claude) == "recording", shown)
    stop(claude)
    check("nor in the menu", "Copy Live Streaming Link" not in item()["menu"])


class Reader:
    """An open stream, read by hand."""

    def __init__(self, url, method="GET"):
        self.file = None
        self.connection = http.client.HTTPConnection("127.0.0.1", PORT, timeout=10)
        self.connection.request(method, urllib.parse.urlsplit(url).path)

    def status(self):
        self.file = self.connection.getresponse()
        return self.file.status

    def read_headers(self):
        headers = {}
        while (line := self.file.readline().strip()):
            name, _, value = line.decode().partition(":")
            headers[name.lower()] = value.strip()
        return headers

    def picture(self):
        """The next JPEG, or None if the stream ended between two pictures."""
        line = self.file.readline()
        if not line:
            return None
        assert line == b"--screc\r\n", line
        length = int(self.read_headers()["content-length"])
        data = self.file.read(length)
        assert len(data) == length and self.file.read(2) == b"\r\n", "an incomplete picture"
        return data

    def close(self):
        if self.file:
            self.file.close()
        self.connection.close()


class Decoder:
    """ffmpeg, decoding a stream to the numbers in its pictures as they arrive."""

    def __init__(self, url):
        self.numbers = []
        self.process = subprocess.Popen(
            ["ffmpeg", "-v", "error", "-fflags", "nobuffer", "-flags", "low_delay", "-probesize", "32",
             "-analyzeduration", "0", "-f", "mpjpeg", "-use_wallclock_as_timestamps", "1", "-i", url,
             "-vf", "crop=iw:ih/8:0:ih/16,scale=20:1:flags=area", "-fps_mode", "passthrough",
             "-f", "rawvideo", "-pix_fmt", "gray", "-flush_packets", "1", "-"],
            stdout=subprocess.PIPE, stderr=subprocess.PIPE)
        self.done = POOL.submit(self.read)

    def read(self):
        while len(row := self.process.stdout.read(20)) == 20:
            self.numbers.append(int("".join("1" if value > 127 else "0" for value in row), 2))

    def end(self, timeout=10):
        """(exit code, errors)"""
        code = self.process.wait(timeout)
        self.done.result(timeout)
        # It rounds times for its output and then complains about the result.
        return code, "\n".join(line for line in self.process.stderr.read().decode().splitlines()
                               if "non monoton" not in line and "Last message" not in line)


def encoders(count):
    try:
        until(lambda: counters()["encoders"] == count, "", timeout=3)
        return True
    except TimeoutError:
        return False


def in_flight(connection):
    """What a call that was under way has brought: its text, or None if screc hung up."""
    try:
        return connection.getresponse().read().decode() or None
    except (ConnectionError, http.client.HTTPException):
        return None
    finally:
        connection.close()


def test_disconnect(app):
    """After Disconnect a tool gets nothing more, whatever it had under way."""
    app.launch()
    claude, codex = Client(), Client("codex", LEGACY)
    claude.ok("change_settings", {"preset": "small mp4", "ring_buffer_s": 0})
    cursor = claude.cursor()
    record(claude)
    time.sleep(3)
    stop(claude)
    file = wait_for(claude, cursor, "recording.finished")[0]["file"]
    folder = os.path.dirname(file["path"])
    copies = [os.path.join(folder, f"smoke-copy-{number}.mp4") for number in range(49)]
    try:
        for copy in copies:
            subprocess.run(["cp", "-p", file["path"], copy], check=True)
        for name, command in (("Disconnect", "revoke?tool=codex"), ("New Setup", "setup?tool=codex")):
            started = time.monotonic()
            count = len(codex.ok("list_recordings", {"limit": 50})["files"])
            whole = time.monotonic() - started
            check(f"{name}: enough files to be slow", count == 50 and whole > 0.05, (count, whole))
            connection = codex.send("tools/call", {"name": "list_recordings", "arguments": {"limit": 50}})
            time.sleep(whole / 4)
            answer = debug(command).decode()
            late = in_flight(connection)
            check(f"{name}: a list under way brings nothing", late is None, (late or "")[:80])
            status = http_request("POST", "/mcp", {"Authorization": f"Bearer {TOKENS['codex']}"}, b"{}")[0]
            check(f"{name}: the old token is refused", status == 401, status)
            if name == "New Setup":
                old = TOKENS["codex"]
                TOKENS["codex"] = re.search(r"screc_[A-Za-z0-9_-]{40,}", answer)[0]
                check("New Setup: the new token works", codex.ok("get_status")["cursor"])
                TOKENS["codex"] = old
            app.quit()
            app.launch()
    finally:
        for copy in copies:
            if os.path.exists(copy):
                os.remove(copy)

    # Everything that can be open.
    url = codex.ok("list_recordings", {"limit": 1})["files"][0]["download_url"]
    wait = codex.send("tools/call", {"name": "wait_for_event", "arguments": {}}, timeout=30)
    streaming, response = codex.open("tools/call", {
        "name": "wait_for_event", "arguments": {}, "_meta": {"progressToken": "p"}}, timeout=30)
    response.readline()
    others = claude.send("tools/call", {"name": "wait_for_event", "arguments": {}}, timeout=30)
    until(lambda: counters()["waits"] == 3, "three waits")
    before = counters()["connections"]
    started = time.monotonic()
    debug("revoke?tool=codex")
    check("a wait ends without an answer", in_flight(wait) is None)
    try:
        rest = response.read()
    except (ConnectionError, http.client.HTTPException):
        rest = b""
    streaming.close()
    check("so does one with progress", b"result" not in rest and b"error" not in rest, rest[-200:])
    check("at once", time.monotonic() - started < 1)
    now = counters()
    check("the connections are closed, the other tool's is not",
          now["connections"] == before - 2 and now["waits"] == 1, (before, now))
    others.close()
    check("a file address is void", http_request("GET", url[url.index("/files/"):], {"Authorization": None})[0] == 404)
    app.quit()

    # A command that got in before Disconnect, but whose turn comes after it.
    app.launch()
    debug("block?s=2")
    time.sleep(0.3)
    revoking = in_background(debug, "revoke?tool=codex")
    time.sleep(0.4)
    late = codex.send("tools/call", {"name": "start_recording", "arguments": {"mode": "display"}})
    card = codex.send("tools/call", {"name": "show_card", "arguments": {"state": "working", "title": "?"}})
    revoking.result(10)
    check("a command under way brings nothing", in_flight(late) is None)
    check("nor does a card", in_flight(card) is None)
    time.sleep(0.5)
    check("and nothing was started", state(claude) == "idle", state(claude))
    check("and no card is shown", json.loads(debug("panel"))["cards"] == [])
    if state(claude) != "idle":
        debug("user-stop")
        time.sleep(1)


def test_foreign(app):
    """Only what screc has recorded, wherever it is stored."""
    app.launch()
    claude = Client()
    claude.ok("change_settings", {"preset": "small mp4", "ring_buffer_s": 0})
    cursor = claude.cursor()
    record(claude)
    time.sleep(3)
    stop(claude)
    file = wait_for(claude, cursor, "recording.finished")[0]["file"]
    folder = os.path.dirname(file["path"])
    today = time.strftime("%Y%m%d-%H%M%S")
    names = ["smoke-foreign.mp4", "smoke-foreign.gif", f"screc-{today}-9.mp4", "screc-20200101-120000.mp4",
             "smoke-link.mp4", "smoke-renamed.mp4", "smoke-old.mp4", "screc-20260729-120000.mp4"]
    foreign, own = names[:5], names[5:]
    try:
        for name in foreign[:4]:
            subprocess.run(["ffmpeg", "-v", "error", "-y", "-f", "lavfi", "-i", "testsrc=d=1",
                            os.path.join(folder, name)], check=True)
        os.symlink(os.path.join(folder, foreign[0]), os.path.join(folder, foreign[4]))
        subprocess.run(["cp", "-p", file["path"], os.path.join(folder, own[0])], check=True)
        # As an older screc has left them: without a mark of its own, but with the one macOS gives
        # to everything a sandboxed app writes, or with nothing but the name.
        for name in own[1:]:
            path = os.path.join(folder, name)
            with open(file["path"], "rb") as source, open(path, "wb") as copy:
                copy.write(source.read())
            # Also moves the creation back, which stays when the change is new again: the list
            # has the 50 newest.
            subprocess.run(["touch", "-t", "202607291201", path], check=True)
            os.utime(path)
        subprocess.run(["xattr", "-w", "com.apple.quarantine", "0086;00000000;screc;",
                        os.path.join(folder, own[1])], check=True)
        listed = {f["name"] for f in claude.ok("list_recordings", {"limit": 50})["files"]}
        for name in foreign:
            check(f"not offered: {name.replace(today, 'NOW')}", name not in listed)
        for name in own + [file["name"]]:
            check(f"offered: {name.replace(today, 'NOW')}", name in listed, sorted(listed))
        # The file of a recent recording, replaced by another one.
        os.remove(file["path"])
        os.rename(os.path.join(folder, foreign[0]), file["path"])
        listed = {f["name"] for f in claude.ok("list_recordings", {"limit": 50})["files"]}
        check("not offered: another file in a recording's place", file["name"] not in listed)
    finally:
        for name in names:
            if os.path.lexists(os.path.join(folder, name)):
                os.remove(os.path.join(folder, name))


def test_stream(app):
    # The picture stands still after one second.
    app.launch("-debugFrameLimit", "30")
    claude, codex = Client(), Client("codex", LEGACY)
    claude.ok("change_settings", {"preset": "small mp4", "ring_buffer_s": 0})
    check("not recording", claude.error("open_live_stream")["code"] == "not_recording")
    check("31 per second are refused", claude.error("open_live_stream", {"fps": 31})["code"] == "invalid_arguments")
    record(claude)
    time.sleep(2)
    offer = claude.ok("open_live_stream", {"max_edge": 640})
    url = offer["url"]
    check("an address, an example and a time", offer["format"] == "mjpeg" and url in offer["example"]
          and set(offer) == {"url", "format", "expires_at", "example"}, offer)
    check("no encoder and nothing to see before it is opened", counters()["encoders"] == 0 and agent_zone() is None)

    started = time.monotonic()
    first = Reader(url)
    status = first.status()
    picture = first.picture()
    check("frozen screen: a picture within a second", status == 200 and time.monotonic() - started < 1
          and drawn_numbers(picture) == [29], (status, time.monotonic() - started))
    check("scaled to max_edge", jpeg_size(picture) == (640, 360), jpeg_size(picture))
    check("one encoder, and the tool is shown", encoders(1) and "Claude Code is watching" in item()["label"])
    started = time.monotonic()
    again = [first.picture() for _ in range(3)]
    check("the picture is repeated once per second", again == [picture] * 3
          and 2.5 < time.monotonic() - started < 3.8, time.monotonic() - started)
    second = Reader(url)
    check("the same address opens a second one", second.status() == 200 and second.picture() is not None)
    third = Reader(url)
    check("a third: 429", third.status() == 429)
    third.close()
    check("and too_many_streams", claude.error("open_live_stream")["code"] == "too_many_streams")
    theirs = Reader(codex.ok("open_live_stream")["url"])
    check("the other tool has its own two", theirs.status() == 200 and encoders(3)
          and "Claude Code and Codex are watching" in item()["label"])
    time.sleep(11)
    check("shown for as long as they are open", "Claude Code and Codex are watching" in item()["label"])
    for reader in (first, second, theirs):
        reader.close()
    check("no encoder is left", encoders(0))
    check("the symbol stays for a moment", "are watching" in item()["label"])
    until(lambda: agent_zone() is None, "the symbol to go", 12)
    check("and goes", True)

    # Clients that do not say goodbye.
    decoder = Decoder(url)
    until(lambda: decoder.numbers, "a picture")
    decoder.process.kill()
    decoder.end()
    check("ffmpeg killed: no encoder is left", encoders(0))
    for _ in range(5):
        Reader(url).close()
    check("gone before the first picture: none either", encoders(0) and counters()["connections"] <= 1, counters())
    for method, path, expected in (("HEAD", url, 405), ("GET", url + "x", 404), ("POST", url, 405)):
        reader = Reader(path, method)
        check(f"{method}: {expected}", reader.status() == expected)
        reader.close()

    # The address runs out, what is open stays; until the tool is disconnected.
    reader = Reader(codex.ok("open_live_stream")["url"])
    reader.status()
    stalled = Reader(url)
    debug("expire-tickets")
    late = Reader(url)
    check("an address that has run out: 404", late.status() == 404)
    late.close()
    time.sleep(1.5)
    check("what is open goes on", reader.picture() and reader.picture() and encoders(2))
    debug("revoke?tool=codex")
    started = time.monotonic()
    try:
        while reader.picture():
            pass
    except (OSError, AssertionError, KeyError, http.client.HTTPException):
        pass
    check("disconnecting ends it at once", time.monotonic() - started < 1 and encoders(1))
    check("and nothing of it stays visible", "Codex" not in item()["label"], item()["label"])
    reader.close()
    stalled.close()
    stop(claude)
    old = Reader(url)
    check("the recording is over: 404", old.status() == 404)
    old.close()
    app.quit()

    app.launch()
    record(claude)
    url = claude.ok("open_live_stream", {"fps": 30})["url"]
    decoder = Decoder(url)
    until(lambda: len(decoder.numbers) > 60, "two seconds")

    def lags():
        """How many pictures ffmpeg's newest is behind a look taken after it."""
        result = []
        for _ in range(10):
            newest = decoder.numbers[-1]
            result.append(drawn_numbers(look(claude, max_edge=640)[1])[0] - newest)
            time.sleep(0.13)
        return result

    behind = lags()
    check("30 fps: at most 5 pictures behind", max(behind) <= 5, behind)
    print(f"       behind by {behind}")
    steps = [b - a for a, b in zip(decoder.numbers, decoder.numbers[1:])]
    check("always forwards, and most of them arrive", min(steps) >= 0
          and len(set(decoder.numbers)) > 0.8 * (decoder.numbers[-1] - decoder.numbers[0]), steps)
    # A reader that takes a break.
    decoder.process.send_signal(signal.SIGSTOP)
    time.sleep(5)
    decoder.process.send_signal(signal.SIGCONT)
    time.sleep(1.5)
    behind = lags()
    check("after a break of 5 s: up to date again", max(behind) <= 5, behind)
    print(f"       behind by {behind}")

    # Everybody at once: two streams of each tool, and looks in between.
    others = [Reader(claude.ok("open_live_stream", {"fps": 30, "max_edge": 2576})["url"])]
    others += [Reader(codex.ok("open_live_stream", {"fps": 30, "max_edge": 2576})["url"]) for _ in range(2)]
    jobs = [in_background(lambda r=r: [r.status()] + [r.picture() for _ in range(60)]) for r in others]
    jobs += [in_background(lambda: [look(Client(), max_edge=2576) for _ in range(20)]) for _ in range(4)]
    served = all(None not in job.result(60) for job in jobs)
    held = counters()["most_buffers_held"]
    check("however many watch, one capture buffer is held at most", served and held == 1, held)
    for reader in others:
        reader.close()

    debug("user-pause")
    # ffmpeg itself holds back one picture until the next, or its repetition.
    time.sleep(1.5)
    count, last = len(decoder.numbers), decoder.numbers[-1]
    error = claude.error("open_live_stream")
    check("paused: no new stream", error["code"] == "paused", error)
    reader = Reader(url)
    check("nor from an address there is", reader.status() == 409)
    reader.close()
    time.sleep(3.2)
    check("an open one repeats the last picture", set(decoder.numbers[count:]) == {last}
          and 2 <= len(decoder.numbers) - count <= 4, decoder.numbers[count - 3:])
    debug("user-pause")
    until(lambda: decoder.numbers[-1] != last, "the next picture")
    check("nothing from inside the pause", not any(last + 15 < n < last + 85 for n in decoder.numbers), last)

    # What the example does.
    folder = tempfile.mkdtemp()
    offer = claude.ok("open_live_stream")
    example = subprocess.Popen(["/bin/zsh", "-c", offer["example"]], cwd=folder,
                               stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    time.sleep(4)
    debug("user-stop")
    code, errors = decoder.end()
    check("stopping ends ffmpeg without an error", code == 0 and errors == "", (code, errors))
    out, err = example.communicate(timeout=10)
    pictures = sorted(os.listdir(os.path.join(folder, "frames")))
    check("the example writes pictures and ends well", example.returncode == 0 and len(pictures) >= 5
          and err == b"", (example.returncode, len(pictures), err))
    shutil.rmtree(folder)
    until(lambda: state(claude) == "idle", "the end")
    check("no encoder is left after the recording", encoders(0))
    record(claude)
    check("the next recording starts without the symbol", item()["zones"] == [], item())

    # Somebody opens a stream and never reads.
    lazy = Reader(claude.ok("open_live_stream", {"fps": 30, "max_edge": 2576})["url"])
    until(lambda: counters()["encoders"] == 1, "the stream")
    time.sleep(4)
    debug("user-stop")
    until(lambda: state(claude) == "idle", "the end")
    time.sleep(6)
    check("a reader that has stopped reading is hung up on", encoders(0), counters())
    lazy.close()

    record(claude)
    lazy = Reader(claude.ok("open_live_stream", {"fps": 30, "max_edge": 2576})["url"])
    until(lambda: counters()["encoders"] == 1, "the stream")
    time.sleep(4)
    debug("off-and-on?s=0.5")
    time.sleep(2)
    until(reachable, "the port")
    check("switching off ends it too", encoders(0) and item()["zones"] == [] and state(claude) == "recording", counters())
    lazy.close()


def test_ring(app):
    """Stopping and starting goes on with the last ring recording of the same kind."""
    def parked():
        return [d for d in os.listdir(buffer) if os.path.exists(os.path.join(buffer, d, "parked.json"))] \
            if os.path.isdir(buffer) else []

    def settle():
        # What the tests before have parked. The folder belongs to the test build.
        assert f"/{BUNDLE_ID}/" in buffer, buffer
        shutil.rmtree(buffer, ignore_errors=True)

    def run(seconds, save=False):
        cursor = claude.cursor()
        record(claude)
        begun = claude.ok("get_status")["status"].get("ring_buffer", {}).get("filled_s", 0)
        clip = None
        time.sleep(seconds)
        if save:
            debug("user-save")
            clip = wait_for(claude, cursor, "clip.saved")[0]["file"]
        stop(claude)
        return wait_for(claude, cursor, "recording.finished")[0], begun, clip

    def decodes(name, file):
        # In the file's own time base: rounded to whole frames, two that are closer would clash.
        result = subprocess.run(["ffmpeg", "-v", "error", "-i", file["path"], "-fps_mode", "passthrough",
                                 "-enc_time_base:v", "1:90000", "-f", "null", "-"],
                                capture_output=True, text=True)
        check(f"decodes cleanly: {name}", result.returncode == 0 and not result.stderr, result.stderr[:300])
        packets = json.loads(subprocess.run(
            ["ffprobe", "-v", "error", "-select_streams", "v", "-show_entries", "packet=pts,dts",
             "-of", "json", file["path"]], capture_output=True, text=True).stdout)["packets"]
        times = [(int(p["dts"]), int(p["pts"])) for p in packets]
        check(f"times rise: {name}", all(a[0] < b[0] for a, b in zip(times, times[1:]))
              and len({pts for _, pts in times}) == len(times) and all(dts <= pts for dts, pts in times))

    def near(value, wanted, tolerance=1.0):
        return abs(value - wanted) <= tolerance

    app.launch()
    claude = Client()
    settings = {"preset": "small mp4", "ring_buffer_s": 30}
    claude.ok("change_settings", {**settings, "ring_buffer_s": 0})
    file = run(3.5)[0]["file"]
    folder = os.path.dirname(file["path"])
    buffer = os.path.join(folder, ".screc-buffer")
    settle()
    run(3.5)
    check("without a ring nothing stays", parked() == [], parked())

    claude.ok("change_settings", settings)
    first, begun, _ = run(4)
    one = first["file"]
    check("the first ring recording starts empty", begun < 1.5 and near(one["duration_s"], 4), (begun, one))
    check("its footage stays", len(parked()) == 1)
    again, begun, clip = run(4, save=True)
    two = again["file"]
    check("the next one starts with it", begun >= one["duration_s"] - 0.2, (begun, one))
    check("and takes its place", two["path"] == one["path"] and two["file_id"] != one["file_id"]
          and again["recording_id"] != first["recording_id"], (one, two))
    check("with both in it", near(two["duration_s"], one["duration_s"] + 4, 1.5), (one, two))
    check("a clip saved meanwhile is a file of its own",
          clip["path"] != two["path"] and os.path.exists(clip["path"]), clip)
    files = claude.ok("list_recordings", {"limit": 50})["files"]
    check("listed once, on top", files[0]["file_id"] == two["file_id"]
          and [f["path"] for f in files].count(two["path"]) == 1, files[:3])
    probe(two, "two recordings in one", "h264")
    decodes("two recordings in one", two)
    decodes("the clip", clip)
    menu = item()["menu"]
    row = menu.index("Recent Recordings") + 1
    top, _, name = menu[row].partition("\n")
    check("the menu says what it is, and the name below", name == two["name"] and "Display" in top
          and "last 30 s" in top and "×" in top, menu[row])
    check("all rows have two lines", all("\n" in title for title in menu[row:row + 4]), menu[row:row + 4])
    until(lambda: claude.ok("get_status")["status"]["state"] == "idle", "the end")

    app.quit()
    app.launch()
    claude = Client()
    three = run(3.5)[0]["file"]
    check("goes on after a relaunch", three["path"] == one["path"]
          and three["duration_s"] > two["duration_s"] + 2.5, (two, three))
    before = hashlib.sha256(open(three["path"], "rb").read()).digest()
    short = run(0.7)[0]
    check("a slip of the hand leaves it alone", short["outcome"] == "discarded" and len(parked()) == 1
          and hashlib.sha256(open(three["path"], "rb").read()).digest() == before, short)

    before = hashlib.sha256(open(three["path"], "rb").read()).digest()
    cursor = claude.cursor()
    started = claude.ok("start_recording", {"mode": "display"})
    until(lambda: state(claude) == "recording", "the agent's recording")
    begun = claude.ok("get_status")["status"]["ring_buffer"]["filled_s"]
    time.sleep(3.5)
    claude.ok("control_recording", {"action": "stop", "recording_id": started["recording_id"]})
    theirs = wait_for(claude, cursor, "recording.finished")[0]["file"]
    until(lambda: state(claude) == "idle", "the end")
    check("an agent's recording leaves the user's alone", begun < 1.5 and theirs["path"] != three["path"]
          and hashlib.sha256(open(three["path"], "rb").read()).digest() == before, (begun, theirs))
    kept = [d for d in parked() if theirs["name"] in
                     open(os.path.join(buffer, d, "parked.json")).read().replace("\\/", "/")]
    check("and could be gone on with itself", len(kept) == 1 and len(parked()) == 2, parked())
    os.remove(theirs["path"])

    claude.ok("change_settings", {**settings, "fps": 24})
    other = run(3.5)[0]["file"]
    check("other settings make another file", other["path"] != one["path"] and near(other["duration_s"], 3.5)
          and len(parked()) == 2, other)
    claude.ok("change_settings", settings)
    four = run(3.5)[0]["file"]
    check("the most recent one of a kind counts", four["path"] == one["path"]
          and four["duration_s"] > three["duration_s"] + 2.5, (three, four))

    before = hashlib.sha256(open(four["path"], "rb").read()).digest()
    names = set(os.listdir(folder))
    record(claude)
    time.sleep(6)
    os.kill(app.pids()[0], signal.SIGKILL)
    until(lambda: not app.pids(), "the app to be gone")
    app.launch()
    claude = Client()
    until(lambda: set(os.listdir(folder)) - names, "the recovered file")
    time.sleep(1)
    new = set(os.listdir(folder)) - names
    check("a crash: the new part is recovered, the old file untouched", len(new) == 1
          and hashlib.sha256(open(four["path"], "rb").read()).digest() == before, new)
    row = item()["menu"]
    check("and marked", "recovered" in row[row.index("Recent Recordings") + 1], row)

    five = run(3.5)[0]["file"]
    os.remove(five["path"])
    item()  # Looks at the files, like opening the menu.
    left = [json.load(open(os.path.join(buffer, d, "parked.json")))["file"]["path"] for d in parked()]
    check("a deleted file takes its footage with it", five["path"] not in left, left)
    six = run(3.5)[0]["file"]
    check("and the next one starts empty", near(six["duration_s"], 3.5), six)
    cursor = claude.cursor()
    record(claude)
    time.sleep(1.5)
    os.remove(six["path"])
    item()
    time.sleep(2.5)
    stop(claude)
    seven = wait_for(claude, cursor, "recording.finished")[0]["file"]
    check("deleted while it goes on: gone from the new one, too", near(seven["duration_s"], 4), seven)
    os.rename(seven["path"], seven["path"][:-4] + "-kept.mp4")
    eight = run(3.5)[0]["file"]
    check("a renamed file is left alone", near(eight["duration_s"], 3.5)
          and os.path.exists(seven["path"][:-4] + "-kept.mp4"), eight)

    claude.ok("change_settings", {"preset": "GIF Small", "ring_buffer_s": 30})
    gif = run(3.5)[0]["file"]
    more = run(3.5)[0]["file"]
    check("GIFs grow, too", gif["format"] == "gif" and more["path"] == gif["path"]
          and more["duration_s"] > gif["duration_s"] + 2.5, (gif, more))
    check("no more than three kinds stay", len(parked()) <= 3, parked())
    claude.ok("change_settings", {"preset": "small mp4", "ring_buffer_s": 0})
    app.quit()
    settle()


TESTS = {"off": test_off, "access": test_access, "protocol": test_protocol,
         "switching": test_switching, "reading": test_reading, "waiting": test_waiting,
         "control": test_control, "targets": test_targets, "downloads": test_downloads,
         "cards": test_cards, "setup": test_setup, "frames": test_frames, "item": test_item,
         "live": test_live, "stream": test_stream, "disconnect": test_disconnect,
         "foreign": test_foreign, "ring": test_ring}


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("app")
    parser.add_argument("--only", help="comma-separated: " + ", ".join(TESTS))
    options = parser.parse_args()
    app = App(options.app)
    app.quit()
    if reachable():
        sys.exit(f"Something else is using port {PORT}.")
    for name in options.only.split(",") if options.only else TESTS:
        print(f"-- {name}", flush=True)
        try:
            TESTS[name](app)
        except Exception as error:  # noqa: BLE001 - reported, and the next test still runs
            check(f"{name} ran to its end", False, f"{type(error).__name__}: {error}")
        finally:
            app.quit()
    check("nothing is left listening", not reachable())
    print(f"\n{checks - len(failures)} of {checks} checks passed")
    for name in failures:
        print(f"  failed: {name}")
    sys.exit(1 if failures else 0)


if __name__ == "__main__":
    main()
