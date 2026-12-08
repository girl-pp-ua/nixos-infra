{
  libx,
  config,
  lib,
  ...
}:
let
  cfg = config.polaris.services.backup;
in
{
  options.polaris.services.backup = libx.placement lib config cfg // {
    repo = lib.mkOption {
      type = lib.types.str;
      default = "";
      description = "The backup repository";
    };
    extraInclude = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ ];
      description = "Extra paths to include in the backup";
    };
    extraExclude = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ ];
      description = "Extra paths to exclude from the backup";
    };
  };

  config = lib.mkIf cfg.enabled-here {
    services.borgbackup.jobs = {
      daily = {
        startAt = "daily";
        repo = cfg.repo;
        paths = [
          "/home"
          "/root"
          "/var/lib"
        ]
        ++ cfg.extraInclude;
        exclude = [
          "/home/*/.cache"
          "/root/.cache"
          "/root/.config/borg" # nonce
          "/root/.nix-channels"
          "/nix"
        ]
        ++ cfg.extraExclude;
        removableDevice = true;
        prune.prefix = null;
        prune.keep = {
          within = "7d"; # keep everything from the last week
          weekly = 4; # then 1 per week going back 4 weeks
          monthly = 6; # then 1 per month going back 6 months
        };
        persistentTimer = true;
        encryption = {
          mode = "repokey";
          passCommand = "cat ${config.security.nix-secrets.secrets."borg/data0/passphrase".path}";
        };
        compression = "auto,zstd";
      };
    };

    security.nix-secrets.secrets = {
      "borg/data0/passphrase" = { };
    };
  };
}
