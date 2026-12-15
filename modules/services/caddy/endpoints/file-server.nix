{
  libx,
  lib,
  config,
  ...
}:
let
  cfg = config.polaris.services.caddy.endpoints.file-server;
in
{
  options.polaris.services.caddy.endpoints.file-server = libx.placement lib config cfg // {
    path = lib.mkOption {
      type = lib.types.path;
      default = "/data/files/public";
    };
  };
  config = lib.mkMerge [
    (lib.mkIf cfg.enable {
      polaris.services.caddy.sites.file-server = {
        inherit (cfg) on edge;
        domain = "files.girl.pp.ua";
        aliases = [
          "files.beeg.pp.ua"
          "files-cf.beeg.pp.ua"
        ];
        originConfig = ''
          import cors *
          import encode
          import norobot
          root * ${cfg.path}
          file_server browse
        '';
      };
    })
    (lib.mkIf cfg.enabled-here {
      polaris.backup2.paths = [ cfg.path ];
    })
  ];
}
