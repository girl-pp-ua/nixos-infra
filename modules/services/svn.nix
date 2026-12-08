{
  libx,
  config,
  pkgs,
  lib,
  ...
}:
let
  cfg = config.polaris.services.svn;
in
{
  options.polaris.services.svn = libx.placement lib config cfg // {
    domain = lib.mkOption {
      type = lib.types.str;
      default = "svn.lunya.cc";
    };
    intraDomain = lib.mkOption {
      type = lib.types.str;
      default = "svn.polaris";
    };
  };
  config = lib.mkMerge [
    # svnserve speaks its own protocol, so no site
    (lib.mkIf cfg.enable {
      polaris.services.dns-server.cnames = with config.polaris.hosts.${cfg.on}; {
        ${cfg.domain} = "${public.fqdn}.";
        ${cfg.intraDomain} = "${internal.fqdn}.";
      };
    })
    (lib.mkIf cfg.enabled-here {
      polaris.backup2.paths = [
        "/var/lib/svn"
      ];

      systemd.services.svnserve = {
        after = [ "network.target" ];
        wantedBy = [ "multi-user.target" ];
        script = "${pkgs.subversion.out}/bin/svnserve -r /var/lib/svn -d --foreground";
        serviceConfig = {
          User = "svn";
          Group = "svn";
          StateDirectory = "svn";
          ProtectSystem = "strict";
          ProtectHome = true;
          PrivateTmp = true;
          NoNewPrivileges = true;
          RestrictAddressFamilies = [
            "AF_INET"
            "AF_INET6"
          ];
        };
      };

      users.users.svn = {
        isSystemUser = true;
        group = "svn";
      };
      users.groups.svn = { };

      networking.firewall.allowedTCPPorts = [
        3690
      ];

      environment.systemPackages = with pkgs; [
        subversion
        subversionClient
      ];
    })
  ];
}
