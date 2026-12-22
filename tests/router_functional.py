"""Hermetic functional test of tools/router.py (run by tests/router.sh).

The real router runs as a subprocess against in-process fakes: a
llama-server router (one instance server per loaded model, for /slots),
a Basalt server, a fake nvidia-smi reading the fakes' memory, and a
fake /proc attributing each fake process to its unit. No GPU, no
network beyond loopback, no root.
"""

import http.client
import json
import os
import socket
import subprocess
import sys
import tempfile
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

HERE = os.path.dirname(os.path.abspath(__file__))
ROUTER = os.path.join(HERE, "..", "tools", "router.py")
WORK = tempfile.mkdtemp(prefix="llm-router-test-")
STATE = os.path.join(WORK, "gpu.json")
PROC = os.path.join(WORK, "proc")
TOTAL = 24000  # MiB on the fake card

lock = threading.RLock()
gpu = {"procs": {}}  # pid -> MiB
next_pid = [1000]


def write_gpu():
    with lock:
        used = sum(gpu["procs"].values())
        doc = {"free": TOTAL - used, "procs": gpu["procs"]}
    tmp = STATE + ".tmp"
    with open(tmp, "w") as f:
        json.dump(doc, f)
    os.replace(tmp, STATE)


def spawn(unit, mib, args):
    with lock:
        pid = next_pid[0]
        next_pid[0] += 1
        gpu["procs"][str(pid)] = mib
    d = os.path.join(PROC, str(pid))
    os.makedirs(d, exist_ok=True)
    with open(os.path.join(d, "cgroup"), "w") as f:
        f.write(f"0::/system.slice/{unit}\n")
    with open(os.path.join(d, "cmdline"), "wb") as f:
        f.write(b"\0".join(a.encode() for a in args) + b"\0")
    write_gpu()
    return pid


def kill(pid):
    with lock:
        gpu["procs"].pop(str(pid), None)
    write_gpu()


def free_mib():
    with lock:
        return TOTAL - sum(gpu["procs"].values())


def free_port():
    s = socket.socket()
    s.bind(("127.0.0.1", 0))
    port = s.getsockname()[1]
    s.close()
    return port


def serve(handler_cls):
    srv = ThreadingHTTPServer(("127.0.0.1", 0), handler_cls)
    srv.daemon_threads = True
    threading.Thread(target=srv.serve_forever, daemon=True).start()
    return srv


class JsonHandler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, *a):
        pass

    def body(self):
        n = int(self.headers.get("Content-Length") or 0)
        raw = self.rfile.read(n) if n else b""
        return json.loads(raw) if raw else {}

    def send_json(self, code, doc):
        raw = json.dumps(doc).encode()
        self.send_response(code)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(raw)))
        self.end_headers()
        self.wfile.write(raw)

    def generate(self, model, req, busy_flag):
        """A completion: SSE chunks when streaming, else one JSON body."""
        delay = float(req.get("delay", 0))
        busy_flag(True)
        try:
            if req.get("stream"):
                self.send_response(200)
                self.send_header("Content-Type", "text/event-stream")
                self.send_header("Transfer-Encoding", "chunked")
                self.end_headers()
                for i in range(3):
                    time.sleep(delay / 3)
                    chunk = f"data: {json.dumps({'model': model, 'i': i})}\n\n".encode()
                    self.wfile.write(b"%x\r\n%s\r\n" % (len(chunk), chunk))
                    self.wfile.flush()
                self.wfile.write(b"0\r\n\r\n")
            else:
                time.sleep(delay)
                self.send_json(200, {"model": model, "choices": [{"message": {"content": f"hello from {model}"}}]})
        finally:
            busy_flag(False)


# ── fake llama-server router ──


