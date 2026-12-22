# Router design

The router's behaviour contract: `tools/router.py` follows it, and
changes to one go with the other.

## Purpose

One endpoint in front of every provider nixos-llm runs. The router:

1. routes each request to the provider serving the requested model;
2. makes room on the GPU before a model loads, freeing idle models of
   its own providers (never anything else);
3. exposes a small control API, so an outside broker (e.g.
   nixos-gpu-broker) can treat the whole router as one GPU holder.

It does not rewrite requests, balance load, authenticate users beyond
an optional key, or proxy provider-specific APIs (llama-server's
`/slots`, Basalt's `/v1/vram`): those stay on the provider's own
address.

## Options

```nix
cfg.llm.router = {
  enable = false;
  host = "127.0.0.1";
  port = 8081;                 # providers keep their own; all must differ
  openFirewall = false;
  apiKeyFile = null;           # optional; clients send it as a bearer token
  marginMiB = 512;             # headroom on top of every load's need
  loadTimeoutSeconds = 300;    # how long a request waits for room + load
};

models.<name>.router = {
  aliases = [ ];               # names only the router answers to
  needMiB = null;              # VRAM the model needs when loaded; null: learned
  onLoad = "make-room";        # "make-room" | "clear-all"
  priority = 0;                # higher stays loaded longer; ties: least recently used
  whenSameWeights = "swap";    # "swap" | "keep-all"
};
```

Providers keep their own bind addresses (`services.llama-cpp.settings`,
`services.basalt.settings.server`); the router reads them. Whether a
provider is also reachable directly is the host's choice. The router
and the providers it fronts must use distinct ports (an eval-time
check: nixpkgs' llama-cpp and nixos-basalt both default to 8080).

`models.<name>.router.*` is the router's key, like `llama-cpp` or
`basalt`: set while the router is off, it is an error (an option that
does nothing is a gotcha).

## Names

The router answers to, for each model:

- its attribute name;
- its provider-native names (`llama-cpp.aliases`);
- its `router.aliases`.

All of them are unique across every model (one eval-time check, the
existing one extended). A request's `model` field picks the model; an
unknown name is a 404 with the list of known names, and no name is a
400. `GET /v1/models` lists every model once, by attribute name, with
`aliases` (native and router), `provider` and `state`, and what is
known of the model (below).

### What `/v1/models` says of a model

Clients size a conversation and offer image input from these, loaded
or not:

- `meta.n_ctx` and `context_length`: the context one request gets
  (one slot's). `meta.n_ctx` is where a single-model llama-server
  lists it, `context_length` where OpenRouter does; both carry the same
  number.
- `architecture.input_modalities` / `output_modalities`, as the
  provider reports them.

Each field comes from whichever source is right for the provider. A
field with no answer is left out, never guessed:

| provider | context | modalities |
|---|---|---|
| llama-cpp | the config, at eval: the preset's window split across its slots (below) | `GET /models` (`architecture`) |
| basalt | `GET /v1/models` (`meta.n_ctx`) | `GET /v1/models` (`architecture`) |

A llama-server router's own `context_length` is the GGUF's trained
length, not the window it runs, so it is never passed on. The slot
context follows llama.cpp's sizing: the model section's `c` (or
`ctx-size`), else its `context`, else the `[*]` section's. Slots
(`np`/`parallel`) default to auto: 4 sharing one unified KV, each up to
the whole window. Otherwise each slot gets the window split by the slot
count, padded to 256 tokens, unless `kv-unified` is on.
`kv-unified-per-slot` caps a slot and, without a `c`, sizes the window
(slots × cap). No `c`, or `c = 0`, is the trained length, unknown at
eval: no context is listed. `--fit` can still trim a window at load;
the listed one is the configured ceiling.

Not offered, on purpose: llama-server's `status` field, `/props` and
`/models/sse`. They are its own API, not OpenAI's, and `status` is what
tells a llama.cpp-aware client (Zed) it faces a llama-server router,
after which it asks `/props` of every loaded model and reads a failed
answer as no tool support. Without them such a client treats the router
as one llama-server and reads `meta.n_ctx` from the listing. The values
are configuration, not runtime state, so there is nothing for an event
stream to refresh.

## Routes

Forwarded by `model`, request and response bodies passed through
byte for byte, streaming included (chunks are relayed as they arrive;
no buffering):

```
POST /v1/chat/completions   POST /v1/completions   POST /v1/embeddings
POST /v1/responses          POST /v1/messages      POST /v1/rerank
```

Before forwarding, the router rewrites only the `model` field, to the
provider's name for the model (its attribute name). Anything else is a
404. Client disconnects close the upstream connection; an upstream
error or disconnect is passed to the client as-is (a stream simply
ends; the router never invents content).

## Model state

The router keeps a state per model:

```
unloaded ── load ──▶ loading ──▶ loaded ── unload ──▶ unloading ──▶ unloaded
                                   │
                                (busy: in-flight > 0)
```

Its own record is a cache, never the truth. Before any decision that
frees or loads, it re-reads the provider:

| provider | state | busy | unload | load |
|---|---|---|---|---|
| llama-cpp | router `GET /models` (`status.value`) | instance `GET /slots` (any slot processing), asked of the instance directly | `POST /models/unload {model}` | `POST /models/load {model}` |
| basalt | `GET /v1/models` (`status`) | `GET /v1/status` (`activity.in_flight`, `loading`) | `POST /unload` (409 = busy) | `POST /v1/load {model}` |

Traffic sent to a provider directly is therefore seen: a model busy
with a direct request is never unloaded, and memory a direct load took
is counted as used.

Per model, operations are serialised: a request arriving while its
model is `unloading` waits for the unload, then loads it again; one
arriving while it is `loading` waits for the load.

## Making room

Before a request for a model that is not loaded:

1. **Need.** `router.needMiB` if set; else the size this model took
   on its last load (learned, below); else, never loaded, the size of
   its weights on disk (its pinned files, from `modelPaths`: close for
   a GGUF, above the card's share for a Basalt pack, whose n-gram table
   stays in RAM). Plus `marginMiB`.
2. **Variants.** With `whenSameWeights = "swap"`, every other loaded
   model pinning the same `files.weights` is freed first, idle or
   waited on, regardless of room: two copies of the same weights are
   never kept. `"keep-all"` skips this step.
3. **Clear all.** With `onLoad = "clear-all"`, every other idle model
   of every provider is freed first; busy ones are waited on. This
   acts only at load: other models may load beside it afterwards. Two
   `clear-all` models take turns, each waiting for the other's
   requests to finish. `"make-room"` (the default) skips this step.
4. **Room.** Free VRAM is read from NVML. While it is below the need,
   idle models are freed in eviction order (below), re-reading free
   VRAM after each (a free counts once its memory is gone, or after a
   settle time). When only busy models are left, the router waits for
   one to finish.
5. **Load**, then forward. If room is not made within
   `loadTimeoutSeconds`, every request waiting on the model gets
   `503` with `Retry-After`, and the model stays unloaded.

**Eviction order:** lowest `priority` first, then least recently
used. With every model at the default 0, it is plain least recently
used. Priority orders idle models only: a busy model is never freed,
whatever its priority.

The router frees only its own providers' models. Memory held by
anything else (ComfyUI, a desktop) is a fixed cost: if the need cannot
be met without it, the wait times out. An outside broker makes that
room (control API below).

Providers adapt on their own as well (llama.cpp's `--fit`, Basalt's
elastic KV and expert placement). The need is the router's floor, not
an exact figure: a model loading into less room than its learned size
is the provider's call.

Two variants that disagree on `whenSameWeights` are an eval-time
error, so the outcome never depends on which loads first.

## Learning

After every load, once the model reports loaded, the router records
the VRAM its processes hold (NVML per process; llama.cpp instances
matched by their `--port`, Basalt by its unit's cgroup), per model, in
`/var/lib/llm-router/learned.json`. The figure is the model at load:
context growth after it (elastic KV) is not learned. A figure older
than the model's current settings (context, provider settings, files)
is discarded: the record keeps a hash of them.

## Control API (for outside brokers)

```
GET  /router/status   { busy, heldMiB, models: [{ name, provider, unit,
                        state, busy, heldMiB, priority, lastUsed }] }
POST /router/free     { "mib": N }  →  { freedMiB, remainingMiB }
```

`busy` is true while any model is busy or loading. `unit` is the
systemd unit of the model's provider, where its GPU memory lives (the
router's own unit holds none). `/router/free` frees idle models in
eviction order until N MiB are gone or only busy ones are left. It
never waits on a busy model, only for each freed model's memory to
leave the GPU (up to 15 s each). It shares the per-model serialisation
above, so a broker's free and the router's own load never cross. With
the router on, an outside broker lists the router as one holder in
place of entries for its providers (nixos-gpu-broker's `nixos-llm`
kind does).

## Failure

| case | behaviour |
|---|---|
| provider down | requests for its models: `502`; its models listed `unavailable` |
| load fails | waiting requests: `503` with the provider's reason; the model stays unloaded; the learned size is not updated |
| room times out | `503` + `Retry-After` |
| client disconnects mid-stream | upstream connection closed |
| provider disconnects mid-stream | stream ends; no content invented |
| router restarts | state rebuilt from the providers on start; in-flight streams are lost |

## Implementation

Python, standard library only: a threaded HTTP server (a thread per
connection; the work is I/O), `http.client` upstream, NVML through
`nvidia-smi` queries (as gpu-broker does). Shipped in nixos-llm as
`tools/router.py`, run as `llm-router.service`: `DynamicUser`,
`StateDirectory=llm-router`, ordered after the providers it fronts.

Tests: an eval test for the options and unit, and a hermetic
functional test against fake providers (a small stdlib server per
provider) and a fake `nvidia-smi`, covering routing, streaming,
variants, clear-all, eviction order, room-making, learning, timeouts and the control
API.
