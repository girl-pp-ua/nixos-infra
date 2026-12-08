{
  libx,
  config,
  lib,
  ...
}:
let
  cfg = config.polaris.services.ntfy;
in
{
  options.polaris.services.ntfy = libx.placement lib config cfg // {
    port = lib.mkOption {
      type = lib.types.int;
      default = 16002;
    };
    metricsPort = lib.mkOption {
      type = lib.types.int;
      default = 16003;
    };
    domain = lib.mkOption {
      type = lib.types.str;
      default = "ntfy.girl.pp.ua";
    };
  };
  config = lib.mkMerge [
    (lib.mkIf cfg.enable {
      polaris.services.caddy.sites.ntfy = {
        inherit (cfg) on edge;
        inherit (cfg) domain;
        originConfig = ''
          import encode
          import norobot
          handle_path /docs/* {
            redir https://docs.ntfy.sh{path} permanent
          }
          reverse_proxy localhost:${toString cfg.port}
        '';
      };
    })
    (lib.mkIf cfg.enabled-here {
      # users/acl/tokens
      polaris.backup2.sqlite = [
        config.services.ntfy-sh.settings.auth-file
      ];

      services.ntfy-sh = {
        enable = true;
        settings = {
          base-url = "https://${cfg.domain}";
          upstream-base-url = "https://ntfy.sh";
          listen-http = "127.0.0.1:${toString cfg.port}";
          behind-proxy = true;
          # rightmost untrusted xff entry, the edge -> origin hop adds loopback
          proxy-trusted-hosts = lib.concatStringsSep "," config.polaris.trustedNetworks;
          # enable-signup = true;
          # enable-login = true;
          enable-reservations = true;
          enable-metrics = true;
          metrics-listen-http = ":${toString cfg.metricsPort}";
        };
      };
      polaris.services.monitoring.exports.ntfy.port = cfg.metricsPort;
    })
  ];
}
