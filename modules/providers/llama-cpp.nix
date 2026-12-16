# Provider: llama.cpp's llama-server in router mode, through nixpkgs'
# services.llama-cpp. The module renders a models preset (INI) — a
# [*] section from cfg.llm.llama-cpp.settings, then one section per
# model this provider serves, named after it — and points the router
# at it. No `model` setting: that would turn the router off.
#
# Files: weights are GGUF (a split GGUF is passed by its first part;
# llama.cpp finds the rest beside it), the projector is the mmproj, a
# draft head goes to spec-draft-model with spec-type draft-<type>.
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
  models = lib.filterAttrs (_: m: m.provider == "llama-cpp") cfg.models;
  enabled = cfg.enable && models != { };

  # Draft kinds llama-server runs from a separate file (--spec-type draft-<kind>).
  draftTypes = [
    "mtp"
    "eagle3"
    "dflash"
    "dflash2"
    "dspark"
    "simple"
  ];

  # Route names and aliases: anything a preset section name and the
  # comma-separated alias list can carry verbatim.
  nameOk = n: builtins.match "[^],;#=[:space:][]+" n != null;
  routeNames = lib.attrNames models ++ lib.concatMap (m: m.llama-cpp.aliases) (lib.attrValues models);
  badNames = lib.filter (n: !nameOk n) routeNames;

  notGguf = lib.attrNames (
    lib.filterAttrs (
      _: m:
      !lib.all (f: lib.hasSuffix ".gguf" f.file) (
        m.files.weights ++ lib.optional (m.files.projector != null) m.files.projector
      )
    ) models
  );
  badDrafts = lib.attrNames (
    lib.filterAttrs (_: m: m.files.draft != null && !lib.elem m.files.draft.type draftTypes) models
  );

  # `alias` set through settings would bypass llama-cpp.aliases (and
  # the name checks): refused, in the [*] section and per model.
  aliasInSettings =
    lib.optional (cfg.llama-cpp.settings ? alias) "llama-cpp.settings"
    ++ lib.mapAttrsToList (n: _: "models.${n}.llama-cpp.settings") (
      lib.filterAttrs (_: m: m.llama-cpp.settings ? alias) models
    );

  render = v: if builtins.isBool v then lib.boolToString v else toString v;

  section =
    name: attrs:
    "[${name}]\n" + lib.concatStrings (lib.mapAttrsToList (k: v: "${k} = ${render v}\n") attrs) + "\n";

  modelSection =
    name: m:
    let
      paths = cfg.modelPaths.${name};
    in
    section name (
      {
        model = lib.head paths.weights;
      }
      // lib.optionalAttrs (paths ? projector) { mmproj = paths.projector; }
      // lib.optionalAttrs (paths ? draft) {
        spec-draft-model = paths.draft;
        spec-type = "draft-${m.files.draft.type}";
      }
      // lib.optionalAttrs (m.llama-cpp.aliases != [ ]) {
        alias = lib.concatStringsSep "," m.llama-cpp.aliases;
      }
      // lib.optionalAttrs (m.context != null) { c = m.context; }
      // m.llama-cpp.settings
    );

  preset = pkgs.writeText "llm-models.ini" (
    "version = 1\n\n"
    + section "*" cfg.llama-cpp.settings
    + lib.concatStrings (lib.mapAttrsToList modelSection models)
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
      {
        assertion = badNames == [ ];
        message = "cfg.llm (llama-cpp): model names and aliases must not contain whitespace or any of ] [ , ; # = (${lib.concatStringsSep ", " badNames})";
      }
      {
        assertion = aliasInSettings == [ ];
        message = "cfg.llm (llama-cpp): set extra names with models.<name>.llama-cpp.aliases, not `alias` in settings (${lib.concatStringsSep ", " aliasInSettings})";
      }
      {
        assertion = notGguf == [ ];
        message = "cfg.llm (llama-cpp): weights and projector must be .gguf files (${lib.concatStringsSep ", " notGguf})";
      }
      {
        assertion = badDrafts == [ ];
        message = "cfg.llm (llama-cpp): draft type must be one of ${lib.concatStringsSep ", " draftTypes} (${lib.concatStringsSep ", " badDrafts})";
      }
    ];
  };
}
