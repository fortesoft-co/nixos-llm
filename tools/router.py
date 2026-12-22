#!/usr/bin/env python3
"""llm-router — nixos-llm's front door. The behaviour contract is
docs/router.md; this file follows it section by section.

One endpoint for every provider: a request goes to the provider serving
the model it names, and a model that is not loaded gets room on the GPU
first, made by freeing idle models of the router's own providers (never
anything else). /router/status and /router/free let an outside broker
treat the whole router as one GPU holder.

The router's record of each model is a cache: before freeing or loading
it asks the provider, so requests sent to a provider directly are seen.

Config: the JSON nixos-llm renders (--config). Test seams:
LLM_ROUTER_NVIDIA_SMI (a fake nvidia-smi) and LLM_ROUTER_PROC (a fake
/proc).
"""

import argparse
import http.client
import json
import os
import re
import subprocess
import sys
import threading
import time
import urllib.parse
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

NVIDIA_SMI = os.environ.get("LLM_ROUTER_NVIDIA_SMI", "nvidia-smi")
PROC = os.environ.get("LLM_ROUTER_PROC", "/proc")

HTTP_TIMEOUT = 5  # control calls to providers
STREAM_TIMEOUT = 900  # longest silence on a forwarded response
SETTLE_SECONDS = 15  # how long a free is given to show up
POLL = 0.5
RETRY_AFTER = "30"

ROUTES = (
    "/v1/chat/completions",
    "/v1/completions",
    "/v1/embeddings",
    "/v1/responses",
    "/v1/messages",
    "/v1/rerank",
)
# not passed between client and provider (hop-by-hop, or recomputed)
SKIP_HEADERS = {
    "connection",
    "keep-alive",
    "proxy-authenticate",
    "proxy-authorization",
    "te",
    "trailers",
    "transfer-encoding",
    "upgrade",
    "host",
    "content-length",
}


def log(msg):
    print(f"llm-router: {msg}", file=sys.stderr, flush=True)


class Timeout(Exception):
    """Room or a load did not come within the deadline."""


class LoadFailed(Exception):
    """The provider refused or failed the load."""


class Unavailable(Exception):
    """The provider cannot be reached."""


# ── HTTP to providers ──


def http_json(method, url, body=None, timeout=HTTP_TIMEOUT):
    """(status, parsed JSON or None). Raises OSError when unreachable."""
    u = urllib.parse.urlsplit(url)
    conn = http.client.HTTPConnection(u.hostname, u.port, timeout=timeout)
    try:
        data = None if body is None else json.dumps(body).encode()
        headers = {} if data is None else {"Content-Type": "application/json"}
        conn.request(method, u.path + (f"?{u.query}" if u.query else ""), body=data, headers=headers)
        resp = conn.getresponse()
        raw = resp.read()
        try:
            doc = json.loads(raw) if raw else None
        except ValueError:
            doc = None
        return resp.status, doc
    finally:
        conn.close()


# ── GPU ──


def smi(gpu, *query):
    out = subprocess.run(
        [NVIDIA_SMI, "-i", str(gpu), *query, "--format=csv,noheader,nounits"],
        capture_output=True,
        text=True,
        check=True,
        timeout=10,
    ).stdout
    return [[c.strip() for c in line.split(",")] for line in out.splitlines() if line.strip()]


def gpu_free(gpu):
    return int(smi(gpu, "--query-gpu=memory.free")[0][0])


def gpu_procs(gpu):
    procs = {}
    for row in smi(gpu, "--query-compute-apps=pid,used_memory"):
        try:
            procs[int(row[0])] = int(row[1])
        except (ValueError, IndexError):
            continue
    return procs


def unit_of(pid):
    try:
        with open(f"{PROC}/{pid}/cgroup") as f:
            for line in f:
                for part in reversed(line.rstrip("\n").split(":", 2)[-1].split("/")):
                    if part.endswith((".service", ".scope")):
                        return part
    except OSError:
        pass
    return None


def cmdline_of(pid):
    try:
        with open(f"{PROC}/{pid}/cmdline", "rb") as f:
            return [a.decode(errors="replace") for a in f.read().split(b"\0") if a]
    except OSError:
        return []


def flag_value(args, flag):
    for i, a in enumerate(args):
        if a == flag and i + 1 < len(args):
            return args[i + 1]
        if a.startswith(flag + "="):
            return a.split("=", 1)[1]
    return None


