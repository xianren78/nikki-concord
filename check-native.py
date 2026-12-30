"""Exercise the built OpenWrt binary with only loopback endpoints and a temporary home."""
import http.client
import json
import os
from pathlib import Path
import secrets
import socket
import ssl
import subprocess
import sys
import tempfile
import time


def api(method, path, data=None, auth=True, expected=200, tls=False):
    if tls:
        context = ssl.create_default_context(cafile=str(root / "controller.pem"))
        client = http.client.HTTPSConnection("127.0.0.1", tls_port, timeout=4, context=context)
    else:
        client = http.client.HTTPConnection("127.0.0.1", port, timeout=4)
    headers = {"Content-Type": "application/json"}
    if auth:
        headers["Authorization"] = "Bearer " + secret
    try:
        client.request(method, path, None if data is None else json.dumps(data), headers)
        response = client.getresponse()
        body = response.read()
        if response.status != expected:
            raise RuntimeError((method, path, response.status, body[:300]))
        return body
    finally:
        client.close()


def local(path, payload=None):
    args = ["curl", "--noproxy", "*", "-fsS", "--max-time", "20", "--unix-socket", str(sock)]
    if payload is not None:
        args += ["-X", "PUT", "-H", "Content-Type: application/json", "-d", json.dumps(payload)]
    return subprocess.check_output(args + ["http://localhost" + path])


def check_native_selection():
    assert json.loads(api("GET", "/proxies/G"))["now"] == "REJECT"
    assert json.loads((home / "selected.bin").read_text())["G"] == "REJECT"
    assert not (root / "selections.json").exists()


def check_conflicts():
    original = (home / "config.yaml").read_bytes()
    with socket.socket() as tcp, socket.socket(type=socket.SOCK_DGRAM) as udp:
        tcp.bind(("127.0.0.1", 0))
        tcp.listen()
        udp.bind(("127.0.0.1", 0))
        busy = tcp.getsockname()[1]
        dns = udp.getsockname()[1]
        api("PATCH", "/configs", {"mixed-port": busy}, expected=400)
        for extra in [f"mixed-port: {busy}\n",
                      f"dns:\n  enable: true\n  listen: 127.0.0.1:{dns}\n  nameserver: [1.1.1.1]\n"]:
            api("PUT", "/configs?force=true", {"payload": extra + config.read_text()}, expected=400)
            assert (home / "config.yaml").read_bytes() == original
            check_native_selection()
            health = json.loads(local("/health?activation=1"))
            assert health["currentProfile"] and not health["serviceFault"], health
    # The same port must work after the blocker is removed.
    api("PATCH", "/configs", {"mixed-port": busy}, expected=204)
    with socket.create_connection(("127.0.0.1", busy), timeout=3):
        pass
    print("PASS rejected occupied proxy and DNS ports, preserved profile and reused released port")


def check(second, tls=False):
    proc = subprocess.Popen([exe, "run", "-d", home, "-c", config], env=env)
    try:
        for _ in range(150):
            if proc.poll() is not None:
                raise RuntimeError("Concord exited before API startup")
            if sock.exists():
                try:
                    api("GET", "/proxies/G")
                    break
                except OSError:
                    pass
            time.sleep(.1)
        else:
            raise RuntimeError("controller did not start")
        api("GET", "/proxies/G", auth=False, expected=401)
        assert api("GET", "/ui/", auth=False) == b"native-panel"
        health = json.loads(local("/health?activation=1"))
        assert health["currentProfile"] and not health["serviceFault"], health
        if tls:
            api("GET", "/proxies/G", auth=False, expected=401, tls=True)
            assert json.loads(api("GET", "/proxies/G", tls=True))["now"] == "REJECT"
            assert api("GET", "/ui/", auth=False, tls=True) == b"native-panel"
        if not second:
            api("PUT", "/proxies/G", {"name": "REJECT"}, expected=204)
            check_native_selection()
            check_conflicts()
            local("/configs", {"payload": config.read_text()})
            health = json.loads(local("/health?activation=1"))
            assert health["currentProfile"] and not health["serviceFault"], health
        check_native_selection()
    finally:
        if proc.poll() is None:
            proc.terminate()
        try:
            proc.wait(timeout=12)
        except subprocess.TimeoutExpired:
            proc.kill()
            proc.wait()
            raise


exe = str(Path(sys.argv[1]).resolve())
with tempfile.TemporaryDirectory() as tmp:
    root = Path(tmp).resolve()
    home, ui = root / "core", root / "panel"
    home.mkdir()
    ui.mkdir()
    (ui / "index.html").write_bytes(b"native-panel")
    with socket.socket() as s:
        s.bind(("127.0.0.1", 0))
        port = s.getsockname()[1]
    addr = f"127.0.0.1:{port}"
    secret = secrets.token_hex(16)
    config = root / ".profile/core/config.yaml"
    config.parent.mkdir(parents=True)
    config.write_text(f"""external-controller: "{addr}"
secret: "{secret}"
profile: {{store-selected: true}}
proxy-groups:
  - {{name: G, type: select, proxies: [DIRECT, REJECT]}}
rules: [ "MATCH,G" ]
""")
    settings = root / "controller.json"
    settings.write_text(json.dumps(dict(Listen=addr, TLSListen="", Secret=secret, Certificate="",
        Key="", DashboardURL="", DashboardName="", DashboardRoot=str(ui), Home=str(root),
        StoreSelected=True)))
    sock = root / "status.sock"
    env = dict(os.environ, NIKKIC_CONTROLLER_CONFIG=str(settings), NIKKIC_STATUS_SOCKET=str(sock))
    subprocess.run([exe, "--check-openwrt-controller", settings], check=True)
    result = subprocess.check_output([exe, "-t", "-c", config, "--home", home])
    assert "warnings" in json.loads(result)
    check(False)
    check(True)
    with socket.socket() as s:
        s.bind(("127.0.0.1", 0))
        tls_port = s.getsockname()[1]
        if tls_port == port:
            with socket.socket() as other:
                other.bind(("127.0.0.1", 0))
                tls_port = other.getsockname()[1]
    subprocess.run(["openssl", "req", "-x509", "-newkey", "rsa:2048", "-nodes",
                    "-days", "1", "-subj", "/CN=localhost", "-addext", "subjectAltName=IP:127.0.0.1",
                    "-keyout", "controller.key", "-out", "controller.pem"],
                   cwd=root, check=True, stderr=subprocess.PIPE)
    cfg = json.loads(settings.read_text())
    cfg.update(TLSListen=f"127.0.0.1:{tls_port}", Certificate="controller.pem", Key="controller.key")
    settings.write_text(json.dumps(cfg))
    subprocess.run([exe, "--check-openwrt-controller", settings], check=True)
    check(True, tls=True)
    print("PASS native HTTP/HTTPS, authentication, UI, activation, reload and saved selection")
