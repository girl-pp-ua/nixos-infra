{
  config,
  pkgs,
  lib,
  libx,
  ...
}:
let
  cfg = config.polaris.services.immich;

  idp = libx.idp {
    domain = config.polaris.services.kanidm.domain;
    inherit (cfg) client_id;
  };

  indexHtml = "${config.services.immich.package}/lib/node_modules/immich/build/www/index.html";
  indexHtmlPatched =
    let
      # if navigating to any admin page and not re-authenticated...
      # ...force reload so redirect properly takes over
      #
      # immich (3.4) treats an admin as logged out if GET /api/admin/config fails on load,
      # so fake an empty one while pomerium refuses it: 403 from caddy for its sign-in redirect,
      # or pomerium's own json 401 for fetches that accept json (immich's 401 has no request_id).
      # admin pages always reload (above), so they never see the fake
      script = ''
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
    pkgs.runCommand "immich-index.html" { } ''
      substitute ${indexHtml} $out \
        --replace-fail '</head>' ${lib.escapeShellArg "<script>${script}</script></head>"}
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
          IMMICH_CONFIG_FILE = config.security.nix-secrets.templates."immich.json".path;
          IMMICH_TELEMETRY_INCLUDE = "all";
          IMMICH_API_METRICS_PORT = toString cfg.metrics.apiPort;
          IMMICH_MICROSERVICES_METRICS_PORT = toString cfg.metrics.microservicesPort;
          XDG_CACHE_HOME = "/var/cache/immich"; # (for mesa shader cache)
        };
        machine-learning.environment = {
          # keep models loaded
          MACHINE_LEARNING_MODEL_TTL = "0";
          MACHINE_LEARNING_PRELOAD__CLIP__TEXTUAL = "ViT-B-32__openai";
        };
      };
      polaris.services.monitoring.exports = {
        immich-api.port = cfg.metrics.apiPort;
        immich-microservices.port = cfg.metrics.microservicesPort;
      };

      systemd.services.immich-server.serviceConfig = {
        CacheDirectory = "immich";
        BindReadOnlyPaths = [ "${indexHtmlPatched}:${indexHtml}" ];
      };

      users.users.${config.services.immich.user}.extraGroups = [
        "video"
        "render"
      ];

      security.nix-secrets.secrets."immich/clientSecret" = { };
      security.nix-secrets.templates."immich.json" = {
        mode = "0400";
        owner = config.services.immich.user;
        group = config.services.immich.group;
        content = builtins.toJSON {
          server.externalDomain = "https://${cfg.domain}";
          newVersionCheck.enabled = false;
          passwordLogin.enabled = false;
          oauth = {
            enabled = true;
            autoLaunch = true;
            issuerUrl = idp.oidc_discovery;
            accountManagementUrl = "https://${config.polaris.services.kanidm.domain}/ui/profile";
            clientId = "immich";
            clientSecret = config.security.nix-secrets.secrets."immich/clientSecret".templateKey;
            signingAlgorithm = "ES256";
            # profileSigningAlgorithm = "ES256";
          };
          ffmpeg = {
            accel = "vaapi";
            # hw decode tonemaps hdr via hwmap=derive_device=opencl isn't supported on amd (rocm)
            accelDecode = false;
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
      };

    })
  ];
}
