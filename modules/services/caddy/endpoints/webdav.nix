{
  libx,
  lib,
  config,
  secrets,
  ...
}:
let
  cfg = config.polaris.services.caddy.endpoints.webdav;
in
{
  options.polaris.services.caddy.endpoints.webdav = libx.placement lib config cfg;
  config = lib.mkMerge [
    (lib.mkIf cfg.enable {
      polaris.services.caddy.sites.webdav = {
        inherit (cfg) on edge;
        domain = "webdav.girl.pp.ua";
        aliases = [ "legacy.webdav.girl.pp.ua" ];
        originConfig = ''
          route {
            basic_auth {
              ${secrets.webdav.username} ${secrets.webdav.hashed_password}
            }
            root * /data/files
            @get method GET
            file_server @get browse
            webdav {
              root /data/files
            }
            import encode
          }
        '';
      };
      # dolphin tries ipv6 on ipv4-only networks
      polaris.services.dns-server.cnames."legacy.webdav.girl.pp.ua" =
        lib.mkForce "ipv4.${cfg.edge}.girl.pp.ua.";
    })
    (lib.mkIf cfg.enabled-here {
      polaris.backup2.paths = [
        "/data/files"
      ];

      polaris.services.caddy.plugins.webdav = true;
    })
  ];
}
