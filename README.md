# nixos-llm

Declaratively pinned LLM models for NixOS. Define each model once —
its weights and, where it has them, its vision projector and draft
head, pinned to an exact Hugging Face revision and sha256 — and
nixos-llm downloads, verifies and places the files at boot (through
[nixos-model-pins](https://github.com/fortesoft-co/nixos-model-pins))
and serves them through the model's provider: llama.cpp's
`llama-server` in router mode, or
[Basalt](https://github.com/jesdga95/basalt) (through
[nixos-basalt](https://github.com/fortesoft-co/nixos-basalt)). Both
load models on demand.

## Usage

```nix
{
  inputs.nixos-llm.url = "github:fortesoft-co/nixos-llm";

  # in a NixOS configuration:
  imports = [ inputs.nixos-llm.nixosModules.llm ];

  cfg.llm = {
    enable = true;
    dataDir = "/srv/llm";

    models."example-7b.Q4_K_M" = {
      repo = "example/example-7b-GGUF";
      rev = "<full commit hash>";
      files = {
        weights = { file = "example-7b.Q4_K_M.gguf"; sha256 = "<64 hex>"; };
        projector = { file = "example-7b.mmproj-Q8_0.gguf"; sha256 = "<64 hex>"; }; # vision only
        draft = { type = "mtp"; file = "example-7b.mtp-Q8_0.gguf"; sha256 = "<64 hex>"; }; # optional
      };
      context = 32768;
      llama-cpp.aliases = [ "example" ];
      llama-cpp.settings = { n-cpu-moe = 8; };
    };

    models."example-moe" = {
      provider = "basalt";
      repo = "example/example-moe-Basalt";
      rev = "<full commit hash>";
      files.weights = { file = "example-moe-NVFP4.basalt"; sha256 = "<64 hex>"; };
      context = 262144;
      basalt.settings = { kv = "int8"; };
    };

    # every model inherits these (the router preset's [*] section)
    llama-cpp.settings = {
      flash-attn = "on";
      cache-type-k = "q8_0";
      cache-type-v = "q8_0";
      jinja = true;
    };
  };

  # server-wide settings stay on the native modules
  services.llama-cpp = {
    openFirewall = true;
    settings = { host = "0.0.0.0"; port = 8081; models-max = 2; };
  };
  services.basalt.settings.server.port = 8082;
}
```

Clients request a model by its attribute name, which every provider
serves, on the provider's OpenAI-compatible API
(`/v1/chat/completions`). llama.cpp models also answer to their
`llama-cpp.aliases`. Names are unique across all models and providers.

## Files

Files are pinned by role; the provider decides their format.

| role | llama-cpp | basalt |
|---|---|---|
| `weights` (one file, or a list of split parts, part 1 first) | GGUF | `.basalt` pack |
| `projector` | the mmproj | refused (the pack carries it) |
| `draft` (`type` = `mtp`, `dflash2`, `eagle3`, ...) | `spec-draft-model`, `spec-type = draft-<type>` | refused (the pack carries its drafters) |

## How it works

- **Pinning.** Every distinct file becomes one nixos-model-pins entry,
  linked at `<dataDir>/models/<file name>`. Models sharing a file
  (two quants with one projector) share its pin. The units are
  `llm-models-fetch`, `llm-models-install` and, with `verifySchedule`
  set, `llm-models-verify`; `llama-cpp.service` starts only after the
  files are in place.
- **Serving.** Each model names its `provider` (default
  `llama-cpp`); a provider is enabled when a model uses it. The
  llama.cpp provider renders a models preset (INI) and points
  `services.llama-cpp` at it. The basalt provider fills
  `services.basalt.settings`: one `models` entry per model, served
  under its attribute name (Basalt has no extra names), and
  `cfg.llm.basalt.settings` as the `engine` block. Both services keep
  their sandboxed `DynamicUser`: pinned files are world-readable.
- **Providers.** Anything only a provider supports lives under its
  key — per model (`llama-cpp.aliases`, `llama-cpp.settings`,
  `basalt.settings`) and globally — so an option's place says which
  providers support it. Setting one on a model another provider
  serves is an error. `llama-cpp.settings` and `basalt.settings` are
  passed through as written, never interpreted; `alias` in
  `llama-cpp.settings` is refused in favour of `llama-cpp.aliases`.
  Server-wide settings (host, port, firewall) stay on the provider's
  own service.
- **Router** (optional, `cfg.llm.router.enable`). One endpoint in
  front of every provider (`llm-router.service`): requests go to the
  provider serving the model they name, and a model that is not
  loaded gets room on the GPU first, by freeing idle models of the
  router's own providers. Models pinning the same weights are swapped,
  never stacked, unless they say `router.whenSameWeights = "keep-all"`.
  `/router/status` and `/router/free` let an outside broker treat the
  router as one GPU holder. The providers stay reachable at their own
  addresses. Behaviour in full: [docs/router.md](docs/router.md).

## Options

| Option | Default | |
|---|---|---|
| `enable` | `false` | |
| `dataDir` | — | pin root, outside the nix store |
| `user` / `group` | `llm` | pin user (created when left at the default) |
| `requiresMounts` | `[ ]` | mount units dataDir lives on |
| `verifySchedule` | `null` | systemd calendar for the full re-hash |
| `huggingfaceTokenFile` | `null` | only for gated repositories |
| `models.<name>` | | `provider`, `source`, `repo`, `rev`, `files.{weights,projector,draft}`, `context`, `llama-cpp.aliases`, `llama-cpp.settings`, `basalt.settings`, `router.{aliases,needMiB,onLoad,priority,whenSameWeights}` |
| `llama-cpp.settings` | `{ }` | settings every llama-cpp model inherits |
| `basalt.settings` | `{ }` | Basalt's `engine` block |
| `router.enable` | `false` | |
| `router.host` / `router.port` | `127.0.0.1` / `8081` | providers keep their own ports; all must differ |
| `router.openFirewall` | `false` | |
| `router.apiKeyFile` | `null` | key clients send (bearer or `x-api-key`) |
| `router.gpu` | `0` | nvidia-smi index of the shared GPU |
| `router.marginMiB` | `512` | headroom on top of every load's need |
| `router.loadTimeoutSeconds` | `300` | wait for room + load before a 503 |
| `modelPaths` | read-only | resolved file paths per model |

## Security

llama-server's experimental built-in tools (`--tools`, `--agent`) can
run shell commands. nixos-llm never enables them; keep them off on
any network-facing endpoint.

## Testing

```
tests/eval.sh      option surface, rendering, unit wiring, configs that must fail
tests/router.sh    the router against fake providers (no GPU, no root)
```

## License

[AGPL-3.0-or-later](LICENSE)