def weights_mib(paths):
    """Size of a model's weights on disk, in MiB (links followed)."""
    total = 0
    for p in paths:
        try:
            total += os.stat(p).st_size
        except OSError as e:
            log(f"cannot size {p}: {e}")
    return -(-total // (1024 * 1024))


# ── providers ──
#
# state(): {model: "unloaded" | "loading" | "loaded" | "asleep"}; raises
# Unavailable. listing(): (state(), {model: description}) from the same
# read, a description holding what the provider reports of a model's
# context and modalities (see describe()). busy(), unload(), load() and held() follow the table in
# docs/router.md ("Model state"). An unreadable busy state is busy.


def describe(entry):
    """What a provider's /v1/models entry says of the model: its context
    (meta.n_ctx) and its modalities (architecture)."""
    out = {}
    meta = entry.get("meta")
    n_ctx = meta.get("n_ctx") if isinstance(meta, dict) else None
    if isinstance(n_ctx, int) and n_ctx > 0:
        out["n_ctx"] = n_ctx
    arch = entry.get("architecture")
    if isinstance(arch, dict):
        kept = {k: arch[k] for k in ("input_modalities", "output_modalities") if isinstance(arch.get(k), list)}
        if kept:
            out["architecture"] = kept
    return out


class Provider:
    one_at_a_time = False  # loading one model unloads the others

    def state(self):
        return self.listing()[0]

    def __init__(self, name, spec, gpu):
        self.name = name
        self.url = spec["url"].rstrip("/")
        self.unit = spec["unit"]
        self.gpu = gpu

    def unit_pids(self):
        return [p for p in gpu_procs(self.gpu) if unit_of(p) == self.unit]


class LlamaCpp(Provider):
    def _entries(self):
        try:
            code, doc = http_json("GET", f"{self.url}/models")
        except OSError as e:
            raise Unavailable(f"llama-cpp: {e}") from e
        if code != 200 or not isinstance(doc, dict):
            raise Unavailable(f"llama-cpp: GET /models answered {code}")
        return {m["id"]: m for m in doc.get("data", []) if "id" in m}

    def _models(self):
        return {model: (e.get("status") or {}) for model, e in self._entries().items()}

    def listing(self):
        states, info = {}, {}
        for model, e in self._entries().items():
            v = (e.get("status") or {}).get("value")
            states[model] = "unloaded" if v in (None, "unloaded", "failed") else ("loading" if v == "loading" else "loaded")
            # modalities only: in router mode its context_length is the
            # trained length, not the window (the config gives that)
            info[model] = {k: v for k, v in describe(e).items() if k != "n_ctx"}
        return states, info

    def _port(self, model):
        st = self._models().get(model) or {}
        port = flag_value(st.get("args") or [], "--port")
        return None if port in (None, "0") else port

    def busy(self, model):
        try:
            st = (self._models().get(model) or {}).get("value")
            if st == "loading":
                return True
            if st in (None, "unloaded", "failed"):
                return False
            port = self._port(model)
            if port is None:
                return True
            # straight to the instance: through the router, naming a model loads it
            host = urllib.parse.urlsplit(self.url).hostname
            code, slots = http_json("GET", f"http://{host}:{port}/slots")
            return code != 200 or not isinstance(slots, list) or any(s.get("is_processing") for s in slots)
        except (OSError, Unavailable, ValueError):
            return True

    def unload(self, model):
        try:
            code, _ = http_json("POST", f"{self.url}/models/unload", {"model": model})
            return code == 200
        except OSError:
            return False

    def load(self, model):
        try:
            code, doc = http_json("POST", f"{self.url}/models/load", {"model": model}, timeout=30)
        except OSError as e:
            raise LoadFailed(f"llama-cpp: {e}") from e
        if code != 200:
            raise LoadFailed(f"llama-cpp refused the load ({code}): {json.dumps(doc)[:300]}")

    def held(self, model):
        port = self._port(model)
        if port is None:
            return 0
        procs = gpu_procs(self.gpu)
        return sum(mib for pid, mib in procs.items() if unit_of(pid) == self.unit and flag_value(cmdline_of(pid), "--port") == port)


class Basalt(Provider):
    one_at_a_time = True

    def _status(self):
        code, doc = http_json("GET", f"{self.url}/v1/status")
        if code != 200 or not isinstance(doc, dict):
            raise OSError(f"GET /v1/status answered {code}")
        return doc

    def listing(self):
        try:
            code, doc = http_json("GET", f"{self.url}/v1/models")
            status = self._status()
        except OSError as e:
            raise Unavailable(f"basalt: {e}") from e
        if code != 200 or not isinstance(doc, dict):
            raise Unavailable(f"basalt: GET /v1/models answered {code}")
        states, info = {}, {}
        for m in doc.get("data", []):
            if "id" not in m:
                continue
            st = m.get("status")
            v = st.get("value") if isinstance(st, dict) else st
            if v in ("loaded",):
                v = "asleep" if status.get("asleep") else "loaded"
            elif v not in ("loading",):
                v = "unloaded"
            states[m["id"]] = v
            # Basalt reports the window it will run, loaded or not
            info[m["id"]] = describe(m)
        return states, info

    def busy(self, model):
        try:
            s = self._status()
            return bool((s.get("activity") or {}).get("in_flight") or s.get("loading"))
        except (OSError, ValueError):
            return True

    def unload(self, model):
        try:
            code, doc = http_json("POST", f"{self.url}/unload", {}, timeout=30)
        except OSError:
            return False
        return code == 200

    def load(self, model):
        try:
            code, doc = http_json("POST", f"{self.url}/v1/load", {"model": model}, timeout=600)
        except OSError as e:
            raise LoadFailed(f"basalt: {e}") from e
        if code != 200:
            raise LoadFailed(f"basalt refused the load ({code}): {json.dumps(doc)[:300]}")

    def held(self, model):
        procs = gpu_procs(self.gpu)
        return sum(mib for pid, mib in procs.items() if unit_of(pid) == self.unit)


PROVIDERS = {"llama-cpp": LlamaCpp, "basalt": Basalt}


# ── models and the room ──


class Model:
    def __init__(self, name, spec, provider):
        self.name = name
        self.provider = provider
        self.names = spec["names"]
        self.need_mib = spec.get("needMiB")
        self.on_load = spec.get("onLoad", "make-room")
        self.priority = spec.get("priority", 0)
        self.when_same_weights = spec.get("whenSameWeights", "swap")
        self.weights_key = spec["weightsKey"]
        self.weights_paths = spec["weightsPaths"]
        self.settings_hash = spec["settingsHash"]
        self.slot_context = spec.get("slotContext")  # llama-cpp: from the preset; else the provider's own
        self.inflight = 0  # requests the router is forwarding (or holding a slot for)
        self.unloading = False
        self.generation = 0  # bumped by every unload the router makes
        self.last_used = 0.0


class Router:
    def __init__(self, cfg):
        self.cfg = cfg
        self.gpu = cfg.get("gpu", 0)
        self.margin = cfg.get("marginMiB", 512)
        self.load_timeout = cfg.get("loadTimeoutSeconds", 300)
        self.providers = {n: PROVIDERS[n](n, spec, self.gpu) for n, spec in cfg["providers"].items()}
        self.models = {n: Model(n, spec, self.providers[spec["provider"]]) for n, spec in cfg["models"].items()}
        self.by_name = {alias: m for m in self.models.values() for alias in m.names}
        self.lock = threading.Lock()  # in-flight counts, unloading flags, last use
        self.room = threading.Lock()  # one load or free decision at a time
        self.learned_path = os.path.join(cfg["stateDir"], "learned.json")
        self.learned = self._read_learned()

    # learned sizes

    def _read_learned(self):
        try:
            with open(self.learned_path) as f:
                return json.load(f)
        except (OSError, ValueError):
            return {}

    def _write_learned(self):
        tmp = self.learned_path + ".tmp"
        try:
            with open(tmp, "w") as f:
                json.dump(self.learned, f, indent=1, sort_keys=True)
            os.replace(tmp, self.learned_path)
        except OSError as e:
            log(f"could not save learned sizes: {e}")

    def learn(self, m):
        try:
            mib = m.provider.held(m.name)
        except (OSError, subprocess.SubprocessError, Unavailable) as e:
            log(f"could not measure {m.name}: {e}")
            return
        if mib > 0:
            self.learned[m.name] = {"mib": mib, "settings": m.settings_hash}
            self._write_learned()
            log(f"learned {m.name}: {mib} MiB")

    def need(self, m):
        if m.need_mib is not None:
            return m.need_mib + self.margin
        rec = self.learned.get(m.name)
        if rec and rec.get("settings") == m.settings_hash:
            return rec["mib"] + self.margin
        # never loaded: the weights' size on disk (the pinned files)
        return weights_mib(m.weights_paths) + self.margin

    # state

    def listing(self):
        """({model name: state}, {model name: description}): "unavailable"
        and no description for models of a provider that cannot be reached."""
        states, info = {}, {}
        for p in self.providers.values():
            try:
                st, desc = p.listing()
            except Unavailable:
                st, desc = None, {}
            for m in self.models.values():
                if m.provider is p:
                    states[m.name] = "unavailable" if st is None else st.get(m.name, "unloaded")
                    d = dict(desc.get(m.name) or {})
                    if m.slot_context:
                        d["n_ctx"] = m.slot_context
                    info[m.name] = d
        return states, info

    def states(self):
        """{model name: state}, "unavailable" for models of a provider that cannot be reached."""
        return self.listing()[0]

    def is_busy(self, m):
        with self.lock:
            if m.inflight > 0:
                return True
        return m.provider.busy(m.name)

    def resident(self, states):
        """Models holding (or about to hold) GPU memory."""
        return [self.models[n] for n, s in states.items() if s in ("loaded", "loading")]

    # freeing

    def try_free(self, m):
        """Unload m if it is idle. True once its memory is gone (or settled)."""
        with self.lock:
            if m.inflight > 0 or m.unloading:
                return False
            m.unloading = True
        try:
            if m.provider.busy(m.name):
                return False
            try:
                before = m.provider.held(m.name)
            except (OSError, subprocess.SubprocessError):
                before = 0
            if not m.provider.unload(m.name):
                return False
            with self.lock:
                m.generation += 1
            log(f"freed {m.name} ({before} MiB)")
            settle = time.monotonic() + SETTLE_SECONDS
            while time.monotonic() < settle:
                try:
                    if m.provider.held(m.name) == 0:
                        break
                except (OSError, subprocess.SubprocessError):
                    break
                time.sleep(POLL)
            return True
        finally:
            with self.lock:
                m.unloading = False

    def free_or_wait(self, m, deadline):
        while not self.try_free(m):
            try:
                if m.provider.state().get(m.name, "unloaded") == "unloaded":
                    return
            except Unavailable:
                pass
            if time.monotonic() > deadline:
                raise Timeout(f"{m.name} stayed busy")
            time.sleep(POLL)

    def eviction_order(self, models):
        return sorted(models, key=lambda x: (x.priority, x.last_used))

    def make_room(self, m, deadline):
        states = self.states()
        others = [x for x in self.resident(states) if x is not m]

        # variants: never two copies of the same weights
        if m.when_same_weights == "swap":
            for x in others:
                if x.weights_key == m.weights_key:
                    self.free_or_wait(x, deadline)
        # a provider that serves one model at a time swaps on its own:
        # free (or wait for) its loaded model so the memory is accounted
        if m.provider.one_at_a_time:
            for x in others:
                if x.provider is m.provider:
                    self.free_or_wait(x, deadline)
        if m.on_load == "clear-all":
            for x in self.eviction_order(others):
                self.free_or_wait(x, deadline)

        need = self.need(m)
        while True:
            free = gpu_free(self.gpu)
            if free >= need:
                return
            resident = [x for x in self.resident(self.states()) if x is not m]
            idle = [x for x in self.eviction_order(resident) if not self.is_busy(x)]
            freed = False
            for x in idle:
                if self.try_free(x):
                    freed = True
                    break
            if freed:
                continue
            if time.monotonic() > deadline:
                raise Timeout(f"{free} MiB free, {need} MiB needed for {m.name}")
            time.sleep(POLL)

    def wait_loaded(self, m, deadline):
        while True:
            st = m.provider.state().get(m.name, "unloaded")
            if st in ("loaded", "asleep"):
                return
            if st != "loading":
                raise LoadFailed(f"{m.name} did not load")
            if time.monotonic() > deadline:
                raise Timeout(f"{m.name} still loading")
            time.sleep(POLL)

    # requests

    def acquire(self, m):
        """Hold a slot on m for one forwarded request: m is loaded (or a
        sleeping Basalt model, which wakes itself) and will not be freed
        until release()."""
        deadline = time.monotonic() + self.load_timeout
        # warm path: no room lock, so requests to loaded models never wait
        # behind another model's load. The generation catches an unload
        # that completes between reading the state and taking the slot.
        with self.lock:
            gen = m.generation
        st = m.provider.state().get(m.name, "unloaded")
        if st == "loaded":
            with self.lock:
                if not m.unloading and m.generation == gen:
                    m.inflight += 1
                    return
        if not self.room.acquire(timeout=max(0.0, deadline - time.monotonic())):
            raise Timeout(f"waited for another load before {m.name}")
        try:
            st = m.provider.state().get(m.name, "unloaded")
            if st != "loaded":
                self.make_room(m, deadline)
                if st == "unloaded":
                    log(f"loading {m.name} ({m.provider.name})")
                    m.provider.load(m.name)
                    self.wait_loaded(m, deadline)
                    self.learn(m)
                elif st == "loading":
                    self.wait_loaded(m, deadline)
            with self.lock:
                m.inflight += 1
        finally:
            self.room.release()

    def release(self, m):
        with self.lock:
            m.inflight -= 1
            m.last_used = time.time()

    # control API

    def status(self):
        states = self.states()
        rows, held_total = [], 0
        for m in self.models.values():
            s = states[m.name]
            held = 0
            if s in ("loaded", "loading"):
                try:
                    held = m.provider.held(m.name)
                except (OSError, subprocess.SubprocessError):
                    held = 0
            busy = s == "loading" or (s == "loaded" and self.is_busy(m))
            held_total += held
            rows.append({
                "name": m.name,
                "provider": m.provider.name,
                "unit": m.provider.unit,
                "state": s,
                "busy": busy,
                "heldMiB": held,
                "priority": m.priority,
                "lastUsed": m.last_used or None,
            })
        return {"busy": any(r["busy"] for r in rows), "heldMiB": held_total, "models": rows}

    def free(self, mib):
        """Free idle models in eviction order until mib are gone; never waits."""
        if not self.room.acquire(timeout=HTTP_TIMEOUT):
            return {"freedMiB": 0, "remainingMiB": mib}
        try:
            freed = 0
            resident = self.resident(self.states())
            for x in self.eviction_order(resident):
                if freed >= mib:
                    break
                try:
                    before = x.provider.held(x.name)
                except (OSError, subprocess.SubprocessError):
                    before = 0
                if self.try_free(x):
                    freed += before
            return {"freedMiB": freed, "remainingMiB": max(0, mib - freed)}
        finally:
            self.room.release()


# ── HTTP front ──


def make_handler(router, api_key):
    class Handler(BaseHTTPRequestHandler):
        protocol_version = "HTTP/1.1"
        server_version = "llm-router"

        def log_message(self, fmt, *args):
            pass

        def _send_json(self, code, doc, headers=None):
            body = json.dumps(doc).encode()
            self.send_response(code)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(body)))
            for k, v in (headers or {}).items():
                self.send_header(k, v)
            self.end_headers()
            self.wfile.write(body)

        def _error(self, code, message, kind="invalid_request_error", headers=None):
            self._send_json(code, {"error": {"message": message, "type": kind}}, headers)

        def _authorized(self):
            if not api_key:
                return True
            auth = self.headers.get("Authorization") or ""
            if auth == f"Bearer {api_key}" or self.headers.get("x-api-key") == api_key:
                return True
            self._error(401, "missing or wrong API key", "authentication_error")
            return False

        def _body(self):
            length = int(self.headers.get("Content-Length") or 0)
            return self.rfile.read(length) if length else b""

        def do_GET(self):
            path = urllib.parse.urlsplit(self.path).path
            if not self._authorized():
                return
            if path == "/v1/models":
                states, info = router.listing()
                data = []
                for m in router.models.values():
                    entry = {
                        "id": m.name,
                        "object": "model",
                        "owned_by": m.provider.name,
                        "aliases": [n for n in m.names if n != m.name],
                        "provider": m.provider.name,
                        "state": states[m.name],
                    }
                    d = info[m.name]
                    # the context one request gets: meta.n_ctx as a
                    # single-model llama-server lists it, context_length
                    # as OpenRouter does
                    if "n_ctx" in d:
                        entry["meta"] = {"n_ctx": d["n_ctx"]}
                        entry["context_length"] = d["n_ctx"]
                    if "architecture" in d:
                        entry["architecture"] = d["architecture"]
                    data.append(entry)
                self._send_json(200, {"object": "list", "data": data})
            elif path == "/router/status":
                self._send_json(200, router.status())
            elif path == "/health":
                self._send_json(200, {"status": "ok"})
            else:
                self._error(404, "not found")

        def do_POST(self):
            path = urllib.parse.urlsplit(self.path).path
            if not self._authorized():
                return
            raw = self._body()
            try:
                req = json.loads(raw) if raw else {}
            except ValueError:
                return self._error(400, "send a JSON body")
            if not isinstance(req, dict):
                return self._error(400, "send a JSON object")
            if path == "/router/free":
                mib = req.get("mib")
                if not isinstance(mib, int) or mib < 0:
                    return self._error(400, "send {\"mib\": N}")
                return self._send_json(200, router.free(mib))
            if path not in ROUTES:
                return self._error(404, "not found")
            name = req.get("model")
            if not name:
                return self._error(400, "name a model in the request's `model` field")
            m = router.by_name.get(name)
            if m is None:
                return self._error(404, f"unknown model {name!r}; known: {', '.join(sorted(router.models))}", "not_found_error")
            try:
                router.acquire(m)
            except Timeout as e:
                return self._error(503, str(e), "server_error", {"Retry-After": RETRY_AFTER})
            except LoadFailed as e:
                return self._error(503, str(e), "server_error")
            except Unavailable as e:
                return self._error(502, str(e), "server_error")
            except (OSError, subprocess.SubprocessError) as e:
                return self._error(503, f"could not make room: {e}", "server_error", {"Retry-After": RETRY_AFTER})
            try:
                req["model"] = m.name
                self._forward(m, path, json.dumps(req).encode())
            finally:
                router.release(m)

        def _forward(self, m, path, body):
            u = urllib.parse.urlsplit(m.provider.url)
            headers = {
                k: v
                for k, v in self.headers.items()
                if k.lower() not in SKIP_HEADERS and not (api_key and k.lower() in ("authorization", "x-api-key"))
            }
            headers["Content-Length"] = str(len(body))
            conn = http.client.HTTPConnection(u.hostname, u.port, timeout=STREAM_TIMEOUT)
            try:
                try:
                    conn.request("POST", path, body=body, headers=headers)
                    resp = conn.getresponse()
                except OSError as e:
                    return self._error(502, f"{m.provider.name}: {e}", "server_error")
                self.send_response(resp.status)
                for k, v in resp.getheaders():
                    if k.lower() not in SKIP_HEADERS:
                        self.send_header(k, v)
                length = resp.getheader("Content-Length")
                chunked = length is None
                if chunked:
                    self.send_header("Transfer-Encoding", "chunked")
                else:
                    self.send_header("Content-Length", length)
                self.end_headers()
                try:
                    while True:
                        chunk = resp.read1(65536)
                        if not chunk:
                            break
                        if chunked:
                            self.wfile.write(b"%x\r\n%s\r\n" % (len(chunk), chunk))
                        else:
                            self.wfile.write(chunk)
                        self.wfile.flush()
                    if chunked:
                        self.wfile.write(b"0\r\n\r\n")
                        self.wfile.flush()
                except OSError:
                    # client or provider gone: end both sides, invent nothing
                    self.close_connection = True
            finally:
                conn.close()

    return Handler


class Server(ThreadingHTTPServer):
    # connections waiting to be accepted (the listen backlog): the stdlib's
    # 5 refuses a burst of clients arriving at once, while every accepted
    # one gets its own thread anyway
    request_queue_size = 128
    daemon_threads = True


def main():
    ap = argparse.ArgumentParser(description="nixos-llm router")
    ap.add_argument("--config", required=True)
    args = ap.parse_args()
    with open(args.config) as f:
        cfg = json.load(f)
    api_key = None
    if cfg.get("apiKeyFile"):
        with open(cfg["apiKeyFile"]) as f:
            api_key = f.read().strip()
    os.makedirs(cfg["stateDir"], exist_ok=True)
    router = Router(cfg)
    server = Server((cfg["host"], cfg["port"]), make_handler(router, api_key))
    log(f"listening on {cfg['host']}:{cfg['port']} for {len(router.models)} models")
    server.serve_forever()


if __name__ == "__main__":
    sys.exit(main())
