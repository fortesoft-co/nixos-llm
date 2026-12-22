# The router (docs/router.md): tools/router.py as llm-router.service,
# with a config rendered from cfg.llm — every model's names, provider,
# room-making settings, a key for its weights (models pinning the same
# weights share it) and a hash of what its size depends on (a learned
# size from other settings is discarded), and for llama-cpp models the
# context one slot gets, which the router lists in /v1/models. Provider
# addresses come from their own services; a wildcard bind is reached on
# loopback.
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

  # The context one llama-server slot gets, as llama.cpp sizes it from
  # the preset (model section over [*]; a model's `context` is its `c`).
  # Slots default to auto: 4 sharing one unified KV, each up to the whole
  # window. Otherwise each slot gets its share, padded to 256 tokens;
  # kv-unified-per-slot caps a slot and, without a `c`, sizes the window.
  # null when the window is the GGUF's trained length (no `c`, or c = 0),
  # which is unknown at eval. --fit can still trim it at load.
  slotContext =
    m:
    let
      s = m.llama-cpp.settings;
      g = cfg.llama-cpp.settings;
      num =
        v:
        if builtins.isInt v then
          v
        else if builtins.isString v && builtins.match "-?[0-9]+" v != null then
          lib.toInt v
        else
          null;
      flag =
        v:
        if
          lib.elem v [
            true
            "true"
            "on"
            "1"
          ]
        then
          true
        else if
          lib.elem v [
            false
            "false"
            "off"
            "0"
          ]
        then
          false
        else
          null;
      firstOf = lib.findFirst (v: v != null) null;
      get =
        conv: keys: attrs:
        firstOf (map (k: conv (attrs.${k} or null)) keys);
      # a no- flag set to true turns the option off
      unifiedIn =
        attrs:
        firstOf [
          (get flag [ "kv-unified" "kvu" ] attrs)
          (lib.mapNullable (b: !b) (get flag [ "no-kv-unified" "no-kvu" ] attrs))
        ];
      inBoth =
        conv: keys:
        firstOf [
          (get conv keys s)
          (get conv keys g)
        ];

      ctx = firstOf [
        (get num [ "c" "ctx-size" ] s)
        m.context
        (get num [ "c" "ctx-size" ] g)
      ];
      parallel = inBoth num [
        "np"
        "parallel"
      ];
      auto = parallel == null || parallel < 0;
      slots = if auto then 4 else parallel;
      unified =
        auto
        ||
          firstOf [
            (unifiedIn s)
            (unifiedIn g)
          ] == true;
      cap = firstOf [
        (inBoth num [ "kv-unified-per-slot" ])
        0
      ];
      window =
        if ctx == null then
          (if cap > 0 then slots * cap else null)
        else if ctx == 0 then
          null
        else
          ctx;
      pad = x: (x + 255) / 256 * 256;
      seq = if unified then pad window else pad (pad window / slots);
    in
    if m.provider != "llama-cpp" || window == null then
      null
    else if cap > 0 then
      lib.min seq cap
    else
      seq;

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
      slotContext = slotContext m;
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
