#!/usr/bin/env python3
"""Exercise the packaged stdio server against an isolated synthetic library."""
import argparse
import json
import os
from pathlib import Path
import selectors
import subprocess
import tempfile
import time
import uuid


class MCPClient:
    def __init__(self, command):
        self.process = subprocess.Popen(command, stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                                        stderr=subprocess.PIPE, bufsize=0)
        self.selector = selectors.DefaultSelector()
        self.selector.register(self.process.stdout, selectors.EVENT_READ)
        self.selector.register(self.process.stderr, selectors.EVENT_READ)
        self.buffer = b""
        self.next_id = 0

    def notify(self, method, params=None, request_id=None):
        value = {"jsonrpc": "2.0", "method": method}
        if params is not None:
            value["params"] = params
        if request_id is not None:
            value["id"] = request_id
        self.process.stdin.write((json.dumps(value) + "\n").encode())
        self.process.stdin.flush()

    def request(self, method, params):
        self.next_id += 1
        request_id = self.next_id
        self.notify(method, params, request_id)
        deadline = time.monotonic() + 25
        while time.monotonic() < deadline:
            for key, _ in self.selector.select(timeout=1):
                data = os.read(key.fileobj.fileno(), 65536)
                if not data:
                    self.selector.unregister(key.fileobj)
                    continue
                if key.fileobj is self.process.stderr:
                    continue
                self.buffer += data
                while b"\n" in self.buffer:
                    line, self.buffer = self.buffer.split(b"\n", 1)
                    if not line.strip():
                        continue
                    response = json.loads(line)
                    if response.get("id") == request_id:
                        if "error" in response:
                            raise RuntimeError(response["error"])
                        return response["result"]
            if self.process.poll() is not None:
                raise RuntimeError("MCP process exited: " + str(self.process.returncode))
        raise TimeoutError("MCP request timed out: " + method)

    def initialize(self):
        result = self.request("initialize", {
            "protocolVersion": "2025-11-25",
            "clientInfo": {"name": "jottie-codex-compatibility-test", "version": "1.0"},
            "capabilities": {"experimental": {"codex": {"toolSearch": True}},
                             "elicitation": {"form": {}, "url": {}}}})
        self.notify("notifications/initialized")
        return result

    def call(self, name, arguments):
        result = self.request("tools/call", {"name": name, "arguments": arguments})
        if result.get("isError"):
            raise RuntimeError(result["content"])
        return json.loads(next(item["text"] for item in result["content"] if item["type"] == "text"))

    def close(self):
        if self.process.poll() is None:
            self.process.terminate()
        try:
            self.process.wait(timeout=5)
        except subprocess.TimeoutExpired:
            self.process.kill()
            self.process.wait()
        self.selector.close()


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("executable")
    options = parser.parse_args()
    with tempfile.TemporaryDirectory(prefix="jottie-mcp-smoke-") as root:
        Path(root, "settings.json").write_text(json.dumps({"selectedCalendarIDs": ["synthetic-calendar"]}))
        client = MCPClient([options.executable, "mcp", "serve", "--library", root, "--allow-writes"])
        try:
            assert client.initialize()["serverInfo"]["name"] == "Jottie"
            names = {tool["name"] for tool in client.request("tools/list", {})["tools"]}
            assert {"import_transcript", "replace_transcript", "set_meeting_calendar"} <= names
            assert client.request("ping", {}) == {}
            args = {"requestID": str(uuid.uuid4()), "title": "Synthetic second meeting",
                    "startedAt": "2026-11-12T15:00:00Z", "timestampOffsetSeconds": -1800,
                    "markdown": "[30:42] Alex: Synthetic planning.\n\n[31:00] Sam: Agreed."}
            imported = client.call("import_transcript", args)
            assert client.call("import_transcript", args)["meetingID"] == imported["meetingID"]
            read = client.call("get_meeting", {"meetingID": imported["meetingID"]})
            transcript = client.call("get_transcript", {"meetingID": imported["meetingID"], "limit": 1})
            assert transcript["segments"][0]["startMS"] == 42000
            assert transcript["nextCursor"] == "1"
            client.call("replace_transcript", {"meetingID": imported["meetingID"],
                        "expectedRevision": read["meetingRevision"], "markdown": "[0:13] Alex: Corrected synthetic planning."})
            original = client.call("get_transcript", {"meetingID": imported["meetingID"], "view": "original"})
            assert len(original["segments"]) == 2
            assert len(client.call("search_meetings", {"query": "Corrected"})["meetings"]) == 1
            latest = client.call("get_meeting", {"meetingID": imported["meetingID"]})
            client.call("set_meeting_calendar", {"meetingID": imported["meetingID"], "expectedRevision": latest["meetingRevision"],
                "alignTitleAndStart": True, "calendarEvent": {"id": "synthetic-event", "calendarID": "synthetic-calendar", "calendarTitle": "Test calendar",
                "title": "Synthetic invitation", "start": "2026-11-12T15:00:00Z", "end": "2026-11-12T16:00:00Z", "invitees": ["Alex"]}})
            attached = client.call("get_meeting", {"meetingID": imported["meetingID"]})
            assert attached["calendarContext"]["id"] == "synthetic-event"
            assert attached["participants"] == ["Alex"]
            print("PASS: structured handshake, ping, write tools, import/retry, timestamp offset, pagination, replacement, original retention, calendar snapshot and search")
        finally:
            client.close()
        reader = MCPClient([options.executable, "mcp", "serve", "--library", root])
        try:
            reader.initialize()
            assert "replace_transcript" not in {tool["name"] for tool in reader.request("tools/list", {})["tools"]}
            print("PASS: default connection remains read-only")
        finally:
            reader.close()


if __name__ == "__main__":
    main()
