# The router (docs/router.md): tools/router.py as llm-router.service,
# with a config rendered from cfg.llm — every model's names, provider,
# room-making settings, a key for its weights (models pinning the same
# weights share it) and a hash of what its size depends on (a learned
# size from other settings is discarded). Provider addresses come from
# their own services; a wildcard bind is reached on loopback.
{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.cfg.llm;
  rcfg = cfg.router;

  defaults = {
    aliases = [ ];
    needMiB = null;
    onLoad = "make-room";
    priority = 0;
    whenSameWeights = "swap";
  };

  loopback =
    h:
    if
      lib.elem h [
        "0.0.0.0"
        "::"
        ""
      ]
    then
      "127.0.0.1"
    else
      h;
  usedProviders = lib.unique (lib.mapAttrsToList (_: m: m.provider) cfg.models);

  providerSpecs = {
    llama-cpp = {
      url = "http://${loopback config.services.llama-cpp.settings.host}:${toString config.services.llama-cpp.settings.port}";
      unit = "llama-cpp.service";
    };
    basalt = {
      url = "http://${loopback config.services.basalt.settings.server.host}:${toString config.services.basalt.settings.server.port}";
      unit = "basalt.service";
    };
  };

  weightsKey = m: builtins.hashString "sha256" (lib.concatMapStrings (f: f.sha256) m.files.weights);

  settingsHash =
    m:
    builtins.hashString "sha256" (
      builtins.toJSON {
        inherit (m) provider context files;
        settings = m.${m.provider}.settings;
        global = cfg.${m.provider}.settings;
      }
    );

  routerConfig = {
    inherit (rcfg)
      host
      port
      gpu
      marginMiB
      loadTimeoutSeconds
      ;
    apiKeyFile =
      if rcfg.apiKeyFile == null then null else "/run/credentials/llm-router.service/api-key";
    stateDir = "/var/lib/llm-router";
    providers = lib.genAttrs usedProviders (p: providerSpecs.${p});
    models = lib.mapAttrs (name: m: {
      inherit (m) provider;
      names = [ name ] ++ m.llama-cpp.aliases ++ m.router.aliases;
      inherit (m.router)
        needMiB
        onLoad
        priority
        whenSameWeights
        ;
      weightsKey = weightsKey m;
      weightsPaths = cfg.modelPaths.${name}.weights;
      settingsHash = settingsHash m;
    }) cfg.models;
  };

  configFile = pkgs.writeText "llm-router.json" (builtins.toJSON routerConfig);

  # models sharing weights must agree on whenSameWeights
  byWeights = lib.groupBy (n: weightsKey cfg.models.${n}) (lib.attrNames cfg.models);
  disagreeing = lib.concatLists (
    lib.filter (ns: lib.length (lib.unique (map (n: cfg.models.${n}.router.whenSameWeights) ns)) > 1) (
      lib.attrValues byWeights
    )
  );

  routerSetWhileOff = lib.attrNames (lib.filterAttrs (_: m: m.router != defaults) cfg.models);

  # the router and the providers it fronts each need their own port
  ports = [
    {
      what = "cfg.llm.router.port";
      port = rcfg.port;
    }
  ]
  ++ lib.optional (lib.elem "llama-cpp" usedProviders) {
    what = "services.llama-cpp.settings.port";
    port = config.services.llama-cpp.settings.port;
  }
  ++ lib.optional (lib.elem "basalt" usedProviders) {
    what = "services.basalt.settings.server.port";
    port = config.services.basalt.settings.server.port;
  };
  clashing = lib.filter (p: lib.count (q: q.port == p.port) ports > 1) ports;
in
{
  config = lib.mkMerge [
    {
      assertions = [
        {
          assertion = rcfg.enable || routerSetWhileOff == [ ];
          message = "cfg.llm: these models set router options while cfg.llm.router is off, where they do nothing (${lib.concatStringsSep ", " routerSetWhileOff})";
        }
      ];
    }

    (lib.mkIf (cfg.enable && rcfg.enable) {
      systemd.services.llm-router = {
        description = "nixos-llm router";
        wantedBy = [ "multi-user.target" ];
        after = [ "network.target" ] ++ map (p: providerSpecs.${p}.unit) usedProviders;
        wants = map (p: providerSpecs.${p}.unit) usedProviders;
        environment = {
          # nvidia-smi comes with the driver, through the system profile
          LLM_ROUTER_NVIDIA_SMI = "/run/current-system/sw/bin/nvidia-smi";
          PYTHONUNBUFFERED = "1";
        };
        serviceConfig = {
          ExecStart = "${pkgs.python3.interpreter} ${../tools/router.py} --config ${configFile}";
          DynamicUser = true;
          StateDirectory = "llm-router";
          LoadCredential = lib.optional (rcfg.apiKeyFile != null) "api-key:${rcfg.apiKeyFile}";
          Restart = "on-failure";
          RestartSec = 5;
          # nvidia-smi needs the GPU device nodes; the provider processes'
          # /proc entries (cgroup, cmdline) attribute memory to models
          PrivateDevices = false;
          NoNewPrivileges = true;
          ProtectSystem = "strict";
          ProtectHome = true;
          PrivateTmp = true;
          ProtectKernelTunables = true;
          ProtectKernelModules = true;
          ProtectControlGroups = true;
          RestrictNamespaces = true;
          LockPersonality = true;
          RestrictRealtime = true;
          SystemCallArchitectures = "native";
          RestrictAddressFamilies = [
            "AF_INET"
            "AF_INET6"
            "AF_UNIX"
          ];
        };
      };

      networking.firewall.allowedTCPPorts = lib.optional rcfg.openFirewall rcfg.port;

      assertions = [
        {
          assertion = clashing == [ ];
          message = "cfg.llm: the router and its providers need distinct ports (${
            lib.concatMapStringsSep ", " (p: "${p.what} = ${toString p.port}") clashing
          })";
        }
        {
          assertion = disagreeing == [ ];
          message = "cfg.llm: models pinning the same weights must agree on router.whenSameWeights (${lib.concatStringsSep ", " disagreeing})";
        }
      ];
    })
  ];
}
