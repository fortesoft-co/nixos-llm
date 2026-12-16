# AGENTS.md

Rules and instructions for agents and humans contributing to this
repository: a NixOS module for declaratively pinned LLM models. Models
are defined once; their files are pinned through nixos-model-pins,
and the provider each model names (llama.cpp's router or Basalt) is
configured to serve it.

## Content rules (hard — apply to every commit)

- **Content-free by policy.** No pins, model names, host paths, users,
  secrets, or any consumer content lives here: model definitions and
  host tuning belong to the consumer (the host config and its content
  repo). This repo ships machinery only. Examples and tests use
  placeholder models (`example/...`).
- **No NSFW-related content may be authored or committed** — not in
  code, string literals, names, examples, docs, or commit messages.
  When in doubt, use innocuous language.
- The repo's history is part of the repo: every rule above applies to
  commit messages too.

## Scratchpad

`.scratch/` (gitignored) is the local scratchpad: throwaway scripts,
test flakes against real content, working notes. Local-only — never
commit it, never reference it from tracked files.

## Module map

```
flake.nix                   nixosModules.llm: this module + nixos-model-pins
                            + nixos-basalt's services.basalt
                            (its constructors are passed to modules/default.nix
                            directly — never via _module.args)
modules/options.nix         cfg.llm.* — the whole option surface
modules/pins.nix            core: models → one model-pins instance ("llm",
                            units llm-models-fetch/-install/-verify), one
                            pin per distinct file at <dataDir>/models/<file>;
                            resolves cfg.llm.modelPaths; assertions
modules/providers/*.nix     one module per provider; serves the models
                            naming it (cfg.llm.models, cfg.llm.modelPaths),
                            configures the provider's own NixOS service
                            and checks the files it is given
modules/router.nix          the router: renders its config (names, room
                            settings, weights keys, settings hashes) and
                            runs tools/router.py as llm-router.service
tools/router.py             the router (stdlib Python); docs/router.md is
                            its behaviour contract — change both together
tests/eval.sh               option surface, preset rendering, unit wiring,
                            and configs that must fail
tests/router.sh             the router against fake providers, nvidia-smi
                            and /proc (router_functional.py)
```

## Golden rules

1. **Files by role, formats by provider.** A model definition says
   what the model is (source, repo, rev, files.weights/projector/draft),
   who serves it (provider), and how clients address it (its attribute
   name, served by every provider), plus neutral hints (context). The
   provider decides each role's format and checks it. A new provider
   or draft kind is a new value, never a new option: adding one must
   never reshape existing model definitions.
2. **Provider-only options live under the provider's key.** If not
   every provider supports it, it is not neutral: it goes under
   `models.<name>.<provider>` (e.g. `llama-cpp.aliases`) or
   `cfg.llm.<provider>`, never at the model's top level. Setting a
   key on a model another provider serves is an error.
3. **Settings are passthrough.** `<provider>.settings` is rendered as
   written and never interpreted. Anything nixos-llm must reason about
   (names, paths, context) is a typed option, and its raw settings
   key is refused.
4. **Files are model-pins' job.** Downloading, verification, storage
   and placement belong to nixos-model-pins; this repo only declares
   the instance. Store law and the manifest contract are documented
   there.
5. **Providers use their native NixOS modules.** A provider sets the
   options of its own service (e.g. services.llama-cpp) and leaves
   server-wide settings to the host; it never wraps them.
6. **Never enable llama-server's built-in tools** (--tools, --agent):
   they run shell commands, and the endpoint is typically
   network-facing and unauthenticated.
7. **The flake only sees tracked files.** After creating any file the
   eval must see: `git add` it first.

## Testing

```
tests/eval.sh      NIXPKGS=<flake ref> to pin the eval nixpkgs
tests/router.sh    hermetic; python3 on PATH
```

Both must pass before any host integration work.
