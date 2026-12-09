{
  config,
  pkgs,
  lib,
  ...
}:
let
  cfg = config.polaris.services.firefly-iii;
  common = import ./common.nix { inherit config pkgs lib; };
  importerSock = "${common.upstreamDir}/firefly-iii-data-importer.sock";
  ff = config.services.firefly-iii;
  di = config.services.firefly-iii-data-importer;
in
{
  options.polaris.services.firefly-iii.importer = {
    domain = lib.mkOption {
      type = lib.types.str;
      default = "data-importer.firefly.lunya.cc";
    };
    clientId = lib.mkOption {
      type = lib.types.str;
      default = "00000000-0000-4000-8000-000000000001";
    };
  };

  config = lib.mkMerge [
    (lib.mkIf cfg.enable {
      polaris.services.caddy.sites.firefly-iii-data-importer = {
        inherit (cfg) on edge;
        inherit (cfg.importer) domain;
        edgeConfig = ''
          import encode
          import norobot
        '';
        originConfig = ''
          import encode
          import norobot
          import pomerium_handle
          import pomerium_secure
        '';
      };
    })
    (lib.mkIf cfg.enabled-here {
      # no auth of its own
      polaris.services.pomerium.routes.firefly-data-importer = {
        inherit (cfg.importer) domain;
        to = "unix://${importerSock}";
        group = "firefly.access";
      };

      services.caddy.virtualHosts =
        common.socketVhost 16011 importerSock di.package
          "firefly-iii-data-importer";

      services.firefly-iii-data-importer = {
        enable = true;
        poolConfig = common.caddyOwnsSocket;
        settings = {
          APP_URL = "https://${cfg.importer.domain}";
          TRUSTED_PROXIES = "127.0.0.1";
          SESSION_SECURE_COOKIE = true;
          # api calls go straight to firefly, the browser gets sent to VANITY_URL
          FIREFLY_III_URL = "http://127.0.0.1:${toString cfg.port}";
          VANITY_URL = "https://${cfg.domain}";
          FIREFLY_III_CLIENT_ID = cfg.importer.clientId;
          # baked into the config cache at setup
          ENABLE_BANKING_APP_ID_FILE =
            config.security.nix-secrets.secrets."firefly-iii-data-importer/enableBanking/appId".path;
          # a path is read at request time, keeps the pem out of the env
          ENABLE_BANKING_PRIVATE_KEY =
            config.security.nix-secrets.secrets."firefly-iii-data-importer/enableBanking/privateKey".path;
        };
      };

      services.phpfpm.pools.firefly-iii-data-importer.phpOptions.expose_php = "Off";
      # egress stays open, bank imports call out
      systemd.services.phpfpm-firefly-iii-data-importer.serviceConfig = {
        ProtectSystem = lib.mkForce "strict";
        ReadWritePaths = [ di.dataDir ];
      };

      polaris.services.firefly-iii.provisionSql = ''
        INSERT INTO oauth_clients (id, name, secret, redirect_uris, grant_types, revoked, created_at, updated_at)
        VALUES (
          '${cfg.importer.clientId}',
          'Data Importer',
          NULL,
          '${builtins.toJSON [ "https://${cfg.importer.domain}/callback" ]}',
          '${
            builtins.toJSON [
              "authorization_code"
              "refresh_token"
            ]
          }',
          false, now(), now()
        )
        ON CONFLICT (id) DO UPDATE SET
          name = EXCLUDED.name,
          secret = NULL,
          redirect_uris = EXCLUDED.redirect_uris,
          grant_types = EXCLUDED.grant_types,
          revoked = false,
          updated_at = now();
      '';

      systemd.services.firefly-iii-data-importer-cron =
        let
          php = "${ff.package.phpPackage}/bin/php";
          runuser = "${pkgs.util-linux}/bin/runuser";
          baseConfig = config.security.nix-secrets.secrets."firefly-iii-data-importer/importConfig".path;
          fileSettings = lib.filterAttrs (n: _: lib.hasSuffix "_FILE" n) di.settings;
          # account uids change with every enable banking session, ibans don't.
          # ibans shared by several balances (wise gbp/pln) and accounts without one (jars)
          # use the mapping picked in the importer ui, unless it books two accounts into one
          withLatestSession = pkgs.writeText "firefly-iii-cron-config.jq" ''
            ($job[0].service_accounts
              | map({ iban: ((.iban // "") | gsub(" "; "")), uid })
              | map(select(.iban != "")) | group_by(.iban) | map(select(length == 1) | .[0] | { key: .iban, value: .uid })
              | from_entries) as $uids
            | ($assets.data | map(.id | tonumber)) as $ids
            | ([ $assets.data[]
                | { iban: ((.attributes.iban // "") | gsub(" "; "")), name: (.attributes.name | gsub(" "; "")), id: (.id | tonumber) }
                | ((if .iban != "" then $uids[.iban] else null end) // $uids[.name]) as $uid
                | select($uid != null)
                | { key: $uid, value: .id } ] | from_entries) as $byIban
            | ($job[0].configuration.accounts // {}
                | to_entries | map(.value |= tonumber)
                | map(select(.value as $v | ($ids | index($v)) != null and ($byIban | to_entries | map(.value) | index($v)) == null))
                | group_by(.value) | map(select(length == 1) | .[0]) | from_entries) as $picked
            # the base config is one bank's export, the bank itself comes from the job
            | .enable_banking_sessions = $job[0].configuration.enable_banking_sessions
            | .enable_banking_country = $job[0].configuration.enable_banking_country
            | .enable_banking_bank = $job[0].configuration.enable_banking_bank
            | .enable_banking_auth_id = $job[0].configuration.enable_banking_auth_id
            | .new_accounts = {}
            | .accounts = $picked + $byIban
          '';
        in
        {
          description = "Daily Enable Banking import into Firefly III";
          # one failed bank still imported the others
          onSuccess = [ "firefly-iii-reconcile.service" ];
          onFailure = [ "firefly-iii-reconcile.service" ];
          after = [
            "network-online.target"
            "firefly-iii-provision.service"
            "phpfpm-firefly-iii.service"
          ];
          wants = [ "network-online.target" ];
          startAt = "daily";
          path = [
            pkgs.jq
            pkgs.curl
          ];
          serviceConfig = {
            Type = "oneshot";
            WorkingDirectory = di.package;
            RuntimeDirectory = "firefly-iii-data-importer-cron";
          };
          script = ''
            ${common.ownerToken "data-importer cron"}
            trap 'tok revoke' EXIT
            FIREFLY_III_ACCESS_TOKEN=$(tok mint)

            set -a
            ${lib.toShellVars (lib.filterAttrs (n: _: !lib.hasSuffix "_FILE" n) di.settings)}
            ${lib.concatLines (
              lib.mapAttrsToList (n: f: "${lib.removeSuffix "_FILE" n}=\"$(< ${f})\"") fileSettings
            )}
            # the cached config can't see FIREFLY_III_ACCESS_TOKEN
            APP_CONFIG_CACHE=/nonexistent/config.php
            IMPORT_DIR_ALLOWLIST=$RUNTIME_DIRECTORY
            set +a
            # the cli refuses a token and a client id together
            unset FIREFLY_III_CLIENT_ID
            export FIREFLY_III_ACCESS_TOKEN

            curl -fsS -H "Authorization: Bearer $FIREFLY_III_ACCESS_TOKEN" -H 'Accept: application/vnd.api+json' \
              "$FIREFLY_III_URL/api/v1/accounts?type=asset&limit=1000" > "$RUNTIME_DIRECTORY/assets.json"

            # renewing consent is just authorizing again in the importer ui, the newest authorized job per bank is used
            declare -A seen
            failed=0
            for job in $(ls -t ${di.dataDir}/storage/import-jobs/*.json); do
              jq -e '.flow == "eb" and (.configuration.enable_banking_sessions | length > 0) and (.service_accounts | length > 0)' "$job" >/dev/null || continue
              bank=$(jq -r '.configuration.enable_banking_country + "/" + .configuration.enable_banking_bank' "$job")
              [ -z "''${seen[$bank]:-}" ] || continue
              seen[$bank]=1
              echo "$bank: session from $(basename "$job")"

              cfg=$RUNTIME_DIRECTORY/config-''${#seen[@]}.json
              jq --slurpfile job "$job" --slurpfile assets "$RUNTIME_DIRECTORY/assets.json" \
                '($assets[0]) as $assets | '"$(< ${withLatestSession})" ${baseConfig} > "$cfg"
              if ! jq -e '.accounts | length > 0' "$cfg" >/dev/null; then
                echo "$bank: no account matched a firefly asset account by iban, skipping" >&2
                failed=1
                continue
              fi
              chown ${di.user} "$cfg"
              rc=0
              log=$RUNTIME_DIRECTORY/import-''${#seen[@]}.log
              ${runuser} -u ${di.user} -- ${php} ${di.package}/artisan importer:import "$cfg" > "$log" 2>&1 || rc=$?
              cat "$log"
              # the window overlaps the last run, and rows it already has count as errors
              if [ "$rc" -eq 1 ]; then
                errors=$(grep -oP 'There are \K[0-9]+(?= error)' "$log" | tail -1)
                dupes=$(grep -c '^Import index [0-9]*: \[a115\]' "$log" || true)
                [ -n "$errors" ] && [ "$errors" -eq "$dupes" ] && rc=0
              fi
              # 73 / 76: nothing new to import
              if [ "$rc" -ne 0 ] && [ "$rc" -ne 73 ] && [ "$rc" -ne 76 ]; then
                echo "$bank: import failed ($rc), consent may have expired, authorize again in the importer" >&2
                failed=1
              fi
            done
            [ "''${#seen[@]}" -gt 0 ] || { echo "no authorized enable banking job, authorize in the importer first" >&2; exit 1; }
            exit $failed
          '';
        };
      systemd.timers.firefly-iii-data-importer-cron.timerConfig = {
        Persistent = true;
        RandomizedDelaySec = "1h";
      };

      polaris.backup2.paths = [ di.dataDir ];

      security.nix-secrets.secrets =
        lib.genAttrs
          [
            "firefly-iii-data-importer/enableBanking/appId"
            "firefly-iii-data-importer/enableBanking/privateKey"
            "firefly-iii-data-importer/importConfig"
          ]
          (_: {
            owner = di.user;
            group = di.group;
            mode = "0400";
          });
    })
  ];
}
