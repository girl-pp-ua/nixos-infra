{
  config,
  pkgs,
  lib,
  ...
}:
let
  cfg = config.polaris.services.firefly-iii;
  common = import ../common.nix { inherit config pkgs lib; };
  lockDir = "/run/firefly-iii-reconcile";
  secret = config.security.nix-secrets.secrets."firefly-iii/reconcile".path;

  # `firefly-iii-reconcile` is a dry run, `--apply` writes, `--since 2020-01-01` for everything
  wrapper = pkgs.writeShellScriptBin "firefly-iii-reconcile" ''
    set -euo pipefail
    export PATH=${
      lib.makeBinPath [
        pkgs.coreutils
        pkgs.util-linux
      ]
    }''${PATH:+:$PATH}
    exec 9>${lockDir}/lock
    flock 9
    ${common.ownerToken "reconcile"}
    trap 'tok revoke' EXIT
    FIREFLY_III_ACCESS_TOKEN=$(tok mint)
    export FIREFLY_III_ACCESS_TOKEN
    export FIREFLY_III_URL=http://127.0.0.1:${toString cfg.port}
    # names and ibans stay in the secret, stdin keeps it readable for nobody
    runuser -u nobody -- ${lib.getExe pkgs.python3} -I ${./reconcile.py} \
      --config - ${
        lib.escapeShellArgs (
          lib.concatMap (c: [
            "--mono-category"
            c
          ]) cfg.reconcile.monoCategories
          ++ lib.optionals (cfg.reconcile.monoJarAccount != null) [
            "--mono-jar-account"
            cfg.reconcile.monoJarAccount
          ]
        )
      } "$@" < ${secret}
  '';
in
{
  options.polaris.services.firefly-iii.reconcile = {
    monoCategories = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ ];
      internal = true;
      description = "Monobank bot categories that mark a transfer, other bot rows never pair.";
    };
    monoJarAccount = lib.mkOption {
      type = with lib.types; nullOr str;
      default = null;
      internal = true;
      description = "Asset name of a monobank jar, `{}` is the jar title.";
    };
  };

  config = lib.mkIf cfg.enabled-here {
    environment.systemPackages = [ wrapper ];

    systemd.tmpfiles.settings.firefly-iii-reconcile.${lockDir}.d.mode = "0700";

    # runs after every import, see OnSuccess in the importers
    systemd.services.firefly-iii-reconcile = {
      description = "Merge both sides of own transfers in Firefly III";
      after = [ "phpfpm-firefly-iii.service" ];
      restartIfChanged = false;
      serviceConfig = {
        Type = "oneshot";
        ExecStart = "${lib.getExe wrapper} --apply";
      }
      // common.tokenJobHardening
      // {
        ReadWritePaths = [
          lockDir
          config.services.firefly-iii.dataDir
        ];
        # loopback api only
        IPAddressDeny = "any";
      };
    };

    security.nix-secrets.secrets."firefly-iii/reconcile".mode = "0400";
  };
}