class Llama:
    def __init__(self, sizes):
        self.models = {n: {"status": "unloaded", "size": s, "busy": False, "pid": None, "inst": None} for n, s in sizes.items()}
        self.loads = []

    def load(self, name, wait=False):
        m = self.models[name]
        with lock:
            if m["status"] != "unloaded":
                return True
            if free_mib() < m["size"]:
                return False
            m["status"] = "loading"
        self.loads.append(name)

        def finish():
            time.sleep(0.3)
            fake = self

            class Inst(JsonHandler):
                def do_GET(self):
                    self.send_json(200, [{"id": 0, "is_processing": fake.models[name]["busy"]}])

            inst = serve(Inst)
            m["inst"] = inst
            m["pid"] = spawn("llama-cpp.service", m["size"], ["llama-server", "--port", str(inst.server_port)])
            m["status"] = "loaded"

        if wait:
            finish()
        else:
            threading.Thread(target=finish, daemon=True).start()
        return True

    def unload(self, name):
        m = self.models[name]
        if m["status"] != "loaded":
            return
        kill(m["pid"])
        m["inst"].shutdown()
        m.update(status="unloaded", pid=None, inst=None)

    def handler(self):
        fake = self

        class H(JsonHandler):
            def do_GET(self):
                data = []
                for n, m in fake.models.items():
                    args = ["llama-server", "--port", str(m["inst"].server_port) if m["inst"] else "0"]
                    # router mode: context_length is the trained length, never the window
                    data.append({"id": n, "status": {"value": m["status"], "args": args}, "context_length": 1048576,
                                 "architecture": {"input_modalities": ["text", "image"] if n == "a" else ["text"],
                                                  "output_modalities": ["text"]}})
                self.send_json(200, {"object": "list", "data": data})

            def do_POST(self):
                req = self.body()
                name = req.get("model")
                if self.path == "/models/load":
                    return self.send_json(200 if fake.load(name) else 500, {"success": True})
                if self.path == "/models/unload":
                    fake.unload(name)
                    return self.send_json(200, {"success": True})
                # a request through the router names the model and loads it
                m = fake.models[name]
                if m["status"] == "unloaded" and not fake.load(name, wait=True):
                    return self.send_json(500, {"error": "out of memory"})
                while m["status"] == "loading":
                    time.sleep(0.05)
                self.generate(name, req, lambda b: m.__setitem__("busy", b))

        return H


# ── fake Basalt ──


class Basalt:
    def __init__(self, sizes):
        self.sizes = sizes
        self.loaded = None
        self.pid = None
        self.in_flight = 0

    def load(self, name):
        with lock:
            if self.loaded == name:
                return True
            if self.loaded:
                self.unload()
            if free_mib() < self.sizes[name]:
                return False
            self.loaded = name
            self.pid = spawn("basalt.service", self.sizes[name], ["basalt", "--serve"])
        return True

    def unload(self):
        if self.loaded:
            kill(self.pid)
            self.loaded = self.pid = None

    def handler(self):
        fake = self

        class H(JsonHandler):
            def do_GET(self):
                if self.path == "/v1/models":
                    data = [{"id": n, "status": {"value": "loaded" if fake.loaded == n else "unloaded"},
                             "meta": {"n_ctx": 65536}, "context_length": 65536,
                             "architecture": {"input_modalities": ["text", "image"], "output_modalities": ["text"]}}
                            for n in fake.sizes]
                    return self.send_json(200, {"object": "list", "data": data})
                if self.path == "/v1/status":
                    return self.send_json(200, {"activity": {"in_flight": fake.in_flight}, "loading": False, "asleep": False})
                self.send_json(404, {})

            def do_POST(self):
                req = self.body()
                if self.path == "/v1/load":
                    return self.send_json(200 if fake.load(req["model"]) else 503, {"status": "loaded"})
                if self.path == "/unload":
                    if fake.in_flight:
                        return self.send_json(409, {"status": "busy"})
                    fake.unload()
                    return self.send_json(200, {"status": "unloaded"})
                name = req.get("model")
                if not fake.load(name):
                    return self.send_json(503, {"error": "no room"})

                def busy(b):
                    fake.in_flight += 1 if b else -1

                self.generate(name, req, busy)

        return H


# ── harness ──

failures = []


def ok(cond, what):
    if cond:
        print(f"ok: {what}")
    else:
        print(f"FAIL: {what}")
        failures.append(what)


def call(port, method, path, body=None, timeout=30):
    conn = http.client.HTTPConnection("127.0.0.1", port, timeout=timeout)
    try:
        data = None if body is None else json.dumps(body).encode()
        conn.request(method, path, body=data, headers={"Content-Type": "application/json"} if data else {})
        r = conn.getresponse()
        raw = r.read()
        try:
            doc = json.loads(raw)
        except ValueError:
            doc = raw
        return r.status, doc, dict(r.getheaders())
    finally:
        conn.close()


def chat(port, model, **kw):
    return call(port, "POST", "/v1/chat/completions", {"model": model, "messages": [], **kw})


