{
  config,
  pkgs,
  lib,
  ...
}:
let
  cfg = config.polaris.services.firefly-iii;
  mcfg = cfg.monobank;
  common = import ../common.nix { inherit config pkgs lib; };
  user = "firefly-iii-monobank";
  stateDir = "/var/lib/firefly-iii-monobank";
  lockDir = "/run/firefly-iii-monobank";
  transferCategory = "Money transfers";
  secret = name: config.security.nix-secrets.secrets."firefly-iii-monobank/${name}".path;

  bot = pkgs.buildGoModule {
    pname = "monobank-firefly3-bot";
    version = "0-unstable-2026-11-30";
    src = pkgs.fetchFromGitHub {
      owner = "sashasimkin";
      repo = "monobank-firefly3-bot";
      rev = "c9daa41c2477505fe03b0341064879a894cd100e";
      hash = "sha256-poF5QFZKdCwf0e0zZCtbr7B4cZm9/KwbPPFqAaayI3E=";
    };
    vendorHash = "sha256-UgQEIOtCvy2u7Mqpz9xazWHAYFLAuq3jDnFJw9ESmpc=";
    patches = [
      # only usd/eur/uah have names upstream, any other card currency 422s and aborts the batch
      ./monobank-foreign-currency.patch
      # history from before a jar existed 400s and aborts the whole import
      ./monobank-history-before-open.patch
    ];
    env.CGO_ENABLED = 0;
    meta = {
      homepage = "https://github.com/sashasimkin/monobank-firefly3-bot";
      license = lib.licenses.mit;
      mainProgram = "monobank-firefly3-bot";
    };
  };

  configFile = (pkgs.formats.json { }).generate "monobank-firefly3-bot.json" mcfg.settings;

  # runs as the bot user, the secrets are only readable by it
  runBot = pkgs.writeShellScript "monobank-firefly3-bot" ''
    set -euo pipefail
    conf=$(mktemp)
    trap 'rm -f "$conf"' EXIT
    ${lib.getExe pkgs.jq} --slurpfile accounts ${secret "accounts"} '.accounts = $accounts[0]' ${configFile} > "$conf"
    MONOBANK_TOKEN=$(< ${secret "token"})
    export MONOBANK_TOKEN
    CONFIG_PATH=$conf ${lib.getExe bot} "$@"
  '';

  # `firefly-iii-monobank --monobank-list-accounts` etc, as root
  wrapper = pkgs.writeShellScriptBin "firefly-iii-monobank" ''
    set -euo pipefail
    # systemd-run units get a bare PATH
    export PATH=${
      lib.makeBinPath [
        pkgs.coreutils
        pkgs.util-linux
      ]
    }''${PATH:+:$PATH}
    # one run at a time: monobank allows a statement request a minute, and each run drops the others' token
    exec 9>${lockDir}/lock
    if [ "''${1:-}" = --monobank-sync ]; then
      flock -n 9 || { echo "another run holds the lock, skipping" >&2; exit 0; }
    else
      flock 9
    fi
    ${common.ownerToken "monobank"}
    trap 'tok revoke' EXIT
    FIREFLY3_TOKEN=$(tok mint)
    export FIREFLY3_TOKEN
    export FIREFLY3_API_URL=http://127.0.0.1:${toString cfg.port}/api
    export MONOBANK_SYNC_STATE_FILE=${stateDir}/sync.json
    ${pkgs.util-linux}/bin/runuser -u ${user} -- ${runBot} "$@"
  '';
in
{
  options.polaris.services.firefly-iii.monobank = {
    enable = lib.mkEnableOption "monobank statement sync into firefly";
    settings = lib.mkOption {
      description = ''
        The bot's config.json minus `accounts`, those come from the `firefly-iii-monobank/accounts` secret:
        `[{"monobank_id": "...", "firefly3_name": "...", "currency": "UAH"}]`.
        Ids from `firefly-iii-monobank --monobank-list-accounts`, the firefly asset account has to exist.
      '';
      type = (pkgs.formats.json { }).type;
      default = { };
    };
  };

  config = lib.mkIf (cfg.enabled-here && mcfg.enable) {
    polaris.services.firefly-iii.monobank.settings = {
      # without rules nothing would match
      import_unmatched_transactions = lib.mkDefault true;
      # category per mcc, finer stuff is easier with firefly rules in the ui.
      # withdrawal so a positive row on these is booked as a refund
      transaction_types = lib.mkDefault (
        lib.mapAttrsToList (category: mcc_codes: {
          inherit mcc_codes;
          firefly3 = {
            type = "withdrawal";
            inherit category;
          };
        }) (lib.importJSON ./mcc-categories.json)
        # pairs moves between mapped cards, unpaired rows stay plain in/out
        ++ [
          {
            mcc_codes = [ 4829 ];
            firefly3 = {
              type = "transfer";
              category = transferCategory;
            };
          }
        ]
      );
    };

    environment.systemPackages = [ wrapper ];
    polaris.services.firefly-iii.reconcile = {
      monoCategories = [ transferCategory ];
      # jars in the accounts secret are named like this
      monoJarAccount = "Mono jar {}";
    };

    users.users.${user} = {
      isSystemUser = true;
      group = user;
    };
    users.groups.${user} = { };
    systemd.tmpfiles.settings.firefly-iii-monobank = {
      ${stateDir}.d = {
        inherit user;
        group = user;
        mode = "0700";
      };
      ${lockDir}.d.mode = "0700";
    };

    # first run only sets the cursor, backfill with `firefly-iii-monobank --monobank-import-history=YYYY-MM-DD`
    systemd.services.firefly-iii-monobank = {
      description = "Monobank statement sync into Firefly III";
      after = [
        "network-online.target"
        "phpfpm-firefly-iii.service"
      ];
      wants = [ "network-online.target" ];
      startAt = "hourly";
      # a deploy would otherwise block on it for minutes
      restartIfChanged = false;
      onSuccess = [ "firefly-iii-reconcile.service" ];
      serviceConfig = {
        Type = "oneshot";
        ExecStart = "${lib.getExe wrapper} --monobank-sync";
      }
      // common.tokenJobHardening
      // {
        ReadWritePaths = [
          stateDir
          lockDir
          # laravel logs on bootstrap
          config.services.firefly-iii.dataDir
        ];
      };
    };
    systemd.timers.firefly-iii-monobank.timerConfig.RandomizedDelaySec = "10m";

    security.nix-secrets.secrets =
      lib.genAttrs [ "firefly-iii-monobank/token" "firefly-iii-monobank/accounts" ]
        (_: {
          owner = user;
          group = user;
          mode = "0400";
        });
  };
}
