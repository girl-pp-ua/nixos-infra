{
  config,
  pkgs,
  lib,
  libx,
  ...
}:
let
  cfg = config.polaris.services.immich;
  inherit (config.polaris.services) mail;

  idp = libx.idp {
    domain = config.polaris.services.kanidm.domain;
    inherit (cfg) client_id;
  };

  # changing this means re-running smart search on the whole library
  clipModel = "ViT-SO400M-16-SigLIP2-256__webli";

  webRoot = "${config.services.immich.package}/lib/node_modules/immich/build/www";
  webPatched =
    let
      # if navigating to any admin page and not re-authenticated...
      # ...force reload so redirect properly takes over
      script = ''
        localStorage.setItem('hide-backups-reminder', 'true');
        document.addEventListener('click', (e) => {
          const a = e.target.closest?.('a[href="/admin"], a[href^="/admin/"]');
          if (a) a.dataset.sveltekitReload = document.cookie.includes('_pomerium_pass=') ? 'off' : 'true';
        }, true);

        const nativeFetch = window.fetch;
        window.fetch = async (input, init) => {
          const res = await nativeFetch(input, init);
          const req = input instanceof Request ? input : null;
          const url = new URL(req ? req.url : input, location.href);
          const method = (init?.method ?? req?.method ?? 'GET').toUpperCase();
          if (method !== 'GET' || url.pathname !== '/api/admin/config') return res;
          const pomerium401 = res.status === 401 && await res.clone().json().then((b) => 'request_id' in b, () => false);
          if (res.status === 403 || pomerium401) {
            return new Response('{}', { status: 200, headers: { 'content-type': 'application/json' } });
          }
          return res;
        };
      '';
    in
    pkgs.runCommand "immich-web-patched"
      {
        nativeBuildInputs = [
          pkgs.jq
          pkgs.openssl
        ];
      }
      ''
        mkdir $out
        substitute ${webRoot}/index.html $out/index.html \
          --replace-fail '</head>' ${lib.escapeShellArg "<script>${script}</script></head>"}
        # inline scripts run only if their hash is in csp manifest
        hash=$(printf %s ${lib.escapeShellArg script} | openssl dgst -sha256 -binary | base64)
        jq -e --arg hash "'sha256-$hash'" '."script-src" |= (arrays | . + [ $hash ])' \
          ${webRoot}/.csp.json > $out/csp.json
      '';
