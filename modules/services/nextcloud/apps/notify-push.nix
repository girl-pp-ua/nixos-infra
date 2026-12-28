{
  lib,
  config,
  pkgs,
  ...
}:
let
  cfg = config.polaris.services.nextcloud.app.notify-push;
  cfg-nextcloud = config.polaris.services.nextcloud;
in
{
  options.polaris.services.nextcloud.app.notify-push = {
    enable = lib.mkEnableOption "nextcloud notify-push app" // {
      default = cfg-nextcloud.enabled-here;
    };
  };

  # TODO: fix
  config = lib.mkIf cfg.enable {
    services.nextcloud = {
      notify_push = {
        enable = true; # app is added automatically by this
        nextcloudUrl = "https://${cfg-nextcloud.domain}";
      };

      # allow text app to use notify_push for live updates
      extraOCCCommands = ''
        occ config:app:set text notify_push --type=boolean --value=true
      '';
    };

    systemd.services.nextcloud-notify_push_setup.serviceConfig = {
      Type = lib.mkForce "exec";
      Restart = lib.mkForce "no";
      ExecStart = lib.mkForce (
        pkgs.writeShellScript "notify-push-setup" ''
          for _ in $(${lib.getExe' pkgs.coreutils "seq"} 180); do
            ${lib.getExe config.services.nextcloud.occ} notify_push:setup ${config.services.nextcloud.notify_push.nextcloudUrl}/push && exit 0
            ${lib.getExe' pkgs.coreutils "sleep"} 10
          done
          exit 1
        ''
      );
    };

    services.caddy.virtualHosts."http://${cfg-nextcloud.domain}" = {
      extraConfig = lib.mkBefore ''
        handle_path /push/* {
          reverse_proxy unix/${config.services.nextcloud.notify_push.socketPath}
        }
      '';
    };
  };
}
