{ config, lib, ... }:
let
  cfg = config.polaris.services.nextcloud.app.richdocuments;
  cfg-nextcloud = config.polaris.services.nextcloud;
in
{
  options.polaris.services.nextcloud.app.richdocuments = {
    enable = lib.mkEnableOption "collabora office app" // {
      default = cfg-nextcloud.enabled-here;
    };
    port = lib.mkOption {
      type = lib.types.int;
      default = 9980;
    };
  };

  config = lib.mkIf cfg.enable {
    services.collabora-online = {
      enable = true;
      inherit (cfg) port;
      aliasGroups = [
        {
          host = "https://${cfg-nextcloud.domain}:443";
          aliases = [ ];
        }
      ];
      settings = {
        server_name = cfg-nextcloud.domain;
        ssl = {
          enable = false;
          termination = true;
        };
        net = {
          listen = "loopback";
          post_allow.host = [ "::1" ];
        };
        storage.wopi = {
          "@allow" = true;
          host = [ cfg-nextcloud.domain ]; # XXX: might be incorrect for multiple hosts
        };
        remote_font_config = {
          url = "https://${cfg-nextcloud.domain}/apps/richdocuments/settings/fonts.json";
        };
      };
    };

    services.nextcloud = {
      extraApps = {
        inherit (config.services.nextcloud.package.packages.apps)
          richdocuments
          ;
      };
      extraOCCCommands = ''
        occ config:app:set richdocuments public_wopi_url --value "https://${cfg-nextcloud.domain}"
        occ config:app:set richdocuments wopi_callback_url --value "http://${cfg-nextcloud.intraDomain}"
        occ config:app:set richdocuments wopi_url --value "http://[::1]:${toString cfg.port}"
        occ config:app:set richdocuments doc_format --value "" # use opendocument formats
        occ config:app:set richdocuments wopi_allowlist --value "${
          lib.concatStringsSep "," [
            "127.0.0.1"
            "::1"
            "fd7a:115c:a1e0::/48" # tailscale
          ]
        }"
        occ richdocuments:activate-config
      '';
    };

    services.caddy.virtualHosts."http://${cfg-nextcloud.domain}" = {
      extraConfig = lib.mkBefore ''
        @collabora-public path /hosting/capabilities /hosting/discovery /cool/* /browser/*
        handle @collabora-public {
          reverse_proxy http://[::1]:${toString cfg.port}
        }
      '';
    };

  };
}
