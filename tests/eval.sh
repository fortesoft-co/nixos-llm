#!/usr/bin/env sh
# Eval harness: renders placeholder models through a real nixosSystem
# and checks the option surface end to end — the model-pins instance
# (one pin per distinct file), the generated llama.cpp router preset and
# Basalt config, unit wiring, and the assertions (including configs that
# must fail).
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
      basalt.settings = { idle-sleep = 300; };
      models = {
        \"example-vl.Q4_K_M\" = {
          repo = \"example/example-vl-GGUF\";
          rev = z \"a\";
          files.weights = { file = \"example-vl.Q4_K_M.gguf\"; sha256 = z \"1\"; };
          files.projector = { file = \"example-vl.mmproj-Q8_0.gguf\"; sha256 = z \"2\"; };
          llama-cpp.aliases = [ \"vl-q4\" \"vision\" ];
        };
        \"example-vl.Q8_0\" = {
          repo = \"example/example-vl-GGUF\";
          rev = z \"a\";
          files.weights = { file = \"example-vl.Q8_0.gguf\"; sha256 = z \"3\"; };
          files.projector = { file = \"example-vl.mmproj-Q8_0.gguf\"; sha256 = z \"2\"; };
          context = 32768;
          llama-cpp.settings = { n-cpu-moe = 8; };
        };
        \"example-text.Q8_0\" = {
          repo = \"example/example-text-GGUF\";
          rev = z \"b\";
          files.weights = { file = \"sub/example-text.Q8_0.gguf\"; sha256 = z \"4\"; };
        };
        \"example-mtp.Q6_K\" = {
          repo = \"example/example-mtp-GGUF\";
          rev = z \"c\";
          files.weights = { file = \"example-mtp.Q6_K.gguf\"; sha256 = z \"5\"; };
          files.draft = { type = \"mtp\"; file = \"example-mtp.mtp-Q8_0.gguf\"; sha256 = z \"6\"; };
          llama-cpp.settings = { spec-draft-n-max = 2; };
        };
        \"example-split.Q4_K_M\" = {
          repo = \"example/example-split-GGUF\";
          rev = z \"d\";
          files.weights = [
            { file = \"example-split.Q4_K_M-00001-of-00002.gguf\"; sha256 = z \"7\"; }
            { file = \"example-split.Q4_K_M-00002-of-00002.gguf\"; sha256 = z \"8\"; }
          ];
        };
        \"example-pack\" = {
          provider = \"basalt\";
          repo = \"example/example-Basalt\";
          rev = z \"e\";
          files.weights = { file = \"example-NVFP4.basalt\"; sha256 = z \"a\"; };
          context = 65536;
          basalt.settings = { kv = \"int8\"; ple-io = \"ram\"; };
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
  routed = sysOf {
    cfg.llm.router = { enable = true; port = 8099; };
    services.basalt.settings.server = { host = \"0.0.0.0\"; port = 8082; };
    cfg.llm.models.\"example-vl.Q4_K_M\".router = { aliases = [ \"vl\" ]; priority = 5; };
    # slot context cases: an even split, a padded split, a capped unified
    # pool, the trained length
    cfg.llm.models.\"example-text.Q8_0\".llama-cpp.settings = { np = 2; c = 65536; };
    cfg.llm.models.\"example-mtp.Q6_K\".llama-cpp.settings = { np = 3; };
    cfg.llm.models.\"example-split.Q4_K_M\".llama-cpp.settings = { np = 2; kv-unified = true; kv-unified-per-slot = 12288; };
    cfg.llm.models.\"example-vl.Q4_K_M\".llama-cpp.settings = { c = 0; };
    cfg.llm.models.\"example-vl.Q4_K_M-solo\" = {
      repo = \"example/example-vl-GGUF\";
      rev = z \"a\";
      files.weights = { file = \"example-vl.Q4_K_M.gguf\"; sha256 = z \"1\"; };
      context = 131072;
      router = { needMiB = 20000; onLoad = \"clear-all\"; };
    };
  };
in {
  preset = builtins.readFile good.services.llama-cpp.settings.models-preset;
  downloads = builtins.mapAttrs (_: d: { inherit (d) dest sha256; urls = builtins.head d.urls; }) good.cfg.model-pins.instances.llm.downloads;
  units = builtins.filter (n: builtins.match \"llm-models.*\" n != null) (builtins.attrNames svc);
  llamaAfter = svc.llama-cpp.after;
  installBefore = svc.llm-models-install.before;
  installRequiredBy = svc.llm-models-install.requiredBy;
  llamaRequires = svc.llama-cpp.requires;
  llamaUser = svc.llama-cpp.serviceConfig.DynamicUser;
  basalt = good.services.basalt.settings;
  basaltEnabled = good.services.basalt.enable;
  basaltAfter = svc.basalt.after;
  basaltRequires = svc.basalt.requires;
  noBasalt = (sysOf { cfg.llm.models.\"example-pack\" = np.lib.mkForce { provider = \"llama-cpp\"; repo = \"x/y\"; rev = z \"f\"; files.weights = { file = \"y.gguf\"; sha256 = z \"b\"; }; }; }).config.services.basalt.enable;
  paths = good.cfg.llm.modelPaths;
  tmpfiles = builtins.filter (r: builtins.match \".*llm-eval.*\" r != null) good.systemd.tmpfiles.rules;
  userCreated = good.users.users ? llm;
  failedGood = failed (sysOf { });
  failedDupAlias = failed (sysOf { cfg.llm.models.\"example-text.Q8_0\".llama-cpp.aliases = [ \"vision\" ]; });
  failedConflict = failed (sysOf { cfg.llm.models.\"example-text.Q8_0\".files.projector = { file = \"example-vl.mmproj-Q8_0.gguf\"; sha256 = z \"9\"; }; });
  failedNotGguf = failed (sysOf { cfg.llm.models.\"example-text.Q8_0\".files.weights = np.lib.mkForce { file = \"x.basalt\"; sha256 = z \"9\"; }; });
  failedDraftType = failed (sysOf { cfg.llm.models.\"example-mtp.Q6_K\".files.draft.type = np.lib.mkForce \"bogus\"; });
  failedAliasSetting = failed (sysOf { cfg.llm.models.\"example-text.Q8_0\".llama-cpp.settings.alias = \"sneaky\"; });
  failedAliasGlobal = failed (sysOf { cfg.llm.llama-cpp.settings.alias = \"sneaky\"; });
  failedForeignAliases = failed (sysOf { cfg.llm.models.\"example-pack\".llama-cpp.aliases = [ \"pack\" ]; });
  failedForeignSettings = failed (sysOf { cfg.llm.models.\"example-text.Q8_0\".basalt.settings.kv = \"int8\"; });
  dupAcross = failed (sysOf { cfg.llm.models.\"example-text.Q8_0\".llama-cpp.aliases = [ \"example-pack\" ]; });
  failedPackDraft = failed (sysOf { cfg.llm.models.\"example-pack\".files.draft = { type = \"mtp\"; file = \"d.gguf\"; sha256 = z \"9\"; }; });
  failedNotPack = failed (sysOf { cfg.llm.models.\"example-pack\".files.weights = np.lib.mkForce { file = \"x.gguf\"; sha256 = z \"9\"; }; });
  failedBasaltBadName = failed (sysOf { cfg.llm.models.\"example pack\" = { provider = \"basalt\"; repo = \"x/y\"; rev = z \"f\"; files.weights = { file = \"y.basalt\"; sha256 = z \"b\"; }; }; });
  failedBadName = failed (sysOf { cfg.llm.models.\"example-text.Q8_0\".llama-cpp.aliases = [ \"has space\" ]; });
  routerConf = let exec = routed.config.systemd.services.llm-router.serviceConfig.ExecStart; in
    builtins.fromJSON (builtins.readFile (np.lib.last (np.lib.splitString \" \" exec)));
  routerFailed = failed routed;
  routerUser = routed.config.systemd.services.llm-router.serviceConfig.DynamicUser;
  routerAfter = routed.config.systemd.services.llm-router.after;
  noRouterUnit = good.systemd.services ? llm-router;
  failedRouterWhileOff = failed (sysOf { cfg.llm.models.\"example-text.Q8_0\".router.priority = 3; });
  failedSameWeights = failed (sysOf {
    cfg.llm.router.enable = true;
    cfg.llm.models.\"example-vl.Q4_K_M\".router.whenSameWeights = \"keep-all\";
    cfg.llm.models.\"example-vl.Q4_K_M-solo\" = { repo = \"example/example-vl-GGUF\"; rev = z \"a\"; files.weights = { file = \"example-vl.Q4_K_M.gguf\"; sha256 = z \"1\"; }; };
  });
  failedPortClash = failed (sysOf { cfg.llm.router.enable = true; cfg.llm.router.port = 8080; });
  failedRouterAliasDup = failed (sysOf { cfg.llm.router.enable = true; cfg.llm.models.\"example-text.Q8_0\".router.aliases = [ \"vl-q4\" ]; });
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
ok("[example-mtp.Q6_K]\nmodel = " + d + "example-mtp.Q6_K.gguf\nspec-draft-model = " + d + "example-mtp.mtp-Q8_0.gguf\nspec-draft-n-max = 2\nspec-type = draft-mtp\n" in p, "mtp model: draft head routes to spec-draft-model with spec-type from its type")
ok("[example-split.Q4_K_M]\nmodel = " + d + "example-split.Q4_K_M-00001-of-00002.gguf\n\n" in p, "split weights: router gets part 1")
ok("example-pack" not in p, "basalt models stay out of the llama.cpp preset")
b = r["basalt"]
ok(b["models"] == [{"model": d + "example-NVFP4.basalt", "alias": "example-pack", "max-context": 65536, "kv": "int8", "ple-io": "ram"}], "basalt entry: pack path, alias, context, per-model settings")
ok(b["engine"] == {"idle-sleep": 300}, "basalt engine block from cfg.llm.basalt.settings")
ok(r["basaltEnabled"] is True and r["noBasalt"] is False, "basalt enabled only when a model uses it")
ok("basalt.service" in r["installBefore"] and "basalt.service" in r["installRequiredBy"], "install pass runs before basalt and is required by it")
ok("tmp.mount" in r["basaltAfter"] and "tmp.mount" in r["basaltRequires"], "basalt after and requires the mounts")
dl = r["downloads"]
ok(dl["example-mtp.mtp-Q8_0.gguf"]["urls"] == "https://huggingface.co/example/example-mtp-GGUF/resolve/" + "c"*64 + "/example-mtp.mtp-Q8_0.gguf", "mtp pin fetched at the parent model rev")
ok(sorted(dl) == sorted(["example-vl.Q4_K_M.gguf", "example-vl.Q8_0.gguf", "example-vl.mmproj-Q8_0.gguf", "example-text.Q8_0.gguf", "example-mtp.Q6_K.gguf", "example-mtp.mtp-Q8_0.gguf", "example-split.Q4_K_M-00001-of-00002.gguf", "example-split.Q4_K_M-00002-of-00002.gguf", "example-NVFP4.basalt"]), "one pin per distinct file (shared projector pinned once, every split part)")
ok(dl["example-text.Q8_0.gguf"]["dest"] == "models/example-text.Q8_0.gguf", "dest is models/<basename>")
ok(dl["example-text.Q8_0.gguf"]["urls"] == "https://huggingface.co/example/example-text-GGUF/resolve/" + "b"*64 + "/sub/example-text.Q8_0.gguf", "hf resolve URL keeps the repo path and rev")
ok(sorted(r["units"]) == ["llm-models-fetch", "llm-models-install"], "model-pins units (no verify without a schedule)")
ok("llama-cpp.service" in r["installBefore"] and "llama-cpp.service" in r["installRequiredBy"], "install pass runs before llama-cpp and is required by it")
ok("tmp.mount" in r["llamaAfter"], "llama-cpp after the mounts")
ok("tmp.mount" in r["llamaRequires"], "llama-cpp requires the mounts")
ok(r["llamaUser"] is True, "llama-cpp keeps DynamicUser")
ok(r["paths"]["example-vl.Q8_0"] == {"weights": [d + "example-vl.Q8_0.gguf"], "projector": d + "example-vl.mmproj-Q8_0.gguf"}, "modelPaths resolved")
ok(r["paths"]["example-mtp.Q6_K"] == {"weights": [d + "example-mtp.Q6_K.gguf"], "draft": d + "example-mtp.mtp-Q8_0.gguf"}, "modelPaths carry the draft head")
ok(r["paths"]["example-split.Q4_K_M"]["weights"] == [d + "example-split.Q4_K_M-00001-of-00002.gguf", d + "example-split.Q4_K_M-00002-of-00002.gguf"], "modelPaths list every split part in order")
ok({"d /tmp/llm-eval 0755 llm llm - -", "d /tmp/llm-eval/models 0755 llm llm - -"} <= set(r["tmpfiles"]), "dataDir and link dir owned by the pin user")
ok(r["userCreated"], "default pin user created")
ok(r["failedGood"] == [], "valid config: no failed assertions")
ok(any("unique" in m and "vision" in m for m in r["failedDupAlias"]), "duplicate alias rejected")
ok(any("different bytes" in m for m in r["failedConflict"]), "conflicting file name rejected")
ok(any("whitespace" in m for m in r["failedBadName"]), "invalid alias rejected")
ok(any(".gguf files" in m for m in r["failedNotGguf"]), "non-GGUF weights rejected by llama-cpp")
ok(any("draft type" in m and "bogus" not in m.split("(")[0] for m in r["failedDraftType"]), "unknown draft type rejected by llama-cpp")
ok(any("llama-cpp.aliases, not `alias` in settings" in m and "example-text.Q8_0" in m for m in r["failedAliasSetting"]), "alias in per-model llama-cpp settings rejected")
ok(any("llama-cpp.aliases, not `alias` in settings" in m for m in r["failedAliasGlobal"]), "alias in global llama-cpp settings rejected")
ok(any("other than their own provider" in m and "example-pack" in m for m in r["failedForeignAliases"]), "llama-cpp aliases on a basalt model rejected")
ok(any("other than their own provider" in m and "example-text.Q8_0" in m for m in r["failedForeignSettings"]), "basalt settings on a llama-cpp model rejected")
ok(any("unique" in m and "example-pack" in m for m in r["dupAcross"]), "names unique across providers")
ok(any("own drafters" in m for m in r["failedPackDraft"]), "basalt model with a separate draft rejected")
ok(any(".basalt packs" in m for m in r["failedNotPack"]), "non-pack weights rejected by basalt")
ok(r["failedBasaltBadName"] == [], "INI name rule applies to llama-cpp only")
ok(any("settings.model must be unset" in m for m in r["failedRouterOff"]), "router-disabling model setting rejected")
rc = r["routerConf"]
ok(r["routerFailed"] == [], "router config: no failed assertions")
ok(rc["host"] == "127.0.0.1" and rc["port"] == 8099 and rc["stateDir"] == "/var/lib/llm-router", "router listens where configured, state in its StateDirectory")
ok(rc["providers"] == {"llama-cpp": {"url": "http://127.0.0.1:8080", "unit": "llama-cpp.service"}, "basalt": {"url": "http://127.0.0.1:8082", "unit": "basalt.service"}}, "provider addresses from their services, wildcard bind reached on loopback")
vl = rc["models"]["example-vl.Q4_K_M"]
ok(vl["names"] == ["example-vl.Q4_K_M", "vl-q4", "vision", "vl"] and vl["priority"] == 5 and vl["provider"] == "llama-cpp", "router names: attribute name, native aliases, router aliases")
solo = rc["models"]["example-vl.Q4_K_M-solo"]
ok(solo["weightsKey"] == vl["weightsKey"] and solo["weightsKey"] != rc["models"]["example-vl.Q8_0"]["weightsKey"], "models pinning the same weights share a weights key")
ok(solo["settingsHash"] != vl["settingsHash"], "a different context gives a different settings hash")
ok(solo["needMiB"] == 20000 and solo["onLoad"] == "clear-all" and solo["whenSameWeights"] == "swap", "per-model router settings rendered")
ok(rc["models"]["example-pack"]["provider"] == "basalt", "basalt models routed too")
sc = {n: m["slotContext"] for n, m in rc["models"].items()}
ok(sc["example-vl.Q8_0"] == 32768 and sc["example-vl.Q4_K_M-solo"] == 131072, "slot context: the model context over the global c, auto slots share the whole window")
ok(sc["example-text.Q8_0"] == 32768, "slot context: a per-model c split across np slots")
ok(sc["example-mtp.Q6_K"] == 5632, "slot context: the global c split across np slots, padded to 256")
ok(sc["example-split.Q4_K_M"] == 12288, "slot context: a unified pool capped by kv-unified-per-slot")
ok(sc["example-vl.Q4_K_M"] is None and sc["example-pack"] is None, "slot context: none for the trained length (c = 0) or a basalt model")
ok(r["routerUser"] is True and "llama-cpp.service" in r["routerAfter"] and "basalt.service" in r["routerAfter"], "llm-router: DynamicUser, after its providers")
ok(r["noRouterUnit"] is False, "no router unit while the router is off")
ok(any("while cfg.llm.router is off" in m and "example-text.Q8_0" in m for m in r["failedRouterWhileOff"]), "router options while the router is off rejected")
ok(any("must agree on router.whenSameWeights" in m for m in r["failedSameWeights"]), "models sharing weights must agree on whenSameWeights")
ok(any("unique" in m and "vl-q4" in m for m in r["failedRouterAliasDup"]), "router aliases unique against every other name")
ok(any("distinct ports" in m and "cfg.llm.router.port = 8080" in m and "services.llama-cpp.settings.port = 8080" in m and "services.basalt.settings.server.port = 8080" in m for m in r["failedPortClash"]), "router and provider ports must differ")
ok(vl["weightsPaths"] == ["/tmp/llm-eval/models/example-vl.Q4_K_M.gguf"] and rc["models"]["example-split.Q4_K_M"]["weightsPaths"] == ["/tmp/llm-eval/models/example-split.Q4_K_M-00001-of-00002.gguf", "/tmp/llm-eval/models/example-split.Q4_K_M-00002-of-00002.gguf"], "router gets every weights path (split parts too)")
'
echo
echo "EVAL TEST PASSED"
