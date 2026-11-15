# nixos-llm

Declaratively pinned LLM models for NixOS. Define each model once —
its GGUF weights and, for vision models, its projector, pinned to an
exact Hugging Face revision and sha256 — and nixos-llm downloads,
verifies and places the files at boot (through
[nixos-model-pins](https://github.com/fortesoft-co/nixos-model-pins))
and serves them through llama.cpp's `llama-server` in router mode:
one endpoint, models loaded on demand.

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
      gguf = { file = "example-7b.Q4_K_M.gguf"; sha256 = "<64 hex>"; };
      mmproj = { file = "example-7b.mmproj-Q8_0.gguf"; sha256 = "<64 hex>"; }; # vision only
      aliases = [ "example" ];
      context = 32768;
      llama-cpp.settings = { n-cpu-moe = 8; };
    };

    # every model inherits these (the router preset's [*] section)
    llama-cpp.settings = {
      flash-attn = "on";
      cache-type-k = "q8_0";
      cache-type-v = "q8_0";
      jinja = true;
    };
  };

  # server-wide settings stay on the native module
  services.llama-cpp = {
    openFirewall = true;
    settings = { host = "0.0.0.0"; port = 8081; models-max = 2; };
  };
}
```

Clients request a model by its attribute name or any alias, on
llama-server's OpenAI-compatible API (`/v1/chat/completions`).

## How it works

- **Pinning.** Every distinct file becomes one nixos-model-pins entry,
  linked at `<dataDir>/models/<file name>`. Models sharing a file
  (two quants with one projector) share its pin. The units are
  `llm-models-fetch`, `llm-models-install` and, with `verifySchedule`
  set, `llm-models-verify`; `llama-cpp.service` starts only after the
  files are in place.
- **Serving.** The llama.cpp provider renders a models preset (INI)
  and points `services.llama-cpp` at it. llama-server keeps its
  default sandboxed `DynamicUser`: pinned files are world-readable.
- **Providers.** Model definitions are provider-neutral;
  provider-specific settings live under the provider's key. llama.cpp
  is the only provider so far.

## Options

| Option | Default | |
|---|---|---|
| `enable` | `false` | |
| `dataDir` | — | pin root, outside the nix store |
| `user` / `group` | `llm` | pin user (created when left at the default) |
| `requiresMounts` | `[ ]` | mount units dataDir lives on |
| `verifySchedule` | `null` | systemd calendar for the full re-hash |
| `huggingfaceTokenFile` | `null` | only for gated repositories |
| `providers` | `[ "llama-cpp" ]` | |
| `models.<name>` | | `source`, `repo`, `rev`, `gguf`, `mmproj`, `aliases`, `context`, `llama-cpp.settings` |
| `llama-cpp.settings` | `{ }` | settings every model inherits |
| `modelPaths` | read-only | resolved file paths per model |

## Security

llama-server's experimental built-in tools (`--tools`, `--agent`) can
run shell commands. nixos-llm never enables them; keep them off on
any network-facing endpoint.

## Testing

```
tests/eval.sh
```

## License

[AGPL-3.0-or-later](LICENSE)
