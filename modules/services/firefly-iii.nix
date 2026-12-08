{
  config,
  pkgs,
  lib,
  libx,
  ...
}:
let
  cfg = config.polaris.services.firefly-iii;
  identityHeader = "X-Pomerium-Claim-Email";
  upstreamDir = "/run/pomerium-upstreams";
  fireflySock = "${upstreamDir}/firefly-iii.sock";
  importerSock = "${upstreamDir}/firefly-iii-data-importer.sock";

  route =
    r:
    {
      inherit (cfg) domain;
      to = "unix://${fireflySock}";
    }
    // r;
  php = pkg: pool: fastcgiExtra: ''
    root * ${pkg}/public
    php_fastcgi unix/${config.services.phpfpm.pools.${pool}.socket} {
      ${fastcgiExtra}
    }
    file_server
  '';
  socketVhost = port: sock: pkg: pool: {
    "http://:${toString port}".extraConfig = ''
      bind unix/${sock}|0666
      ${php pkg pool "env HTTPS on"}
    '';
  };
  # add "import data" link to the importer under export in the sidebar
  fireflyPackage = lib.makeOverridable (
    args:
    let
      base = pkgs.firefly-iii.override args;
      sidebar = "resources/views/components/layout/sidebar.blade.php";
      exportItem = "<p>{{ __('firefly.export_data_menu') }}</p>";
      importItem = lib.concatStrings [
        "</a></li><li class=\"nav-item\">"
        "<a href=\"https://${cfg.importer.domain}/\" class=\"nav-link\">"
        "<em class=\"nav-icon bi bi-download\"></em><p>Import data</p>"
      ];

      # passp ort's /oauth/authorize wants a StatefulGuard, so the importer's oauth login 500s.
      # https://github.com/firefly-iii/firefly-iii/issues/6619
      guard = "app/Support/Authentication/RemoteUserGuard.php";
      guardClass = "class RemoteUserGuard implements Guard\n{";
      guardPatched = ''
        class RemoteUserGuard implements \Illuminate\Contracts\Auth\StatefulGuard
        {
            public function attempt(array $credentials = [], $remember = false): bool { return false; }
            public function once(array $credentials = []): bool { return false; }
            public function login(Authenticatable $user, $remember = false): void { $this->setUser($user); }
            public function loginUsingId($id, $remember = false): bool { return false; }
            public function onceUsingId($id): bool { return false; }
            public function logout(): void { $this->user = null; }
      '';
    in
    pkgs.runCommand "firefly-iii-${base.version}"
      {
        passthru = { inherit (base) phpPackage version; };
      }
      ''
        # laravel realpath()s app/ for command and listener discovery, so only vendor/ can be symlinks
        mkdir $out
        pushd ${base}
        shopt -s dotglob
        for e in *; do
          [ "$e" = vendor ] || cp -rP "$e" $out/
        done
        # composer's autoloader maps classes from its own __DIR__
        cp -rs ${base}/vendor $out/vendor
        chmod -R u+w $out
        for f in vendor/autoload.php vendor/composer/*.php; do
          rm $out/$f
          cp $f $out/$f
        done
        popd
        rm $out/${sidebar}
        substitute ${base}/${sidebar} $out/${sidebar} \
          --replace-fail ${lib.escapeShellArg exportItem} ${lib.escapeShellArg (exportItem + importItem)}
        rm $out/${guard}
        substitute ${base}/${guard} $out/${guard} \
          --replace-fail "$(printf ${lib.escapeShellArg guardClass})" ${lib.escapeShellArg guardPatched}
      ''
  ) { };

  appConfig = {
    enable_exchange_rates = true;
    enable_external_rates = true;
    enable_external_map = true;
    allow_webhooks = true;
  };

  caddyOwnsSocket = {
    "listen.owner" = config.services.caddy.user;
    "listen.group" = config.services.caddy.group;
  };
in
{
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
      description = "Loopback port for the data importer's server-side api calls.";
    };
    importer = {
      domain = lib.mkOption {
        type = lib.types.str;
        default = "data-importer.firefly.lunya.cc";
      };
      clientId = lib.mkOption {
        type = lib.types.str;
        default = "00000000-0000-4000-8000-000000000001";
      };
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

      polaris.services.caddy.sites.firefly-iii-data-importer = {
        inherit (cfg) on edge;
        inherit (cfg.importer) domain;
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
          firefly-data-importer = {
            inherit (cfg.importer) domain;
            to = "unix://${importerSock}";
            group = "firefly.access";
          };
        };
      };
      services.pomerium.settings.jwt_claims_headers.${identityHeader} = "email";

      users.groups.pomerium-upstream = { };
      systemd.services.pomerium.serviceConfig.SupplementaryGroups = [ "pomerium-upstream" ];
      systemd.tmpfiles.settings.pomerium-upstreams.${upstreamDir}.d = {
        user = config.services.caddy.user;
        group = "pomerium-upstream";
        mode = "0750";
      };

      services.caddy.virtualHosts =
        socketVhost 16010 fireflySock config.services.firefly-iii.package "firefly-iii"
        //
          socketVhost 16011 importerSock config.services.firefly-iii-data-importer.package
            "firefly-iii-data-importer"
        // {
          # token-only path for the importer, no remote_user login here
          "http://:${toString cfg.port}" = {
            listenAddresses = [ "127.0.0.1" ];
            extraConfig = ''
              request_header -${identityHeader}
              @api path /api/* /oauth/token
              handle @api {
                ${php config.services.firefly-iii.package "firefly-iii" ""}
              }
              respond 404
            '';
          };
        };

      services.firefly-iii = {
        enable = true;
        package = fireflyPackage;
        poolConfig = caddyOwnsSocket;
        settings = {
          APP_URL = "https://${cfg.domain}";
          APP_KEY_FILE = config.security.nix-secrets.secrets."firefly-iii/appKey".path;
          TRUSTED_PROXIES = "127.0.0.1";
          COOKIE_SECURE = true;

          DB_CONNECTION = "pgsql";
          DB_DATABASE = "firefly-iii";
          DB_USERNAME = "firefly-iii";

          AUTHENTICATION_GUARD = "remote_user_guard";
          AUTHENTICATION_GUARD_HEADER = "HTTP_${
            lib.toUpper (lib.replaceStrings [ "-" ] [ "_" ] identityHeader)
          }";
        }
        // lib.mapAttrs' (
          name: value: lib.nameValuePair (lib.toUpper name) (builtins.toJSON value)
        ) appConfig;
      };

      services.firefly-iii-data-importer = {
        enable = true;
        poolConfig = caddyOwnsSocket;
        settings = {
          APP_URL = "https://${cfg.importer.domain}";
          TRUSTED_PROXIES = "127.0.0.1";
          SESSION_SECURE_COOKIE = true;
          FIREFLY_III_URL = "http://127.0.0.1:${toString cfg.port}";
          VANITY_URL = "https://${cfg.domain}";
          FIREFLY_III_CLIENT_ID = cfg.importer.clientId;
          ENABLE_BANKING_APP_ID_FILE =
            config.security.nix-secrets.secrets."firefly-iii-data-importer/enableBanking/appId".path;
          ENABLE_BANKING_PRIVATE_KEY =
            config.security.nix-secrets.secrets."firefly-iii-data-importer/enableBanking/privateKey".path;
        };
      };

      services.phpfpm.pools = lib.genAttrs [ "firefly-iii" "firefly-iii-data-importer" ] (_: {
        phpOptions.expose_php = "Off";
      });
      systemd.services.phpfpm-firefly-iii.serviceConfig = {
        ProtectSystem = lib.mkForce "strict";
        ReadWritePaths = [ config.services.firefly-iii.dataDir ];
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
      systemd.services.phpfpm-firefly-iii-data-importer.serviceConfig = {
        ProtectSystem = lib.mkForce "strict";
        ReadWritePaths = [
          config.services.firefly-iii-data-importer.dataDir
        ];
      };

      # passport has no declarative clients and admin settings live in the db, upsert both after firefly migrates
      systemd.services.firefly-iii-provision = {
        after = [ "firefly-iii-setup.service" ];
        requires = [ "firefly-iii-setup.service" ];
        wantedBy = [ "multi-user.target" ];
        path = [ config.services.postgresql.package ];
        serviceConfig = {
          Type = "oneshot";
          RemainAfterExit = true;
          User = config.services.firefly-iii.user;
        };
        script = ''
          psql -v ON_ERROR_STOP=1 firefly-iii <<'SQL'
          INSERT INTO oauth_clients (id, name, secret, redirect_uris, grant_types, revoked, created_at, updated_at)
          VALUES (
            '${cfg.importer.clientId}',
            'Data Importer',
            NULL,
            '${builtins.toJSON [ "https://${cfg.importer.domain}/callback" ]}',
            '${
              builtins.toJSON [
                "authorization_code"
                "refresh_token"
              ]
            }',
            false, now(), now()
          )
          ON CONFLICT (id) DO UPDATE SET
            name = EXCLUDED.name,
            secret = NULL,
            redirect_uris = EXCLUDED.redirect_uris,
            grant_types = EXCLUDED.grant_types,
            revoked = false,
            updated_at = now();
          ${lib.concatStrings (
            lib.mapAttrsToList (name: value: ''
              UPDATE configuration SET data = '${builtins.toJSON value}', updated_at = now(), deleted_at = NULL WHERE name = '${name}';
              INSERT INTO configuration (name, data, created_at, updated_at)
                SELECT '${name}', '${builtins.toJSON value}', now(), now()
                WHERE NOT EXISTS (SELECT 1 FROM configuration WHERE name = '${name}');
            '') appConfig
          )}
          SQL
          ${lib.concatMapStrings (name: ''
            ${config.services.firefly-iii.package.phpPackage}/bin/php ${config.services.firefly-iii.package}/artisan cache:forget ff3-config-${name}
          '') (lib.attrNames appConfig)}
        '';
      };

      services.postgresql = {
        enable = true;
        ensureDatabases = [ "firefly-iii" ];
        ensureUsers = [
          {
            name = "firefly-iii";
            ensureDBOwnership = true;
          }
        ];
      };

      polaris.backup2 = {
        paths = [
          config.services.firefly-iii.dataDir
          config.services.firefly-iii-data-importer.dataDir
        ];
        postgresql.databases = [ "firefly-iii" ];
      };

      security.nix-secrets.secrets = {
        "firefly-iii/appKey" = {
          owner = config.services.firefly-iii.user;
          group = config.services.firefly-iii.group;
          mode = "0400";
        };
      }
      //
        lib.genAttrs
          [
            "firefly-iii-data-importer/enableBanking/appId"
            "firefly-iii-data-importer/enableBanking/privateKey"
          ]
          (_: {
            owner = config.services.firefly-iii-data-importer.user;
            group = config.services.firefly-iii-data-importer.group;
            mode = "0400";
          });
    })
  ];
}
