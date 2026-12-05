# Provider: llama.cpp's llama-server in router mode, through nixpkgs'
# services.llama-cpp. The module renders a models preset (INI) — a
# [*] section from cfg.llm.llama-cpp.settings, then one section per
# model named after it — and points the router at it. No `model`
# setting: that would turn the router off.
#
# Server-wide settings (package, host, port, models-max, openFirewall)
# stay on services.llama-cpp, set by the host.
#
# Security: llama-server's experimental built-in tools (--tools,
# --agent) can run shell commands. This module never enables them;
# don't, on an unauthenticated network-facing endpoint.
{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.cfg.llm;
  enabled = cfg.enable && lib.elem "llama-cpp" cfg.providers;

  render = v: if builtins.isBool v then lib.boolToString v else toString v;

  section =
    name: attrs:
    "[${name}]\n"
    + lib.concatStrings (lib.mapAttrsToList (k: v: "${k} = ${render v}\n") attrs)
    + "\n";

  modelSection =
    name: m:
    let
      paths = cfg.modelPaths.${name};
    in
    section name (
      { model = paths.gguf; }
      // lib.optionalAttrs (paths ? mmproj) { inherit (paths) mmproj; }
      // lib.optionalAttrs (paths ? mtp) { spec-draft-model = paths.mtp; }
      // lib.optionalAttrs (m.aliases != [ ]) { alias = lib.concatStringsSep "," m.aliases; }
      // lib.optionalAttrs (m.context != null) { c = m.context; }
      // m.llama-cpp.settings
    );

  preset = pkgs.writeText "llm-models.ini" (
    "version = 1\n\n"
    + section "*" cfg.llama-cpp.settings
    + lib.concatStrings (lib.mapAttrsToList modelSection cfg.models)
  );
in
{
  config = lib.mkIf enabled {
    services.llama-cpp = {
      enable = lib.mkDefault true;
      settings.models-preset = preset;
    };

    # llama-cpp starts only once every pinned file is placed.
    cfg.model-pins.instances.llm.consumedBy = [ "llama-cpp.service" ];

    systemd.services.llama-cpp = {
      after = cfg.requiresMounts;
      requires = cfg.requiresMounts;
    };

    assertions = [
      {
        assertion = !(config.services.llama-cpp.settings ? model);
        message = "cfg.llm (llama-cpp): services.llama-cpp.settings.model must be unset — the models are served through the router preset";
      }
    ];
  };
}
