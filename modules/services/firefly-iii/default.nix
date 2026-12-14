{
  config,
  pkgs,
  lib,
  libx,
  ...
}:
let
  cfg = config.polaris.services.firefly-iii;
  common = import ./common.nix { inherit config pkgs lib; };
  inherit (common) identityHeader;
  ff = config.services.firefly-iii;
  fireflySock = "${common.upstreamDir}/firefly-iii.sock";

  route =
    r:
    {
      inherit (cfg) domain;
      to = "unix://${fireflySock}";
    }
    // r;

  appConfig = {
    enable_exchange_rates = true;
    # firefly-sync2 stores the rates; firefly's own source stopped publishing
    enable_external_rates = false;
    enable_external_map = true;
    allow_webhooks = true;
  };

  dbName = "firefly-iii";
in
{
  imports = [
    ./sync2.nix
    ./pico
  ];

  options.polaris.services.firefly-iii = libx.placement lib config cfg // {
    domain = lib.mkOption {
      type = lib.types.str;
      default = "firefly.lunya.cc";
    };
    intraDomain = lib.mkOption {
      type = lib.types.str;
      default = "firefly.polaris";
    };
    port = lib.mkOption {
      type = lib.types.port;
      default = 16009;
      description = "Loopback port for server-side api calls (importers, bots).";
    };
    provisionSql = lib.mkOption {
      type = lib.types.lines;
      default = "";
      internal = true;
      description = "SQL run against the firefly db after every migration.";
    };
  };

  config = lib.mkMerge [
    (lib.mkIf cfg.enable {
      polaris.services.caddy.sites.firefly-iii = {
        inherit (cfg) on edge;
        inherit (cfg) domain intraDomain;
        intraRedirect = true;
        deviceCert = true;
        edgeConfig = ''
          import encode
          import norobot
        '';
        originConfig = ''
          import encode
          import norobot

          # only pomerium should set this one!!
          request_header -${identityHeader}

          import pomerium_handle
          import pomerium_secure
        '';
      };

      services.kanidm.provision = lib.mkIf config.polaris.services.kanidm.enabled-here {
        groups."firefly.access" = { };
      };
    })
    (lib.mkIf cfg.enabled-here {
      polaris.services.pomerium = {
        enable = true;
        routes = {
          firefly = route {
            group = "firefly.access";
            identityHeaders = true;
          };
          firefly-api = route {
            prefix = "/api/";
            group = "firefly.access";
            devices = [ "pixel10" ];
          };
        };
      };
      services.pomerium.settings.jwt_claims_headers.${identityHeader} = "email";

      users.groups.pomerium-upstream = { };
      systemd.services.pomerium.serviceConfig.SupplementaryGroups = [ "pomerium-upstream" ];
      systemd.tmpfiles.settings.pomerium-upstreams.${common.upstreamDir}.d = {
        user = config.services.caddy.user;
        group = "pomerium-upstream";
        mode = "0750";
      };

      services.caddy.virtualHosts = common.socketVhost 16010 fireflySock ff.package "firefly-iii" // {
        # token-only path for local clients, no remote_user login here
        "http://:${toString cfg.port}" = {
          listenAddresses = [ "127.0.0.1" ];
          extraConfig = ''
            request_header -${identityHeader}
            @api path /api/* /oauth/token
            handle @api {
              ${common.php ff.package "firefly-iii" ""}
            }
            respond 404
          '';
        };
      };

      services.firefly-iii = {
        enable = true;
        package = import ./package.nix {
          inherit pkgs lib;
          sidebarLinks =
            lib.optional cfg.sync2.enable {
              icon = "bi-arrow-repeat";
              text = "Sync data";
              url = "https://${cfg.sync2.domain}/";
            }
            ++ lib.optional cfg.pico.enable {
              icon = "bi-phone";
              text = "Pico";
              inherit (cfg.pico) url;
            };
        };
        poolConfig = common.caddyOwnsSocket;
        settings = {
          APP_URL = "https://${cfg.domain}";
          APP_KEY_FILE = config.security.nix-secrets.secrets."firefly-iii/appKey".path;
          TRUSTED_PROXIES = "127.0.0.1";
          COOKIE_SECURE = true;

          DB_CONNECTION = "pgsql";
          DB_DATABASE = dbName;
          DB_USERNAME = dbName;

          AUTHENTICATION_GUARD = "remote_user_guard";
          AUTHENTICATION_GUARD_HEADER = "HTTP_${
            lib.toUpper (lib.replaceStrings [ "-" ] [ "_" ] identityHeader)
          }";
        }
        # laravel only casts the string "true", a nix bool would land as "1"
        // lib.mapAttrs' (
          name: value: lib.nameValuePair (lib.toUpper name) (builtins.toJSON value)
        ) appConfig;
      };

      services.phpfpm.pools.firefly-iii.phpOptions.expose_php = "Off";
      systemd.services.phpfpm-firefly-iii.serviceConfig = {
        ProtectSystem = lib.mkForce "strict";
        ReadWritePaths = [ ff.dataDir ];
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

      # admin settings live in the db and are only seeded from env once
      polaris.services.firefly-iii.provisionSql = lib.concatStrings (
        lib.mapAttrsToList (name: value: ''
          UPDATE configuration SET data = '${builtins.toJSON value}', updated_at = now(), deleted_at = NULL WHERE name = '${name}';
          INSERT INTO configuration (name, data, created_at, updated_at)
            SELECT '${name}', '${builtins.toJSON value}', now(), now()
            WHERE NOT EXISTS (SELECT 1 FROM configuration WHERE name = '${name}');
        '') appConfig
      );

      systemd.services.firefly-iii-provision = {
        after = [ "firefly-iii-setup.service" ];
        requires = [ "firefly-iii-setup.service" ];
        wantedBy = [ "multi-user.target" ];
        path = [ config.services.postgresql.package ];
        serviceConfig = {
          Type = "oneshot";
          RemainAfterExit = true;
          User = ff.user;
        };
        script = ''
          psql -v ON_ERROR_STOP=1 firefly-iii <<'SQL'
          ${cfg.provisionSql}
          SQL
          ${lib.concatMapStrings (name: ''
            ${ff.package.phpPackage}/bin/php ${ff.package}/artisan cache:forget ff3-config-${name}
          '') (lib.attrNames appConfig)}
        '';
      };

      services.postgresql = {
        enable = true;
        ensureDatabases = [ dbName ];
        ensureUsers = [
          {
            name = dbName;
            ensureDBOwnership = true;
          }
        ];
      };

      polaris.backup2 = {
        paths = [ ff.dataDir ];
        postgresql.databases = [ dbName ];
      };

      security.nix-secrets.secrets."firefly-iii/appKey" = {
        owner = ff.user;
        group = ff.group;
        mode = "0400";
      };
    })
  ];
}
