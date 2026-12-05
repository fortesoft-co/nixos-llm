# cfg.llm.* — the whole option surface.
#
# A model is defined once, provider-neutrally: where its files come
# from (source/repo/rev + gguf/mmproj/mtp pins) and how clients address it
# (its attribute name, aliases), plus neutral serving hints (context).
# Provider-specific knobs live under the provider's own key, per model
# (models.<name>.llama-cpp) and globally (llama-cpp), so adding a
# provider never reshapes existing model definitions.
{ lib, ... }:
let
  inherit (lib) mkOption types;

  fileType = types.submodule {
    options = {
      file = mkOption {
        type = types.str;
        description = "Path of the file within the repository, at rev.";
      };
      sha256 = mkOption {
        type = types.str;
        description = "Expected sha256 of the file (64 hex).";
      };
    };
  };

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

    providers = mkOption {
      type = types.listOf (types.enum [ "llama-cpp" ]);
      default = [ "llama-cpp" ];
      description = "Providers that serve the models.";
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
            gguf = mkOption {
              type = fileType;
              description = "The weights file.";
            };
            mmproj = mkOption {
              type = types.nullOr fileType;
              default = null;
              description = "Vision projector file, for vision-capable models.";
            };
            mtp = mkOption {
              type = types.nullOr fileType;
              default = null;
              description = "Speculative-decoding draft head (MTP) file, for models that ship one.";
            };
            aliases = mkOption {
              type = types.listOf types.str;
              default = [ ];
              description = "Extra names clients may request the model by.";
            };
            context = mkOption {
              type = types.nullOr types.ints.positive;
              default = null;
              description = "Context size in tokens. null: the provider's default.";
            };
            llama-cpp.settings = settingsOption ''
              llama-server options for this model (long option names
              without the leading dashes, e.g. "n-cpu-moe"). Applied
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

    modelPaths = mkOption {
      type = types.attrsOf (types.attrsOf types.str);
      readOnly = true;
      description = ''
        Resolved absolute paths per model: { gguf; mmproj?; }. Set by
        the module, for providers and host-side tooling.
      '';
    };
  };
}
