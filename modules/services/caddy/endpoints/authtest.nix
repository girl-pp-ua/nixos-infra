{
  libx,
  config,
  lib,
  ...
}:
let
  cfg = config.polaris.services.caddy.endpoints.authtest;
in
{
  options.polaris.services.caddy.endpoints.authtest = libx.placement lib config cfg;
  config = lib.mkMerge [
    (lib.mkIf cfg.enable {
      polaris.services.caddy.sites.authtest = {
        inherit (cfg) on edge;
        domain = "authtest.girl.pp.ua";
        originConfig = ''
          import pomerium_handle
          import pomerium_secure
        '';
      };
    })
    (lib.mkIf cfg.enabled-here {
      polaris.services.pomerium = {
        enable = true;
        routes.authtest = {
          domain = "authtest.girl.pp.ua";
          response = {
            status = 200;
            body = "OK";
          };
          group = "authtest_access";
        };
      };
    })
  ];
}