def burst(port, proc):
    """A burst of clients while the router can't accept: the kernel queues
    them up to the listen backlog, and every one is served once it can."""
    import signal
    import socket

    proc.send_signal(signal.SIGSTOP)
    socks, refused = [], 0
    try:
        for _ in range(64):
            s = socket.socket()
            s.settimeout(0.5)
            try:
                s.connect(("127.0.0.1", port))
                s.sendall(b"GET /health HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n")
                socks.append(s)
            except OSError:
                refused += 1
                s.close()
    finally:
        proc.send_signal(signal.SIGCONT)
    served = 0
    for s in socks:
        s.settimeout(10)
        try:
            served += s.recv(64).startswith(b"HTTP/1.")
        except OSError:
            pass
        s.close()
    ok(refused == 0 and served == 64, f"a burst of 64 clients queues and is served ({served} served, {refused} refused)")


def main():
    os.makedirs(PROC)
    write_gpu()
    smi = os.path.join(WORK, "nvidia-smi")
    with open(smi, "w") as f:
        f.write(f"""#!{sys.executable}
import json, sys
s = json.load(open({STATE!r}))
q = [a for a in sys.argv if a.startswith("--query")][0]
if q == "--query-gpu=memory.free":
    print(s["free"])
else:
    for pid, mib in s["procs"].items():
        print(f"{{pid}}, {{mib}}")
""")
    os.chmod(smi, 0o755)

    llama = Llama({"a": 6000, "a-solo": 6000, "b": 6000, "c": 6000, "big": 9000, "d": 6000, "wide": 9000, "solo": 3000, "huge": 2000})
    basalt = Basalt({"pack": 8000})
    lsrv, bsrv = serve(llama.handler()), serve(basalt.handler())

    weights_dir = os.path.join(WORK, "weights")
    os.makedirs(weights_dir)

    def weights(key, mib):
        path = os.path.join(weights_dir, key)
        with open(path, "wb") as f:
            f.truncate(mib * 1024 * 1024)  # sparse: the size without the bytes
        return [path]

    def model(provider, key, **kw):
        spec = {"provider": provider, "names": kw.pop("names"), "needMiB": None, "onLoad": "make-room", "priority": 0,
                "whenSameWeights": "swap", "weightsKey": key, "settingsHash": key + "-s",
                "weightsPaths": weights(key, kw.pop("diskMiB", 6000))}
        spec.update(kw)
        return spec

    port = free_port()
    cfg = {
        "host": "127.0.0.1", "port": port, "gpu": 0, "marginMiB": 100, "loadTimeoutSeconds": 4,
        "apiKeyFile": None, "stateDir": os.path.join(WORK, "state"),
        "providers": {
            "llama-cpp": {"url": f"http://127.0.0.1:{lsrv.server_port}", "unit": "llama-cpp.service"},
            "basalt": {"url": f"http://127.0.0.1:{bsrv.server_port}", "unit": "basalt.service"},
        },
        "models": {
            "a": model("llama-cpp", "wa", names=["a", "alpha", "router-a"], needMiB=6000, slotContext=32768),
            "a-solo": model("llama-cpp", "wa", names=["a-solo"], needMiB=6000, settingsHash="wa-solo"),
            "b": model("llama-cpp", "wb", names=["b"], needMiB=6000),
            "c": model("llama-cpp", "wc", names=["c"]),
            "big": model("llama-cpp", "wbig", names=["big"], needMiB=30000),
            "pack": model("basalt", "wp", names=["pack"], needMiB=8000),
            "d": model("llama-cpp", "wd", names=["d"], needMiB=6000, priority=5),
            "wide": model("llama-cpp", "ww", names=["wide"], needMiB=20000),
            "solo": model("llama-cpp", "ws", names=["solo"], needMiB=3000, onLoad="clear-all"),
            # never loaded, no hint: its need is its weights' size on disk
            "huge": model("llama-cpp", "wh", names=["huge"], diskMiB=30000),
        },
    }
    cfg_path = os.path.join(WORK, "router.json")
    with open(cfg_path, "w") as f:
        json.dump(cfg, f)
    env = dict(os.environ, LLM_ROUTER_NVIDIA_SMI=smi, LLM_ROUTER_PROC=PROC)
    log = open(os.path.join(WORK, "router.log"), "w")
    proc = subprocess.Popen([sys.executable, ROUTER, "--config", cfg_path], env=env, stdout=log, stderr=subprocess.STDOUT)
    try:
        for _ in range(100):
            try:
                if call(port, "GET", "/health", timeout=1)[0] == 200:
                    break
            except OSError:
                time.sleep(0.1)
        run(port, llama, basalt, bsrv, cfg)
        burst(port, proc)
    finally:
        proc.terminate()
        proc.wait()
        log.close()
    if failures:
        print(open(os.path.join(WORK, "router.log")).read(), file=sys.stderr)
        sys.exit(f"{len(failures)} failed")
    print("ROUTER FUNCTIONAL TEST PASSED")


