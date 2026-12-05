#!/usr/bin/env sh
# Eval harness: renders placeholder models through a real nixosSystem
# and checks the option surface end to end — the model-pins instance
# (one pin per distinct file), the generated llama.cpp router preset,
# unit wiring, and the assertions (including configs that must fail).
# Override the nixpkgs with NIXPKGS (a flake ref). The flake only sees
# tracked files: `git add` new ones first.
set -eu

NIXPKGS="${NIXPKGS:-github:NixOS/nixpkgs/nixpkgs-unstable}"
here=$(cd "$(dirname "$0")/.." && pwd)

out=$(nix eval --impure --json --expr "
let
  np = builtins.getFlake \"$NIXPKGS\";
  llm = builtins.getFlake \"$here\";
  z = c: builtins.concatStringsSep \"\" (builtins.genList (_: c) 64);
  base = {
    fileSystems.\"/\" = { device = \"none\"; fsType = \"tmpfs\"; };
    boot.loader.grub.enable = false;
    system.stateVersion = \"25.05\";
    cfg.llm = {
      enable = true;
      dataDir = \"/tmp/llm-eval\";
      requiresMounts = [ \"tmp.mount\" ];
      llama-cpp.settings = { flash-attn = \"on\"; jinja = true; c = 16384; };
      models = {
        \"example-vl.Q4_K_M\" = {
          repo = \"example/example-vl-GGUF\";
          rev = z \"a\";
          gguf = { file = \"example-vl.Q4_K_M.gguf\"; sha256 = z \"1\"; };
          mmproj = { file = \"example-vl.mmproj-Q8_0.gguf\"; sha256 = z \"2\"; };
          aliases = [ \"vl-q4\" \"vision\" ];
        };
        \"example-vl.Q8_0\" = {
          repo = \"example/example-vl-GGUF\";
          rev = z \"a\";
          gguf = { file = \"example-vl.Q8_0.gguf\"; sha256 = z \"3\"; };
          mmproj = { file = \"example-vl.mmproj-Q8_0.gguf\"; sha256 = z \"2\"; };
          context = 32768;
          llama-cpp.settings = { n-cpu-moe = 8; };
        };
        \"example-text.Q8_0\" = {
          repo = \"example/example-text-GGUF\";
          rev = z \"b\";
          gguf = { file = \"sub/example-text.Q8_0.gguf\"; sha256 = z \"4\"; };
        };
        \"example-mtp.Q6_K\" = {
          repo = \"example/example-mtp-GGUF\";
          rev = z \"c\";
          gguf = { file = \"example-mtp.Q6_K.gguf\"; sha256 = z \"5\"; };
          mtp = { file = \"example-mtp.mtp-Q8_0.gguf\"; sha256 = z \"6\"; };
          llama-cpp.settings = { spec-type = \"draft-mtp\"; };
        };
      };
    };
  };
  sysOf = extra: np.lib.nixosSystem {
    system = \"x86_64-linux\";
    modules = [ llm.nixosModules.default base extra ];
  };
  failed = sys: map (a: a.message) (builtins.filter (a: !a.assertion) sys.config.assertions);
  good = (sysOf { }).config;
  svc = good.systemd.services;
in {
  preset = builtins.readFile good.services.llama-cpp.settings.models-preset;
  downloads = builtins.mapAttrs (_: d: { inherit (d) dest sha256; urls = builtins.head d.urls; }) good.cfg.model-pins.instances.llm.downloads;
  units = builtins.filter (n: builtins.match \"llm-models.*\" n != null) (builtins.attrNames svc);
  llamaAfter = svc.llama-cpp.after;
  installBefore = svc.llm-models-install.before;
  installRequiredBy = svc.llm-models-install.requiredBy;
  llamaRequires = svc.llama-cpp.requires;
  llamaUser = svc.llama-cpp.serviceConfig.DynamicUser;
  paths = good.cfg.llm.modelPaths;
  tmpfiles = builtins.filter (r: builtins.match \".*llm-eval.*\" r != null) good.systemd.tmpfiles.rules;
  userCreated = good.users.users ? llm;
  failedGood = failed (sysOf { });
  failedDupAlias = failed (sysOf { cfg.llm.models.\"example-text.Q8_0\".aliases = [ \"vision\" ]; });
  failedConflict = failed (sysOf { cfg.llm.models.\"example-text.Q8_0\".mmproj = { file = \"example-vl.mmproj-Q8_0.gguf\"; sha256 = z \"9\"; }; });
  failedBadName = failed (sysOf { cfg.llm.models.\"example-text.Q8_0\".aliases = [ \"has space\" ]; });
  failedRouterOff = failed (sysOf { services.llama-cpp.settings.model = \"/x.gguf\"; });
}")

printf '%s\n' "$out" | python3 -I -c '
import json, sys
r = json.load(sys.stdin)
p = r["preset"]
print(p)
def ok(cond, what):
    if not cond:
        sys.exit("FAIL: " + what)
    print("ok:", what)
d = "/tmp/llm-eval/models/"
ok(p.startswith("version = 1\n\n[*]\n"), "preset starts with version and the [*] section")
ok("[*]\nc = 16384\nflash-attn = on\njinja = true\n" in p, "global settings render (bools as true/false)")
ok("[example-vl.Q4_K_M]\nalias = vl-q4,vision\nmmproj = " + d + "example-vl.mmproj-Q8_0.gguf\nmodel = " + d + "example-vl.Q4_K_M.gguf\n" in p, "vision model: model, mmproj, comma-joined aliases")
ok("[example-vl.Q8_0]\nc = 32768\n" in p and "n-cpu-moe = 8\n" in p, "neutral context and per-model llama-cpp settings")
ok("[example-text.Q8_0]\nmodel = " + d + "example-text.Q8_0.gguf\n\n" in p, "text model: no mmproj, subdir file linked by basename")
ok("[example-mtp.Q6_K]\nmodel = " + d + "example-mtp.Q6_K.gguf\nspec-draft-model = " + d + "example-mtp.mtp-Q8_0.gguf\nspec-type = draft-mtp\n" in p, "mtp model: draft head routes to spec-draft-model, settings render")
dl = r["downloads"]
ok(dl["example-mtp.mtp-Q8_0.gguf"]["urls"] == "https://huggingface.co/example/example-mtp-GGUF/resolve/" + "c"*64 + "/example-mtp.mtp-Q8_0.gguf", "mtp pin fetched at the parent model rev")
ok(sorted(dl) == sorted(["example-vl.Q4_K_M.gguf", "example-vl.Q8_0.gguf", "example-vl.mmproj-Q8_0.gguf", "example-text.Q8_0.gguf", "example-mtp.Q6_K.gguf", "example-mtp.mtp-Q8_0.gguf"]), "one pin per distinct file (shared projector pinned once)")
ok(dl["example-text.Q8_0.gguf"]["dest"] == "models/example-text.Q8_0.gguf", "dest is models/<basename>")
ok(dl["example-text.Q8_0.gguf"]["urls"] == "https://huggingface.co/example/example-text-GGUF/resolve/" + "b"*64 + "/sub/example-text.Q8_0.gguf", "hf resolve URL keeps the repo path and rev")
ok(sorted(r["units"]) == ["llm-models-fetch", "llm-models-install"], "model-pins units (no verify without a schedule)")
ok("llama-cpp.service" in r["installBefore"] and "llama-cpp.service" in r["installRequiredBy"], "install pass runs before llama-cpp and is required by it")
ok("tmp.mount" in r["llamaAfter"], "llama-cpp after the mounts")
ok("tmp.mount" in r["llamaRequires"], "llama-cpp requires the mounts")
ok(r["llamaUser"] is True, "llama-cpp keeps DynamicUser")
ok(r["paths"]["example-vl.Q8_0"] == {"gguf": d + "example-vl.Q8_0.gguf", "mmproj": d + "example-vl.mmproj-Q8_0.gguf"}, "modelPaths resolved")
ok(r["paths"]["example-mtp.Q6_K"] == {"gguf": d + "example-mtp.Q6_K.gguf", "mtp": d + "example-mtp.mtp-Q8_0.gguf"}, "modelPaths carry the draft head")
ok({"d /tmp/llm-eval 0755 llm llm - -", "d /tmp/llm-eval/models 0755 llm llm - -"} <= set(r["tmpfiles"]), "dataDir and link dir owned by the pin user")
ok(r["userCreated"], "default pin user created")
ok(r["failedGood"] == [], "valid config: no failed assertions")
ok(any("unique" in m and "vision" in m for m in r["failedDupAlias"]), "duplicate alias rejected")
ok(any("different bytes" in m for m in r["failedConflict"]), "conflicting file name rejected")
ok(any("whitespace" in m for m in r["failedBadName"]), "invalid alias rejected")
ok(any("settings.model must be unset" in m for m in r["failedRouterOff"]), "router-disabling model setting rejected")
'
echo
echo "EVAL TEST PASSED"
