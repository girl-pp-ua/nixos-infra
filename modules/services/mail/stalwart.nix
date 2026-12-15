{
  config,
  lib,
  libx,
  pkgs,
  ...
}:
let
  cfg = config.polaris.services.mail;
  svc = config.polaris.services;
  secrets = config.security.nix-secrets.secrets;
  idp = libx.idp {
    inherit (svc.kanidm) domain;
    inherit (cfg) client_id;
  };
  webUrl = "https://${cfg.webDomain}";
  inherit (config.polaris) hosts;

  # mx (host's reverse dns must match)
  hostname = hosts.${cfg.on}.public.fqdn;
  stalwartUrl = "http://127.0.0.1:${toString cfg.stalwartPort}";

  # copies of caddy's cert for webDomain
  tlsDir = "/var/lib/stalwart-tls";
  caddyCertDir = "/var/lib/caddy/.local/share/caddy/certificates/acme-v02.api.letsencrypt.org-directory/${cfg.webDomain}";

  variant = type: value: { "@type" = type; } // value;
  account =
    name:
    variant "User" {
      inherit name;
      domainId = "#domain";
      roles = variant (if lib.elem name cfg.admins then "Admin" else "User") { };
    };
  file = path: variant "File" { filePath = path; };

  accounts = lib.genAttrs cfg.users account;

  redis = config.services.redis.servers.stalwart;
  stores = [
    "postgresql.target"
    "redis-stalwart.service"
  ];
  pg = {
    "@type" = "PostgreSql";
    host = "/run/postgresql";
    port = config.services.postgresql.settings.port;
    database = "stalwart";
    authUsername = config.services.stalwart.user;
  };
