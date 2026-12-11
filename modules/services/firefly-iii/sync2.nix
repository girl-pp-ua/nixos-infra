{
  config,
  pkgs,
  lib,
  inputs,
  ...
}:
let
  cfg = config.polaris.services.firefly-iii;
  scfg = cfg.sync2;
  common = import ./common.nix { inherit config pkgs lib; };
  sock = "/run/firefly-sync2/web.sock";
  secret = name: config.security.nix-secrets.secrets."firefly-sync2/${name}".path;
  eb = name: secret "enableBanking/${name}";
in
{
  imports = [
    inputs.firefly-sync2.nixosModules.default
  ];

  options.polaris.services.firefly-iii.sync2 = {
    enable = lib.mkEnableOption "firefly-sync2 next to firefly";
    domain = lib.mkOption {
      type = lib.types.str;
      default = "sync.firefly.lunya.cc";
    };
    clientId = lib.mkOption {
      type = lib.types.str;
      default = "00000000-0000-4000-8000-000000000003";
    };
  };

  config = lib.mkMerge [
    (lib.mkIf (cfg.enable && scfg.enable) {
      polaris.services.caddy.sites.firefly-sync2 = {
        inherit (cfg) on edge;
        inherit (scfg) domain;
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
    (lib.mkIf (cfg.enabled-here && scfg.enable) {
      polaris.services.pomerium.routes = {
        firefly-sync2 = {
          inherit (scfg) domain;
          to = "unix://${sock}";
          group = "firefly.access";
          identityHeaders = true;
          # syncs started from the ui can outlive a request
          timeout = "0s";
        };
        firefly-sync2-hooks = {
          inherit (scfg) domain;
          prefix = "/hook/";
          to = "unix://${sock}";
          public = true;
        };
      };

      services.firefly-sync2 = {
        enable = true;
        # pomerium-upstream owns the socket
        extraGroups = [ "pomerium-upstream" ];
        settings = {
          state_key_file = secret "stateKey";
          web = {
            listen = "unix:${sock}";
            socket_group = "pomerium-upstream";
            base_url = "https://${scfg.domain}";
            user_header = common.identityHeader;
          };
          firefly = {
            url = "http://127.0.0.1:${toString cfg.port}";
            public_url = "https://${cfg.domain}";
            client_id = scfg.clientId;
          };
          providers = [
            {
              name = "bank";
              type = "enablebanking";
              settings = {
                app_id_file = eb "appId";
                private_key_file = eb "privateKey";
              };
            }
            # tokens are pasted per user in the ui
            {
              name = "monobank";
              type = "monobank";
            }
            {
              name = "wise";
              type = "wise";
            }
            {
              name = "bunq";
              type = "bunq";
              settings.oauth = {
                client_id_file = secret "bunq/clientId";
                client_secret_file = secret "bunq/clientSecret";
              };
            }
            {
              name = "files";
              type = "file";
            }
          ];
        };
      };

      # public client, pkce
      polaris.services.firefly-iii.provisionSql = ''
        INSERT INTO oauth_clients (id, name, secret, redirect_uris, grant_types, revoked, created_at, updated_at)
        VALUES (
          '${scfg.clientId}',
          'firefly-sync2',
          NULL,
          '${builtins.toJSON [ "https://${scfg.domain}/firefly/callback" ]}',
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
      '';

      polaris.backup2.paths = [
        "/var/lib/firefly-sync2"
      ];

      security.nix-secrets.secrets =
        lib.genAttrs
          [
            "firefly-sync2/enableBanking/appId"
            "firefly-sync2/enableBanking/privateKey"
            "firefly-sync2/bunq/clientId"
            "firefly-sync2/bunq/clientSecret"
            "firefly-sync2/stateKey"
          ]
          (_: {
            owner = config.services.firefly-sync2.user;
            group = config.services.firefly-sync2.group;
            mode = "0400";
          });
    })
  ];
}
