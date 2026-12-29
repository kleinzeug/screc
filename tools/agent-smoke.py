#!/usr/bin/env python3
"""Drives the agent interface of a test build from outside, like a client.

    tools/agent-smoke.py path/to/agenttest.app [--only access,waiting]

The app must be a sandboxed Debug build with its own bundle identifier; how to
make one is described in plans/agent-interface.md. The script refuses anything
else, starts the app itself with synthetic pictures, and ends it by process ID.
Standard library only.
"""
import argparse
import concurrent.futures
import hashlib
import http.client
import json
import os
import plistlib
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
             "change_settings", "list_recordings", "wait_for_event", "show_card"]
    check("in the documented order", names == [n for n in order if n in names], names)
    read_only = {"get_status", "list_targets", "list_recordings", "wait_for_event"}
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
            check("the frontmost app is still the same", frontmost() == front)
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
    wait = in_background(codex.error, "wait_for_event", {}, timeout=30)
    until(lambda: counters()["waits"] == 1, "the wait")
    debug("revoke?tool=codex")
    check("disconnecting ends the wait", wait.result(5)["code"] == "disconnected")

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
TESTS = {"off": test_off, "access": test_access, "protocol": test_protocol,
         "switching": test_switching, "reading": test_reading, "waiting": test_waiting,
         "control": test_control, "targets": test_targets, "downloads": test_downloads,
         "cards": test_cards, "setup": test_setup}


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