in
{
  config = lib.mkMerge [
    (lib.mkIf cfg.enable {
      polaris.services.dns-server.zones.${cfg.domain} = {
        DKIM = lib.mapAttrsToList (selector: key: { inherit selector; } // key) cfg.dkim;
        # rfc 6186/8314 discovery
        SRV =
          map
            (
              { service, port }:
              {
                inherit service port;
                proto = "tcp";
                priority = 0;
                weight = 1;
                target = "${cfg.webDomain}.";
              }
            )
            [
              {
                service = "submissions";
                port = 465;
              }
              {
                service = "imaps";
                port = 993;
              }
              {
                service = "caldavs";
                port = 443;
              }
              {
                service = "carddavs";
                port = 443;
              }
              {
                service = "jmap";
                port = 443;
              }
            ];
      };
    })

    (lib.mkIf cfg.enabled-here {
      polaris.services.pomerium = {
        enable = true;
        routes.mail-admin = {
          domain = cfg.adminDomain;
          to = stalwartUrl;
          group = "mail.admin";
        };
      };

      networking.firewall.allowedTCPPorts = [
        25
        465
        993
      ];

      security.nix-secrets.secrets = {
        "stalwart/adminPassword" = { };
      }
      // lib.mapAttrs' (
        # stalwart reads them itself, and stalwart-bootstrap runs without stalwart.service's credentials
        selector: _:
        lib.nameValuePair "stalwart/dkim/${selector}" { owner = config.services.stalwart.user; }
      ) cfg.dkim;

      services.postgresql = {
        enable = true;
        ensureDatabases = [ pg.database ];
        ensureUsers = [
          {
            name = pg.authUsername;
            ensureDBOwnership = true;
          }
        ];
      };

      services.redis.package = lib.mkDefault pkgs.valkey;
      services.redis.servers.stalwart.enable = true;
      users.users.${config.services.stalwart.user}.extraGroups = [ redis.group ];

      services.stalwart = {
        enable = true;
        package = pkgs.stalwart_0_16;
        stateVersion = "27.05";
        url = webUrl;
        # blobs and search follow the data store
        settings = lib.mkForce pg;
        admin = {
          enable = true;
          username = "admin";
        };
        credentials = {
          admin = secrets."stalwart/adminPassword".path;
        };

        provision = {
          enable = true;
          timeout = 300;
          urls = [ stalwartUrl ];
          singletons = {
            SystemSettings = {
              defaultHostname = hostname;
              defaultDomainId = "#domain";
              defaultCertificateId = "#web";
              services =
                lib.genAttrs
                  [
                    "jmap"
                    "imap"
                    "smtp"
                    "caldav"
                    "carddav"
                    "webdav"
                  ]
                  (_: {
                    hostname = cfg.webDomain;
                    cleartext = false;
                  });
            };
            Authentication.directoryId = "#kanidm";
            Http = {
              useXForwarded = true;
              redirectRoot = null;
            };
            ReportSettings.inboundReportAddresses = [
              "reports@${cfg.domain}"
            ];
            InMemoryStore = variant "Redis" { url = "redis+unix://${redis.unixSocket}"; };
          };
          objects = {
            NetworkListener = {
              reconcile = true;
              match = [ "name" ];
              objects = {
                http = {
                  name = "http";
                  protocol = "http";
                  bind = [ "127.0.0.1:${toString cfg.stalwartPort}" ];
                  useTls = false;
                };
                smtp = {
                  name = "smtp";
                  protocol = "smtp";
                  bind = [ "[::]:25" ];
                };
                submissions = {
                  name = "submissions";
                  protocol = "smtp";
                  bind = [ "[::]:465" ];
                  tlsImplicit = true;
                };
                imaps = {
                  name = "imaps";
                  protocol = "imap";
                  bind = [ "[::]:993" ];
                  tlsImplicit = true;
                };
              };
            };
            Directory = {
              reconcile = true;
              match = [ "description" ];
              objects.kanidm = variant "Oidc" {
                description = "kanidm";
                issuerUrl = idp.oidc_issuer_uri;
                requireAudience = cfg.client_id;
                requireScopes = [ ];
                claimUsername = "preferred_username";
                usernameDomain = cfg.domain;
                claimName = "name";
              };
            };
            Domain = {
              reconcile = true;
              match = [ "name" ];
              objects.domain = {
                name = cfg.domain;
                directoryId = "#kanidm";
                subAddressing = variant "Enabled" { };
                certificateManagement = variant "Manual" { };
                dnsManagement = variant "Manual" { };
                dkimManagement = variant "Manual" { };
              };
            };
            Account = {
              match = [
                "name"
                "domainId"
              ];
              objects = accounts // {
                reports = variant "Group" {
                  name = "reports";
                  domainId = "#domain";
                };
                luna = accounts.luna or (account "luna") // {
                  memberGroupIds = [ "#reports" ];
                  aliases =
                    map
                      (name: {
                        inherit name;
                        domainId = "#domain";
                      })
                      [
                        "postmaster"
                        "hostmaster"
                        "abuse"
                        "contact"
                        "lunya"
                        "nya"
                      ];
                };
              };
            };
            DkimSignature = {
              reconcile = true;
              match = [ "selector" ];
              objects = lib.mapAttrs (
                selector: key:
                variant (if key.k == "rsa" then "Dkim1RsaSha256" else "Dkim1Ed25519Sha256") {
                  inherit selector;
                  domainId = "#domain";
                  privateKey = file secrets."stalwart/dkim/${selector}".path;
                }
              ) cfg.dkim;
            };
            Application = {
              match = [ "description" ];
              objects.webui = {
                description = "Stalwart Web Interface";
                oauthClientId = cfg.client_id;
              };
            };
            Certificate = {
              reconcile = true;
              match = [ "certificate" ];
              objects.web = {
                certificate = file "${tlsDir}/cert.pem";
                privateKey = file "${tlsDir}/key.pem";
              };
            };
            Tracer = {
              reconcile = true;
              match = [ "@type" ];
              objects.journal = variant "Journal" {
                enable = true;
                level = "info";
              };
            };
          };
        };
      };

      systemd.services.stalwart = {
        wants = [ "stalwart-tls.service" ];
        requires = stores;
        after = [ "stalwart-tls.service" ] ++ stores;
        serviceConfig.StateDirectoryMode = "0700";
      };

      # TODO: drop once amoeba is on postgres
      systemd.services.stalwart-migrate-pg =
        let
          inherit (config.services.stalwart) dataDir;
          stalwart = lib.getExe config.services.stalwart.package;
          json = pkgs.formats.json { };
          rocksdb = json.generate "stalwart-rocksdb.json" {
            "@type" = "RocksDb";
            path = "${dataDir}/db";
          };
          postgres = json.generate "stalwart-postgres.json" pg;
        in
        {
          description = "Move Stalwart from RocksDB to PostgreSQL";
          requiredBy = [ "stalwart.service" ];
          before = [ "stalwart.service" ];
          requires = stores;
          after = stores;
          unitConfig.ConditionPathExists = "${dataDir}/db";
          serviceConfig = {
            Type = "oneshot";
            TimeoutStartSec = "1h";
            inherit (config.systemd.services.stalwart.serviceConfig)
              User
              Group
              StateDirectory
              StateDirectoryMode
              UMask
              ;
          };
          # --import refuses a non-empty database, so a half-done run needs the stalwart db dropped by hand
          script = ''
            dump=${dataDir}/rocksdb-export
            rm -rf "$dump"
            ${stalwart} --config=${rocksdb} --export="$dump"
            ${stalwart} --config=${postgres} --import="$dump"
            mv ${dataDir}/db ${dataDir}/db.pre-postgres
          '';
        };

      # on a new install, provision once in recovery mode, which only serves http on our port
      # ...instead of default listeners (8080, 995, 4190, ...)
      systemd.services.stalwart-bootstrap =
        let
          inherit (config.services.stalwart) dataDir;
          unit = config.systemd.services.stalwart.serviceConfig;
          done = "${dataDir}/.bootstrapped";
          pending = "${dataDir}/.bootstrapping";
        in
        {
          description = "Provision a new Stalwart before its first start";
          requiredBy = [ "stalwart.service" ];
          before = [ "stalwart.service" ];
          wants = [ "stalwart-tls.service" ];
          requires = stores;
          after = [ "stalwart-tls.service" ] ++ stores;
          unitConfig.ConditionPathExists = "!${done}";
          environment = {
            STALWART_RECOVERY_MODE = "1";
            STALWART_RECOVERY_MODE_PORT = toString cfg.stalwartPort;
            STALWART_PUBLIC_URL = webUrl;
            STALWART_USER = "admin";
          };
          serviceConfig = {
            Type = "oneshot";
            TimeoutStartSec = 300;
            inherit (unit)
              User
              Group
              StateDirectory
              StateDirectoryMode
              UMask
              LoadCredential
              ReadWritePaths
              ;
          };
          script = ''
            if [ -e ${dataDir}/db ] && [ ! -e ${pending} ]; then
              # provisioned before this unit existed
              touch ${done}
              exit 0
            fi
            touch ${pending}

            ${unit.ExecStart} &
            pid=$!
            trap 'kill -TERM $pid; wait $pid' EXIT
            ${config.systemd.services.stalwart-provision.serviceConfig.ExecStart}

            touch ${done}
            rm ${pending}
          '';
        };

      # use caddy for acme
      systemd.services.stalwart-tls = {
        description = "Copy caddy certificate for stalwart";
        path = with pkgs; [
          coreutils
          diffutils
          openssl
          curl
          config.services.stalwart.provision.package
        ];
        serviceConfig = {
          Type = "oneshot";
          StateDirectory = "stalwart-tls";
          StateDirectoryMode = "0750";
          Group = config.services.stalwart.group;
          UMask = "0027";
          LoadCredential = [ "admin:${secrets."stalwart/adminPassword".path}" ];
        };
        script = ''
          src=${caddyCertDir}/${cfg.webDomain}
          dst=${tlsDir}
          if [ -s "$src.crt" ] && [ -s "$src.key" ]; then
            if cmp -s "$src.crt" "$dst/cert.pem"; then
              exit 0
            fi
            install -m 0640 "$src.key" "$dst/key.pem.new"
            install -m 0640 "$src.crt" "$dst/cert.pem.new"
          elif [ -s "$dst/cert.pem" ]; then
            exit 0
          else
            openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -days 30 \
              -subj "/CN=${cfg.webDomain}" -addext "subjectAltName=DNS:${cfg.webDomain}" \
              -keyout "$dst/key.pem.new" -out "$dst/cert.pem.new" 2> /dev/null
          fi
          mv "$dst/key.pem.new" "$dst/key.pem"
          mv "$dst/cert.pem.new" "$dst/cert.pem"

          if curl -sf ${stalwartUrl}/healthz/live > /dev/null; then
            STALWART_URL=${stalwartUrl} STALWART_USER=admin STALWART_PASSWORD="$(cat "$CREDENTIALS_DIRECTORY/admin")" \
              stalwart-cli create Action/ReloadTlsCertificates
          fi
        '';
      };
      systemd.paths.stalwart-tls = {
        wantedBy = [ "paths.target" ];
        pathConfig.PathChanged = "${caddyCertDir}/${cfg.webDomain}.crt";
      };
      systemd.timers.stalwart-tls = {
        wantedBy = [ "timers.target" ];
        timerConfig = {
          OnCalendar = "daily";
          RandomizedDelaySec = "1h";
        };
      };

      # avoid oidc outage if kanidm restarts before stalwart
      systemd.services.stalwart-oidc = {
        description = "Reload stalwart once kanidm issuer responds";
        path = with pkgs; [
          coreutils
          curl
          systemd
          config.services.stalwart.provision.package
        ];
        serviceConfig = {
          Type = "oneshot";
          StateDirectory = "stalwart-oidc";
          LoadCredential = [ "admin:${secrets."stalwart/adminPassword".path}" ];
        };
        script = ''
          run=$(systemctl show -p InvocationID --value stalwart.service)
          stamp=$STATE_DIRECTORY/reloaded
          if [ -z "$run" ] || [ "$(cat "$stamp" 2> /dev/null)" = "$run" ]; then
            exit 0
          fi
          curl -sf ${idp.oidc_discovery} > /dev/null || exit 0
          curl -sf ${stalwartUrl}/healthz/live > /dev/null || exit 0
          STALWART_URL=${stalwartUrl} STALWART_USER=admin STALWART_PASSWORD="$(cat "$CREDENTIALS_DIRECTORY/admin")" \
            stalwart-cli create Action/ReloadSettings
          echo "$run" > "$stamp"
        '';
      };
      systemd.timers.stalwart-oidc = {
        wantedBy = [ "timers.target" ];
        timerConfig.OnCalendar = "*:0/5";
      };
    })
  ];
}
