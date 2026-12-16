# Core: turns cfg.llm.models into one nixos-model-pins instance ("llm":
# units llm-models-fetch/-install/-verify) and resolves each model's
# file paths for the providers.
#
# Files are pinned once each, keyed by their basename and linked at
# <dataDir>/models/<basename>: models that share a file (two quants
# with the same vision projector) share its pin. A basename claimed
# with different bytes or a different origin is an eval-time error.
modelPinsLib:
{
  config,
  lib,
  ...
}:
let
  cfg = config.cfg.llm;
  linkDir = "models";

  filesOf =
    m:
    m.files.weights
    ++ lib.optional (m.files.projector != null) m.files.projector
    ++ lib.optional (m.files.draft != null) m.files.draft;

  rows = lib.concatLists (
    lib.mapAttrsToList (
      name: m:
      map (f: {
        model = name;
        base = baseNameOf f.file;
        origin = {
          inherit (m) source repo rev;
          inherit (f) file sha256;
        };
      }) (filesOf m)
    ) cfg.models
  );

  byBase = lib.groupBy (r: r.base) rows;
  conflicting = lib.attrNames (
    lib.filterAttrs (_: rs: lib.length (lib.unique (map (r: r.origin) rs)) > 1) byBase
  );

  pinOf =
    base: rs:
    let
      o = (lib.head rs).origin;
    in
    modelPinsLib.hfFetch {
      inherit (o)
        repo
        rev
        file
        sha256
        ;
      dest = "${linkDir}/${base}";
    };

  pathOf = f: "${cfg.dataDir}/${linkDir}/${baseNameOf f.file}";

  # Every name a model is served under, across providers and the
  # router: its attribute name, provider-native and router names.
  routeNames =
    lib.attrNames cfg.models
    ++ lib.concatMap (m: m.llama-cpp.aliases ++ m.router.aliases) (lib.attrValues cfg.models);
  # Options under a provider's key are that provider's: set on a model
  # another provider serves, they would be silently ignored.
  foreign = lib.attrNames (
    lib.filterAttrs (
      _: m:
      (m.provider != "llama-cpp" && (m.llama-cpp.aliases != [ ] || m.llama-cpp.settings != { }))
      || (m.provider != "basalt" && m.basalt.settings != { })
    ) cfg.models
  );

  dupRoutes = lib.unique (lib.filter (n: lib.count (x: x == n) routeNames > 1) routeNames);
  badBases = lib.filter (b: lib.hasPrefix "." b || b == "") (lib.attrNames byBase);
in
{
  config = lib.mkMerge [
    {
      cfg.llm.modelPaths = lib.mapAttrs (
        _: m:
        {
          weights = map pathOf m.files.weights;
        }
        // lib.optionalAttrs (m.files.projector != null) { projector = pathOf m.files.projector; }
        // lib.optionalAttrs (m.files.draft != null) { draft = pathOf m.files.draft; }
      ) cfg.models;
    }

    (lib.mkIf cfg.enable {
      cfg.model-pins.instances.llm = {
        inherit (cfg)
          dataDir
          user
          group
          requiresMounts
          verifySchedule
          ;
        tokenFiles.huggingface = cfg.huggingfaceTokenFile;
        downloads = lib.mapAttrs pinOf byBase;
      };

      # The pin root and link tree belong to the pin user (the fetch
      # pass writes links there); store blobs stay root-owned 0444.
      systemd.tmpfiles.rules = [
        "d ${cfg.dataDir} 0755 ${cfg.user} ${cfg.group} - -"
        "d ${cfg.dataDir}/${linkDir} 0755 ${cfg.user} ${cfg.group} - -"
      ];

      users.users = lib.optionalAttrs (cfg.user == "llm") {
        llm = {
          isSystemUser = true;
          inherit (cfg) group;
        };
      };
      users.groups = lib.optionalAttrs (cfg.group == "llm") { llm = { }; };

      assertions = [
        {
          assertion = foreign == [ ];
          message = "cfg.llm: these models set options under a provider key other than their own provider's, which would be ignored (${lib.concatStringsSep ", " foreign})";
        }
        {
          assertion = dupRoutes == [ ];
          message = "cfg.llm: every model name and alias must be unique across all models (${lib.concatStringsSep ", " dupRoutes})";
        }
        {
          assertion = conflicting == [ ];
          message = "cfg.llm: these file names are claimed with different bytes or origins — each linked file name must be one file (${lib.concatStringsSep ", " conflicting})";
        }
        {
          assertion = badBases == [ ];
          message = "cfg.llm: file names must not be empty or start with a dot (${lib.concatStringsSep ", " badBases})";
        }
      ];
    })
  ];
}
