# Provider: Basalt's server, through nixos-basalt's services.basalt.
# One entry per model this provider serves in basalt_config.json's
# `models` list (Basalt's own router: one model loaded at a time,
# swapped on request), and cfg.llm.basalt.settings as the `engine`
# block every model takes.
#
# Files: weights are a .basalt pack (a split pack is passed by its
# first part). A pack carries its own drafters and vision encoder, so
# a separate projector or draft file is refused.
#
# Names: Basalt gives a model one name besides its file name (`alias`),
# which the attribute name takes.
#
# Server-wide settings (package, host, port, model-cache-mib,
# apiKeyFile, openFirewall) stay on services.basalt, set by the host.
{
  config,
  lib,
  ...
}:
let
  cfg = config.cfg.llm;
  models = lib.filterAttrs (_: m: m.provider == "basalt") cfg.models;
  enabled = cfg.enable && models != { };

  names = pred: lib.attrNames (lib.filterAttrs (_: pred) models);
  withExtraFiles = names (m: m.files.projector != null || m.files.draft != null);
  notPack = names (m: !lib.all (f: lib.hasSuffix ".basalt" f.file) m.files.weights);

  entry =
    name: m:
    {
      model = lib.head cfg.modelPaths.${name}.weights;
      alias = name;
    }
    // lib.optionalAttrs (m.context != null) { max-context = m.context; }
    // m.basalt.settings;
in
{
  config = lib.mkIf enabled {
    services.basalt = {
      enable = lib.mkDefault true;
      settings = {
        models = lib.mapAttrsToList entry models;
        engine = lib.mkIf (cfg.basalt.settings != { }) cfg.basalt.settings;
      };
    };

    # basalt starts only once every pinned file is placed.
    cfg.model-pins.instances.llm.consumedBy = [ "basalt.service" ];

    systemd.services.basalt = {
      after = cfg.requiresMounts;
      requires = cfg.requiresMounts;
    };

    assertions = [
      {
        assertion = withExtraFiles == [ ];
        message = "cfg.llm (basalt): a .basalt pack carries its own drafters and vision encoder — remove files.projector and files.draft (${lib.concatStringsSep ", " withExtraFiles})";
      }
      {
        assertion = notPack == [ ];
        message = "cfg.llm (basalt): weights must be .basalt packs (${lib.concatStringsSep ", " notPack})";
      }
    ];
  };
}
