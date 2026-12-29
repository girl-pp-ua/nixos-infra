{
  config,
  pkgs,
  lib,
  ...
}:
let
  cfg = config.polaris.services.firefly-iii;
  pcfg = cfg.pico;
  common = import ../common.nix { inherit config pkgs lib; };
  dataDir = "/var/lib/firefly-pico";
  user = "firefly-pico";
  pkg = pkgs.callPackage ./package.nix { inherit dataDir; };
  php = "${pkg.phpPackage}/bin/php";
  sock = "${common.upstreamDir}/firefly-pico.sock";
  appKey = config.security.nix-secrets.secrets."firefly-pico/appKey".path;
  gateway = config.polaris.services.llms.claude-gateway;

  env = {
    APP_ENV = "production";
    APP_DEBUG = "false";
    APP_URL = "https://${pcfg.domain}";
    FIREFLY_URL = "http://127.0.0.1:${toString cfg.port}";
    DB_CONNECTION = "pgsql";
    DB_HOST = "/run/postgresql";
    DB_DATABASE = "firefly-pico";
    DB_USERNAME = "firefly-pico";
    # the queue only carries voice transcription, which is off
    QUEUE_CONNECTION = "sync";
    CACHE_DRIVER = "file";
    CACHE_STORE = "file";
    SESSION_DRIVER = "file";
    LOG_CHANNEL = "stderr";
  }
  // lib.optionalAttrs (gateway.enable && lib.elem config.networking.hostName gateway.clients) {
    ASSISTANT_LLM_ENDPOINT = "${gateway.localUrl}/v1/chat/completions";
    ASSISTANT_LLM_MODEL = "claude-sonnet-5-5";
  };
  exportEnv = lib.concatStrings (
    lib.mapAttrsToList (n: v: "export ${n}=${lib.escapeShellArg v}\n") env
  );

  dbName = "firefly-pico";
in
{
  options.polaris.services.firefly-iii.pico = {
    enable = lib.mkEnableOption "Firefly Pico, a phone friendly firefly frontend";
    domain = lib.mkOption {
      type = lib.types.str;
      default = "pico.firefly.lunya.cc";
    };
    url = lib.mkOption {
      type = lib.types.str;
      readOnly = true;
      default = "https://${pcfg.domain}/";
    };
  };

  config = lib.mkMerge [
    (lib.mkIf (cfg.enable && pcfg.enable) {
      polaris.services.caddy.sites.firefly-pico = {
        inherit (cfg) on edge;
        inherit (pcfg) domain;
        edgeConfig = ''
          import encode
          import norobot
        '';
        originConfig = ''
          import encode
          import norobot
          import pomerium_handle
          import pomerium_secure
        '';
      };
    })
    (lib.mkIf (cfg.enabled-here && pcfg.enable) {
      polaris.services.pomerium.routes.firefly-pico = {
        inherit (pcfg) domain;
        to = "unix://${sock}";
        group = "firefly.access";
      };

      services.caddy.virtualHosts."http://:16011".extraConfig = ''
        bind unix/${sock}|0666
        handle /api/* {
          root * ${pkg}/public
          php_fastcgi unix/${config.services.phpfpm.pools.firefly-pico.socket} {
            env HTTPS on
          }
        }
        handle {
          root * ${pkg.front}
          # setup for nuxt with ssr off
          try_files {path} {path}/index.html /200.html
          file_server {
            precompressed br gzip
          }
        }
      '';

      polaris.portUsers.${toString gateway.localPort} = [ user ];

      users.users.${user} = {
        isSystemUser = true;
        group = user;
      };
      users.groups.${user} = { };

      services.phpfpm.pools.firefly-pico = {
        inherit user;
        group = user;
        phpPackage = pkg.phpPackage;
        phpEnv = env;
        phpOptions.expose_php = "Off";
        settings = {
          "pm" = "dynamic";
          "pm.max_children" = 8;
          "pm.start_servers" = 2;
          "pm.min_spare_servers" = 1;
          "pm.max_spare_servers" = 3;
          "catch_workers_output" = true;
        }
        // common.caddyOwnsSocket;
      };

      systemd.tmpfiles.settings.firefly-pico =
        lib.genAttrs
          [
            dataDir
            "${dataDir}/cache"
            "${dataDir}/storage"
            "${dataDir}/storage/app"
            "${dataDir}/storage/app/custom-icons"
            "${dataDir}/storage/framework"
            "${dataDir}/storage/framework/cache"
            "${dataDir}/storage/framework/sessions"
            "${dataDir}/storage/framework/views"
            "${dataDir}/storage/logs"
          ]
          (_: {
            d = {
              inherit user;
              group = user;
              mode = "0700";
            };
          });

      # config:cache bakes the app key in, so fpm never sees the secret file
      systemd.services.firefly-pico-setup = {
        description = "Firefly Pico setup";
        after = [
          "postgresql.service"
          "postgresql-setup.service"
          "systemd-tmpfiles-setup.service"
        ];
        requires = [ "postgresql.service" ];
        before = [ "phpfpm-firefly-pico.service" ];
        requiredBy = [ "phpfpm-firefly-pico.service" ];
        wantedBy = [ "multi-user.target" ];
        restartTriggers = [ pkg ];
        serviceConfig = {
          Type = "oneshot";
          RemainAfterExit = true;
          User = user;
          Group = user;
          UMask = "0077";
          ReadWritePaths = [ dataDir ];
          ProtectSystem = "strict";
        };
        script = ''
          ${exportEnv}
          export APP_KEY="$(cat ${appKey})"
          cd ${pkg}
          ${php} artisan package:discover
          ${php} artisan migrate --force --isolated
          ${php} artisan config:cache
          ${php} artisan route:cache
        '';
      };

      systemd.services.phpfpm-firefly-pico = {
        restartTriggers = [ pkg ];
        serviceConfig = {
          ProtectSystem = lib.mkForce "strict";
          ReadWritePaths = [ dataDir ];
          IPAddressDeny = [
            "10.0.0.0/8"
            "100.64.0.0/10"
            "172.16.0.0/12"
            "192.168.0.0/16"
            "link-local"
            "fc00::/7"
          ];
          IPAddressAllow = "localhost";
        };
      };

      services.postgresql = {
        enable = true;
        ensureDatabases = [
          dbName
        ];
        ensureUsers = [
          {
            name = dbName;
            ensureDBOwnership = true;
          }
        ];
      };

      polaris.backup2 = {
        paths = [ "${dataDir}/storage/app" ];
        postgresql.databases = [ dbName ];
      };

      security.nix-secrets.secrets."firefly-pico/appKey" = {
        owner = user;
        group = user;
        mode = "0400";
      };
    })
  ];
}