def run(port, llama, basalt, bsrv, cfg):
    # routing, names, errors
    code, doc, _ = chat(port, "a")
    ok(code == 200 and doc["choices"][0]["message"]["content"] == "hello from a", "routes by model, loads a cold model first")
    ok(chat(port, "alpha")[0] == 200 and chat(port, "router-a")[0] == 200, "native and router aliases route")
    code, doc, _ = chat(port, "nope")
    ok(code == 404 and "known" in doc["error"]["message"], "unknown model: 404 naming the known ones")
    ok(call(port, "POST", "/v1/chat/completions", {"messages": []})[0] == 400, "no model: 400")
    ok(call(port, "POST", "/v1/unknown", {"model": "a"})[0] == 404, "unrouted path: 404")

    # the provider sees its own name for the model
    code, doc, _ = chat(port, "alpha")
    ok(doc["model"] == "a", "model field rewritten to the provider's name")

    # streaming passes through chunk by chunk
    code, raw, headers = chat(port, "a", stream=True, delay=0.3)
    ok(code == 200 and raw.count(b"data: ") == 3 and headers.get("Transfer-Encoding") == "chunked", "streaming relayed")

    # learned size
    learned = json.load(open(os.path.join(cfg["stateDir"], "learned.json")))
    ok(learned.get("a", {}).get("mib") == 6000, "learns the size a model took at load")

    # variants: a-solo shares a's weights, so a is unloaded first
    ok(chat(port, "a-solo")[0] == 200, "variant loads")
    ok(llama.models["a"]["status"] == "unloaded" and llama.models["a-solo"]["status"] == "loaded",
       "whenSameWeights = swap: the loaded variant was unloaded first")

    # room: 24000 total; a-solo + b + c = 18000; pack needs 8000 + margin
    chat(port, "b")
    time.sleep(0.05)
    chat(port, "c")
    code, doc, _ = chat(port, "pack")
    ok(code == 200, "basalt model routed")
    ok(llama.models["a-solo"]["status"] == "unloaded" and llama.models["b"]["status"] == "loaded",
       "room made by freeing the least recently used idle model")

    # priority: give c... (c is newer than b, but lower priority goes first)
    # b at priority 0, c bumped: freeing order is b before c regardless of use
    code, status, _ = call(port, "GET", "/router/status")
    ok(code == 200 and status["busy"] is False and status["heldMiB"] == 6000 + 6000 + 8000,
       "/router/status: idle, memory held by the router's models")
    ok({r["provider"]: r["unit"] for r in status["models"]} == {"llama-cpp": "llama-cpp.service", "basalt": "basalt.service"},
       "/router/status: each model names its provider's unit")

    # busy is never freed: a slow stream on c while something needs room
    t = threading.Thread(target=lambda: chat(port, "c", delay=2.0))
    t.start()
    time.sleep(0.3)
    start = time.monotonic()
    code, freed, _ = call(port, "POST", "/router/free", {"mib": 20000})
    ok(code == 200 and llama.models["c"]["status"] == "loaded" and freed["freedMiB"] == 14000,
       "/router/free frees idle models only, never waits")
    ok(time.monotonic() - start < 2.0, "/router/free returned without waiting for the busy model")
    t.join()

    # a load waits for a busy model when only busy ones are left
    t = threading.Thread(target=lambda: chat(port, "c", delay=1.5))
    t.start()
    time.sleep(0.3)
    start = time.monotonic()
    code, _, _ = chat(port, "pack")  # pack (8000) + c (6000) fit: no wait needed
    ok(code == 200 and time.monotonic() - start < 1.0, "a load that fits beside a busy model does not wait")
    t.join()

    # timeout: big needs more than the card
    start = time.monotonic()
    code, doc, headers = chat(port, "big")
    ok(code == 503 and headers.get("Retry-After") and time.monotonic() - start >= 3.5, "no room within the timeout: 503 + Retry-After")
    ok(llama.models["big"]["status"] == "unloaded", "the timed-out model stays unloaded")

    # first load without a hint: sized by its weights on disk (30000 MiB
    # sparse file, more than the card), not by anything else
    code, _, _ = chat(port, "huge")
    ok(code == 503 and llama.models["huge"]["status"] == "unloaded", "never-loaded model: need from its weights on disk")

    # direct traffic: a request sent straight to the provider keeps its model
    chat(port, "b")
    t = threading.Thread(target=lambda: call(cfg_port(cfg, "llama-cpp"), "POST", "/v1/chat/completions",
                                             {"model": "b", "messages": [], "delay": 1.5}))
    t.start()
    time.sleep(0.3)
    code, freed, _ = call(port, "POST", "/router/free", {"mib": 6000})
    ok(llama.models["b"]["status"] == "loaded", "a model busy with direct traffic is not freed")
    t.join()

    def unload_all():
        call(port, "POST", "/router/free", {"mib": 10 ** 6})
        ok_ = all(m["status"] == "unloaded" for m in llama.models.values())
        return ok_

    # priority: d (priority 5) is older than c, yet c goes first
    t.join()
    unload_all()
    chat(port, "d")
    time.sleep(0.05)
    chat(port, "c")
    chat(port, "b")  # 18000 used: the next 6000 needs one freed
    time.sleep(0.05)
    chat(port, "b")  # b most recent; c is the least recent priority-0 model
    ok(chat(port, "a")[0] == 200, "load after priority eviction")
    ok(llama.models["d"]["status"] == "loaded" and llama.models["c"]["status"] == "unloaded",
       "eviction order: lowest priority first, then least recently used")

    # a load that only fits once a busy model is done waits for it
    unload_all()
    chat(port, "c")
    t = threading.Thread(target=lambda: chat(port, "c", delay=1.5))
    t.start()
    time.sleep(0.3)
    start = time.monotonic()
    code, _, _ = chat(port, "wide")  # needs 20100; 18000 free while c is busy
    waited = time.monotonic() - start
    ok(code == 200 and waited >= 1.0, f"a load waits for a busy model to finish, then frees it ({waited:.1f} s)")
    ok(llama.models["c"]["status"] == "unloaded", "the busy model was freed once idle")
    t.join()

    # clear-all frees every other idle model, however much room is free
    unload_all()
    chat(port, "b")
    chat(port, "d")
    ok(chat(port, "solo")[0] == 200, "clear-all model loads")
    ok(llama.models["b"]["status"] == "unloaded" and llama.models["d"]["status"] == "unloaded",
       "onLoad = clear-all: every other idle model freed first")

    # what /v1/models says of each model's window and modalities
    code, doc, _ = call(port, "GET", "/v1/models")
    entries = {m["id"]: m for m in doc["data"]}
    a, b, pack = entries["a"], entries["b"], entries["pack"]
    ok(a["meta"] == {"n_ctx": 32768} and a["context_length"] == 32768,
       "/v1/models: a llama-cpp model's window is its configured slot context, not the trained length")
    ok("meta" not in b and "context_length" not in b, "/v1/models: no window listed when the config does not set one")
    ok(a["architecture"]["input_modalities"] == ["text", "image"] and b["architecture"]["input_modalities"] == ["text"],
       "/v1/models: modalities as the provider reports them")
    ok(pack["meta"] == {"n_ctx": 65536} and pack["context_length"] == 65536 and "image" in pack["architecture"]["input_modalities"],
       "/v1/models: a basalt model's window and modalities as Basalt reports them")
    ok(all("status" not in m for m in doc["data"]), "/v1/models: no llama-server status field")

    # provider down
    bsrv.shutdown()
    bsrv.server_close()
    code, _, _ = chat(port, "pack")
    ok(code == 502, "provider down: 502")
    code, doc, _ = call(port, "GET", "/v1/models")
    states = {m["id"]: m["state"] for m in doc["data"]}
    ok(states["pack"] == "unavailable" and states["solo"] == "loaded", "/v1/models: per-model state, unavailable provider marked")
    pack = next(m for m in doc["data"] if m["id"] == "pack")
    ok("meta" not in pack and "architecture" not in pack, "/v1/models: an unreachable provider's models listed without a description")


def cfg_port(cfg, provider):
    return int(cfg["providers"][provider]["url"].rsplit(":", 1)[1])


if __name__ == "__main__":
    main()
