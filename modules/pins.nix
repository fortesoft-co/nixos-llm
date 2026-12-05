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

  # Route names and aliases: anything a router section name and the
  # comma-separated alias list can carry verbatim.
  nameOk = n: builtins.match "[^],;#=[:space:][]+" n != null;

  filesOf =
    m:
    [ m.gguf ] ++ lib.optional (m.mmproj != null) m.mmproj ++ lib.optional (m.mtp != null) m.mtp;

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

  routeNames = lib.attrNames cfg.models ++ lib.concatMap (m: m.aliases) (lib.attrValues cfg.models);
  dupRoutes = lib.unique (lib.filter (n: lib.count (x: x == n) routeNames > 1) routeNames);
  badNames = lib.filter (n: !nameOk n) routeNames;
  badBases = lib.filter (b: lib.hasPrefix "." b || b == "") (lib.attrNames byBase);
in
{
  config = lib.mkMerge [
    {
      cfg.llm.modelPaths = lib.mapAttrs (
        _: m: { gguf = pathOf m.gguf; } // lib.optionalAttrs (m.mmproj != null) { mmproj = pathOf m.mmproj; } // lib.optionalAttrs (m.mtp != null) { mtp = pathOf m.mtp; }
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
          assertion = badNames == [ ];
          message = "cfg.llm: model names and aliases must not contain whitespace or any of ] [ , ; # = (${lib.concatStringsSep ", " badNames})";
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
