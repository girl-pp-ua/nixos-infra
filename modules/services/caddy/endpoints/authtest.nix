{
  config,
  lib,
  ...
}:
let
  cfg = config.polaris.services.caddy.endpoints.authtest;
in
{
  options.polaris.services.caddy.endpoints.authtest = {
    enable = lib.mkEnableOption "caddy authtest endpoint";
  };
  config = lib.mkIf cfg.enable {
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
    services.caddy.virtualHosts."authtest.girl.pp.ua".extraConfig = ''
      import pomerium_handle
      import pomerium_secure
    '';
  };
}