in
{
  options.polaris.services.immich = libx.placement lib config cfg // {
    port = lib.mkOption {
      type = lib.types.int;
      default = 2283;
    };
    domain = lib.mkOption {
      type = lib.types.str;
      default = "photos.lunya.cc";
    };
    client_id = lib.mkOption {
      type = lib.types.str;
      default = "immich";
    };
    intraDomain = lib.mkOption {
      type = lib.types.str;
      default = "immich.polaris";
    };
    metrics = {
      apiPort = lib.mkOption {
        type = lib.types.port;
        default = 16150;
      };
      microservicesPort = lib.mkOption {
        type = lib.types.port;
        default = 16151;
      };
    };
  };

  config = lib.mkMerge [
    (lib.mkIf cfg.enable {
      polaris.services.caddy.sites.immich = {
        inherit (cfg) on edge;
        inherit (cfg) domain intraDomain;
        redirectFrom = [ "photos.girl.pp.ua" ];
        edgeConfig = ''
          import encode
          import norobot
        '';
        originConfig = ''
          import encode

          import pomerium_handle

          @admin {
            path /admin /admin/*
            path /api/admin/*
            path /api/system-config /api/system-config/*
            path /api/system-metadata /api/system-metadata/*
            path /api/jobs /api/jobs/* /api/queues /api/queues/*
            path /api/libraries /api/libraries/*
            path /api/server/statistics /api/server/license
            not path /api/admin/maintenance/status /api/admin/maintenance/login
          }
          handle @admin {
            import pomerium_secure_external
            reverse_proxy http://${config.services.immich.host}:${toString config.services.immich.port}
          }

          reverse_proxy http://${config.services.immich.host}:${toString config.services.immich.port}
        '';
      };
    })
    (lib.mkIf cfg.enabled-here {
      polaris.services.pomerium = {
        enable = true;
        routes.immich-admin = {
          inherit (cfg) domain;
          to = "http://${config.services.immich.host}:${toString config.services.immich.port}";
          group = "immich.role.admin";
        };
      };

      polaris.backup2 = {
        paths = [ config.services.immich.mediaLocation ];
        # (regenerated from the originals)
        exclude = [
          "${config.services.immich.mediaLocation}/thumbs"
          "${config.services.immich.mediaLocation}/encoded-video"
        ];
        postgresql.databases = [ config.services.immich.database.name ];
      };

      services.immich = {
        enable = true;
        # not localhost: node binds only ::1 for it, envoy (pomerium) then gets refused on 127.0.0.1
        host = "127.0.0.1";
        inherit (cfg) port;
        accelerationDevices = [
          "/dev/dri/renderD128"
          "/dev/dri/card1"
        ];
        environment = {
          IMMICH_ALLOW_SETUP = "false";
          IMMICH_TELEMETRY_INCLUDE = "all";
          IMMICH_API_METRICS_PORT = toString cfg.metrics.apiPort;
          IMMICH_MICROSERVICES_METRICS_PORT = toString cfg.metrics.microservicesPort;
          XDG_CACHE_HOME = "/var/cache/immich"; # (for mesa shader cache)
        };
        ignoreDBConfig = true;
        settings = {
          server.externalDomain = "https://${cfg.domain}";
          newVersionCheck.enabled = false;
          passwordLogin.enabled = false;
          oauth = {
            enabled = true;
            autoLaunch = true;
            issuerUrl = idp.oidc_discovery;
            accountManagementUrl = "https://${config.polaris.services.kanidm.domain}/ui/profile";
            clientId = "immich";
            clientSecret._secret = config.security.nix-secrets.secrets."immich/clientSecret".path;
            signingAlgorithm = "ES256";
            # profileSigningAlgorithm = "ES256";
          };
          notifications.smtp = {
            enabled = true;
            from = "Immich <photos@${mail.domain}>";
            transport = {
              host = config.polaris.hosts.${mail.on}.internal.fqdn;
              inherit (mail.submit) port;
              secure = false;
              # the cert is for the public name, wireguard encrypts it anyway
              ignoreCert = true;
            };
          };
          machineLearning.clip.modelName = clipModel;
          ffmpeg = {
            accel = "vaapi";
            # hw decode tonemaps hdr via hwmap=derive_device=opencl isn't supported on amd (rocm)
            accelDecode = false;
            targetResolution = "1080";
            realtime = {
              enabled = true;
              resolutions = [
                480
                720
                1080
              ];
              videoCodecs = [
                "h264"
                "hevc"
              ];
            };
          };
        };
        machine-learning.environment = {
          # keep models loaded
          MACHINE_LEARNING_MODEL_TTL = "0";
          MACHINE_LEARNING_PRELOAD__CLIP__TEXTUAL = clipModel;
        };
      };

      polaris.portUsers.${toString mail.submit.port} = [ config.services.immich.user ];

      polaris.services.monitoring.exports = {
        immich-api.port = cfg.metrics.apiPort;
        immich-microservices.port = cfg.metrics.microservicesPort;
      };

      systemd.services.immich-server.serviceConfig = {
        CacheDirectory = "immich";
        BindReadOnlyPaths = [
          "${webPatched}/index.html:${webRoot}/index.html"
          "${webPatched}/csp.json:${webRoot}/.csp.json"
        ];
      };

      users.users.${config.services.immich.user}.extraGroups = [
        "video"
        "render"
      ];

      security.nix-secrets.secrets."immich/clientSecret" = { };
    })
  ];
}
