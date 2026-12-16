# cfg.llm.* — the whole option surface.
#
# A model is defined once: where its files come from (source/repo/rev
# plus files.weights/projector/draft pins), which provider serves it,
# how clients address it (its attribute name, which every provider
# serves) and neutral serving hints (context).
#
# Files are pinned by role, not by format: the provider decides what
# format each role must be, so a new provider or draft kind is a new
# value, never a new option.
#
# Anything only a provider supports lives under that provider's key,
# so where an option sits says which providers support it: per model
# (models.<name>.<provider>: llama-cpp.aliases, llama-cpp.settings,
# basalt.settings) and globally (<provider>.settings).
{ lib, ... }:
let
  inherit (lib) mkOption types;

  fileOptions = {
    file = mkOption {
      type = types.str;
      description = "Path of the file within the repository, at rev.";
    };
    sha256 = mkOption {
      type = types.str;
      description = "Expected sha256 of the file (64 hex).";
    };
  };

  fileType = types.submodule { options = fileOptions; };

  # Weights: one file, or the parts of a split file (part 1 first). A
  # single file is wrapped into a one-part list (coercedTo cannot take
  # a submodule as its source type, so plain attrs stand in for it; the
  # list's fileType still checks every part).
  weightsType = types.coercedTo (types.attrsOf types.str) lib.singleton (
    types.nonEmptyListOf fileType
  );

  draftType = types.submodule {
    options = fileOptions // {
      type = mkOption {
        type = types.str;
        example = "mtp";
        description = ''
          Kind of draft head ("mtp", "dflash2", "eagle3", ...). Each
          provider accepts the kinds it can run.
        '';
      };
    };
  };

  providerNames = [
    "llama-cpp"
    "basalt"
  ];

  # Values a provider setting may take (rendered per provider).
  settingType = types.oneOf [
    types.bool
    types.int
    types.float
    types.str
  ];

  settingsOption =
    description:
    mkOption {
      type = types.attrsOf settingType;
      default = { };
      inherit description;
    };
in
{
  options.cfg.llm = {
    enable = lib.mkEnableOption "pinned LLM models and their serving providers";

    dataDir = mkOption {
      type = types.str;
      description = ''
        Pin root, outside the nix store: the content-addressed store
        and the model links (<dataDir>/models/<file>) live here.
      '';
    };

    user = mkOption {
      type = types.str;
      default = "llm";
      description = ''
        User that runs the fetch/verify passes and owns the link tree.
        Created automatically when left at the default.
      '';
    };

    group = mkOption {
      type = types.str;
      default = "llm";
      description = "Group of the pin user. Created automatically when left at the default.";
    };

    requiresMounts = mkOption {
      type = types.listOf types.str;
      default = [ ];
      description = ''
        Mount units dataDir lives on: the pin passes and every enabled
        provider wait for them and stop with them.
      '';
    };

    verifySchedule = mkOption {
      type = types.nullOr types.str;
      default = null;
      example = "weekly";
      description = ''
        systemd calendar expression for the full store re-hash
        (llm-models-verify). null: no verify timer.
      '';
    };

    huggingfaceTokenFile = mkOption {
      type = types.nullOr types.str;
      default = null;
      description = ''
        File holding a Hugging Face token, read at download time; only
        needed for gated repositories. Sent to Hugging Face only.
      '';
    };

    models = mkOption {
      default = { };
      description = ''
        Models to pin and serve. The attribute name is the model's
        route name: what clients request it by.
      '';
      type = types.attrsOf (
        types.submodule {
          options = {
            provider = mkOption {
              type = types.enum providerNames;
              default = "llama-cpp";
              description = "Provider that serves the model.";
            };
            source = mkOption {
              type = types.enum [ "huggingface" ];
              default = "huggingface";
              description = "Where the files come from.";
            };
            repo = mkOption {
              type = types.str;
              description = "Repository the files live in (owner/name).";
            };
            rev = mkOption {
              type = types.str;
              description = "Full commit hash the files are pinned to.";
            };
            files = {
              weights = mkOption {
                type = weightsType;
                description = ''
                  The weights: one file, or a list of the parts of a
                  split file, part 1 first. Its format is the
                  provider's (GGUF for llama-cpp, a .basalt pack for
                  basalt).
                '';
              };
              projector = mkOption {
                type = types.nullOr fileType;
                default = null;
                description = "Vision projector, for vision-capable models.";
              };
              draft = mkOption {
                type = types.nullOr draftType;
                default = null;
                description = "Speculative-decoding draft head, for models that ship one as a separate file.";
              };
            };
            context = mkOption {
              type = types.nullOr types.ints.positive;
              default = null;
              description = "Context size in tokens. null: the provider's default.";
            };
            llama-cpp.aliases = mkOption {
              type = types.listOf types.str;
              default = [ ];
              description = ''
                Extra names llama-server answers to for this model,
                besides its attribute name (the preset's `alias`).
              '';
            };
            llama-cpp.settings = settingsOption ''
              llama-server options for this model (long option names
              without the leading dashes, e.g. "n-cpu-moe"). Applied
              after the neutral fields, so they win.
            '';
            basalt.settings = settingsOption ''
              Fields of this model's entry in basalt_config.json's
              `models` list (e.g. "kv", "ple-io", "vision"). Applied
              after the neutral fields, so they win.
            '';
          };
        }
      );
    };

    llama-cpp.settings = settingsOption ''
      llama-server options every model inherits (the router preset's
      [*] section; long option names without the leading dashes).
      Server-wide flags such as host, port and models-max belong in
      services.llama-cpp.settings.
    '';

    basalt.settings = settingsOption ''
      Basalt engine options every model takes (basalt_config.json's
      `engine` block; a model's own value wins). Server-wide settings
      such as host and port belong in services.basalt.settings.server.
    '';

    modelPaths = mkOption {
      type = types.attrsOf (types.attrsOf (types.either types.str (types.listOf types.str)));
      readOnly = true;
      description = ''
        Resolved absolute paths per model: { weights = [ part ... ];
        projector?; draft?; }. Set by the module, for providers and
        host-side tooling.
      '';
    };
  };
}
