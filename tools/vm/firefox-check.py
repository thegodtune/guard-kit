#!/usr/bin/python3
"""Drive the real, installed Firefox (headless) through its Marionette remote
protocol, as the normal user, and print what it actually does:

  POLICIES <names of the enterprise policies Firefox has active>
  URL <url> -> <final document URI, or the error page it reached>

  firefox-check.py PROFILE_DIR FIREFOX [ARG...]

Used by tools/vm-test.sh; no extra packages needed (plain sockets + JSON).
"""

import json
import os
import socket
import subprocess
import sys
import time

PORT = 2828
URLS = ["https://www.torproject.org/", "https://pornhub.com/", "https://croxyproxy.com/", "https://example.com/"]


class Marionette:
    def __init__(self):
        for _ in range(120):
            try:
                self.s = socket.create_connection(("127.0.0.1", PORT), timeout=120)
                break
            except OSError:
                time.sleep(1)
        else:
            raise SystemExit("Marionette never came up")
        self.buf = b""
        self.id = 0
        self._read()  # handshake

    def _read(self):
        while b":" not in self.buf:
            self.buf += self.s.recv(65536)
        n, rest = self.buf.split(b":", 1)
        n = int(n)
        while len(rest) < n:
            rest += self.s.recv(65536)
        self.buf = rest[n:]
        return json.loads(rest[:n])

    def call(self, name, params=None):
        self.id += 1
        msg = json.dumps([0, self.id, name, params or {}]).encode()
        self.s.sendall(str(len(msg)).encode() + b":" + msg)
        while True:
            r = self._read()
            if r[0] == 1 and r[1] == self.id:
                return r[2], r[3]  # error, result


def main():
    profile, firefox = sys.argv[1], sys.argv[2:]
    os.makedirs(profile, exist_ok=True)
    with open(os.path.join(profile, "user.js"), "w") as f:
        f.write(f'user_pref("marionette.port", {PORT});\n'
                'user_pref("browser.shell.checkDefaultBrowser", false);\n')
    p = subprocess.Popen(firefox + ["--headless", "--marionette", "-remote-allow-system-access", "--no-remote", "--profile", profile],
                         stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    try:
        m = Marionette()
        err, _ = m.call("WebDriver:NewSession", {"capabilities": {"alwaysMatch": {
            "timeouts": {"pageLoad": 45000, "script": 15000}, "pageLoadStrategy": "normal"}}})
        if err:
            raise SystemExit(f"NewSession: {err}")
        m.call("Marionette:SetContext", {"value": "chrome"})
        # Newer Firefox runs privileged scripts only in a browser window's scope.
        _, handles = m.call("WebDriver:GetChromeWindowHandles")
        handles = handles if isinstance(handles, list) else (handles or {}).get("value", [])
        if handles:
            m.call("WebDriver:SwitchToWindow", {"handle": handles[0]})
        err, res = m.call("WebDriver:ExecuteScript", {
            "script": "return [Services.policies.status, Object.keys(Services.policies.getActivePolicies() || {})]",
            "args": []})
        if err:
            print("POLICIES error", err.get("message", "")[:200], flush=True)
        status, names = (res or {}).get("value", [0, []])
        print("POLICIES", flush=True, end=" ")
        print("active" if status == 1 else f"status={status}", " ".join(sorted(names)))
        m.call("Marionette:SetContext", {"value": "content"})
        for url in URLS:
            err, _ = m.call("WebDriver:Navigate", {"url": url})
            if err:
                print("URL", url, "->", err.get("message", "").split("\n")[0], flush=True)
                continue
            _, res = m.call("WebDriver:ExecuteScript", {"script": "return document.documentURI + ' | ' + document.title", "args": []})
            print("URL", url, "->", (res or {}).get("value"), flush=True)
        m.call("WebDriver:DeleteSession")
    finally:
        p.terminate()
        try:
            p.wait(20)
        except subprocess.TimeoutExpired:
            p.kill()


if __name__ == "__main__":
    main()
