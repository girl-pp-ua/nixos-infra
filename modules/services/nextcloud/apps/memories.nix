{
  config,
  pkgs,
  lib,
  ...
}:
let
  cfg = config.polaris.services.nextcloud.app.memories;
in
{
  options.polaris.services.nextcloud.app.memories = {
    enable = lib.mkEnableOption "nextcloud memories";
  };

  config = lib.mkIf cfg.enable {
    services.nextcloud = {
      extraApps = {
        inherit (config.services.nextcloud.package.packages.apps) memories;
      };
      settings = {
        "memories.readonly" = true;
        "memories.vod.disable" = true; # TODO fix; probably needs go-vod
        "memories.vod.vaapi" = config.hardware.graphics.enable;
        "memories.vod.ffmpeg" = "${pkgs.ffmpeg}/bin/ffmpeg";
        "memories.vod.ffprobe" = "${pkgs.ffmpeg}/bin/ffprobe";
      };
    };
  };
}
