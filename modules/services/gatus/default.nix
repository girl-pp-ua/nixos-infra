{
  libx,
  config,
  lib,
  pkgs,
  root,
  secrets,
  ...
}:
let
  inherit (config.polaris) hosts;
  cfg = config.polaris.services.gatus;
  cfg-svc = config.polaris.services;

  mkGroups =
    groups:
    lib.concatLists (
      lib.mapAttrsToList (group: items: lib.map (item: item // { inherit group; }) items) groups
    );
  mkEndpoints = items: lib.mapAttrsToList (name: item: item // { inherit name; }) items;

  # test that host can be pinged
  mkPing = host: {
    url = "icmp://${host}";
    conditions = [
      "[CONNECTED] == true"
    ];
  };
  # test that nameserver can resolve itself
  mkDns = host: ip: {
    url = ip;
    dns = {
      query-name = host;
      query-type = "A";
    };
    conditions = [
      "[BODY] == ${ip}"
      "[DNS_RCODE] == NOERROR"
    ];
  };
  mkUrl = url: {
    inherit url;
  };
  mkUrl' = url: conditions: {
    inherit url conditions;
  };

  withHidden = {
    ui = {
      hide-hostname = true;
      hide-url = true;
      # hide-port = true;
    };
  };
  withIsConnected = {
    conditions = [
      "[CONNECTED] == true"
    ];
  };
  withAlertsNtfy = {
    alerts = [
      { type = "ntfy"; }
    ];
  };

  mergeAll = common: lib.map (value: common // value);
in
{
  imports = [
    ./gatus-multi-instance.nix
    ./snapshot.nix
  ];

  options = {
    polaris.services.gatus = libx.placement lib config cfg;
  };

  config = lib.mkMerge [
    (lib.mkIf cfg.enable {
      polaris.services.caddy.sites =
        let
          mkOrigin =
            name:
            let
              instance = config.services.gatus.instances.${name};
              cfg-snapshot = config.polaris.services.gatus.snapshot;
              snapshotHost = config.polaris.hosts.${cfg-snapshot.renderer}.internal.ipv4;
              groups = builtins.toJSON (lib.unique (map (e: e.group) instance.settings.endpoints));
              # default all groups to expanded unless user chooses otherwise >:3 mwahaha
              expandNewGroups = ''<script>(()=>{const all=${groups},k="gatus:uncollapsed-groups",s="gatus:seen-groups";const seen=new Set(JSON.parse(localStorage.getItem(s)||"[]")),open=new Set(JSON.parse(localStorage.getItem(k)||"[]"));for(const g of all)if(!seen.has(g))open.add(g);localStorage.setItem(k,JSON.stringify([...open]));localStorage.setItem(s,JSON.stringify(all))})()</script>'';
            in
            ''
              import encode
              import norobot
              respond /metrics 404

              @page {
                path / /endpoints/* /suites/*
                not header Caddy-Templates-Include *
              }
              handle @page {
                header Content-Type "text/html; charset=utf-8"
                templates
                respond <<HTML
                  {{ $path := .OriginalReq.URL.Path }}
                  {{ $file := "" }}
                  {{ if eq $path "/" }}
                    {{ $file = "${name}/index.html" }}
                  {{ else if hasPrefix "/endpoints/" $path }}
                    {{ $file = print "${name}" $path ".html" }}
                  {{ end }}
                  {{ $snapshot := "" }}
                  {{ if $file }}
                    {{ $snapshot = httpInclude (print "/__snapshot/" $file) }}
                  {{ end }}
                  {{ $livePage := httpInclude .OriginalReq.RequestURI }}
                  {{ $livePage = replace "<head>" `<head>${expandNewGroups}` $livePage }}
                  {{ $livePage = replace `<div id="app"></div>` (print `<div id="app">` $snapshot `</div>`) $livePage }}
                  {{ $livePage }}
                  HTML 200
              }

              handle /__snapshot/* {
                uri strip_prefix /__snapshot
                reverse_proxy http://${snapshotHost}:${toString cfg-snapshot.port} {
                  transport http {
                    dial_timeout 2s
                    response_header_timeout 3s
                  }
                  @failed status 4xx 5xx
                  handle_response @failed {
                    respond "" 200
                  }
                }
              }
              handle_errors {
                @snapshot path /__snapshot/*
                respond @snapshot "" 200
              }

              reverse_proxy http://localhost:${toString instance.port}
            '';
        in
        {
          status-lunya = {
            inherit (cfg) on edge;
            domain = "status.lunya.cc";
            redirectFrom = [ "status.girl.pp.ua" ];
            originConfig = mkOrigin "girl-pp-ua";
          };
          status-nyanbinary = {
            inherit (cfg) on edge;
            domain = "status.nyanbinary.rs";
            originConfig = mkOrigin "nyanbinary-rs";
          };
        };

    })
    (lib.mkIf cfg.enabled-here {
      # (uptime history)
      polaris.backup2.sqlite = lib.mapAttrsToList (
        _: instance: instance.settings.storage.path
      ) config.services.gatus.instances;

      polaris.services.monitoring.exports = lib.mapAttrs' (
        name: instance: lib.nameValuePair "gatus-${name}" { inherit (instance) port; }
      ) config.services.gatus.instances;

      security.nix-secrets.secrets."gatus/paperlessDeviceKey" = { };
      systemd.services.gatus-girl-pp-ua.serviceConfig.LoadCredential = [
        "paperless-device.key:${config.security.nix-secrets.secrets."gatus/paperlessDeviceKey".path}"
      ];

      services.gatus = {
        package = pkgs.gatus.overrideAttrs (old: {
          patches = (old.patches or [ ]) ++ [
            ./ignore-single-failures.patch
          ];
        });
        instances = {
          girl-pp-ua = {
            port = 16040;
            settings = {
              metrics = true;
              ui = {
                title = "🏳️‍⚧️ Status";
                default-sort-by = "group";
                # TODO custom-css
              };
              storage = {
                type = "sqlite";
                path = "/var/lib/gatus/data-girl-pp-ua.db";
                maximum-number-of-results = 1440;
                maximum-number-of-events = 300;
              };
              alerting.ntfy = {
                topic = secrets.ntfy-topics.gatus-girl-pp-ua;
                url = "https://${cfg-svc.ntfy.domain}";
                click = "https://status.lunya.cc/";
              };
              endpoints = mergeAll withAlertsNtfy (mkGroups {
                hosts = mkEndpoints {
                  oci1 = mkPing "oci1.polaris";
                  oci2 = mkPing "oci2.polaris";
                  dell-sv = mkPing "dell-sv.polaris";
                  astra = mkPing "astra.polaris";
                  amoeba = mkPing "amoeba.polaris";
                };
                nameservers = mkEndpoints {
                  ns1 = mkDns "ns1.girl.pp.ua" hosts.oci1.public.ipv4;
                  ns2 = mkDns "ns2.girl.pp.ua" hosts.oci2.public.ipv4;
                };
                services = mkEndpoints {
                  kanidm = mkUrl' "https://${cfg-svc.kanidm.domain}/status" [
                    "[STATUS] == 200"
                    "[BODY] == true"
                  ];
                  nextcloud = mkUrl' "https://${cfg-svc.nextcloud.domain}/status.php" [
                    "[STATUS] == 200"
                    "[BODY].productname == Nextcloud"
                    "[BODY].installed == true"
                    "[BODY].maintenance == false"
                    "[BODY].needsDbUpgrade == false"
                  ];
                  ntfy = mkUrl' "https://${cfg-svc.ntfy.domain}/v1/health" [
                    "[STATUS] == 200"
                    "[BODY].healthy == true"
                  ];
                  paperless =
                    mkUrl' "https://${cfg-svc.paperless.domain}/api/documents/" [
                      "[STATUS] == 401"
                    ]
                    // {
                      client.tls = {
                        certificate-file = "${root + "/data/device-ca/certs/gatus.pem"}";
                        private-key-file = "/run/credentials/gatus-girl-pp-ua.service/paperless-device.key";
                      };
                    };
                  immich = mkUrl' "https://${cfg-svc.immich.domain}/api/server/ping" [
                    "[STATUS] == 200"
                    "[BODY].res == pong"
                  ];
                  forgejo = mkUrl' "https://${cfg-svc.forgejo.domain}/api/v1/version" [
                    "[STATUS] == 200"
                    "[BODY] == pat(*version*)"
                  ];
                  home-assistant = mkUrl' "https://${cfg-svc.home-assistant.domain}/manifest.json" [
                    "[STATUS] == 200"
                  ];
                  hydra = mkUrl' "https://${cfg-svc.hydra.domain}/api/latestbuilds?nr=1" [
                    "[STATUS] == 200"
                  ];
                  bookorbit = mkUrl' "https://${cfg-svc.bookorbit.domain}/api/v1/health" [
                    "[STATUS] == 200"
                    "[BODY].status == ok"
                  ];
                  karakeep = mkUrl' "https://${cfg-svc.karakeep.domain}/api/health" [
                    "[STATUS] == 200"
                    "[BODY].status == ok"
                  ];
                  attic = mkUrl' "https://${cfg-svc.attic.domain}/" [
                    "[STATUS] == 200"
                  ];
                  grafana = mkUrl' "https://${cfg-svc.monitoring.server.domain}/api/health" [
                    "[STATUS] == 200"
                    "[BODY].database == ok"
                  ];
                  svn = mkUrl' "tcp://${cfg-svc.svn.domain}:3690" [
                    "[CONNECTED] == true"
                  ];
                };
                nextcloud-apps = mkEndpoints {
                  nextcloud-whiteboard = mkUrl' "https://${cfg-svc.nextcloud.domain}/whiteboard/" [
                    "[STATUS] == 200"
                    "[BODY] == pat(*Nextcloud Whiteboard Collaboration Server*)"
                  ];
                  nextcloud-collabora = mkUrl' "https://${cfg-svc.nextcloud.domain}/hosting/capabilities" [
                    "[STATUS] == 200"
                    "[BODY].productName == Collabora Online Development Edition"
                  ];
                  nextcloud-push-notify = mkUrl' "https://${cfg-svc.nextcloud.domain}/push/ws" [
                    # plain GET on the websocket endpoint
                    "[STATUS] == 400"
                    "[BODY] == pat(*Connection header did not include 'upgrade'*)"
                  ];
                };
                "side-projects" = mkEndpoints {
                  garage-web-devlootbox = mkUrl' "https://media-cdn.devlootbox.on.lunya.cc/" [
                    "[STATUS] == 404"
                    "[BODY] == pat(*NoSuchKey*)"
                  ];
                };
                zz-game-servers = mkEndpoints {
                  minecraft-sillicon = mkUrl' "tcp://staging.silliconproject.lunya.cc:25565" [
                    "[CONNECTED] == true"
                  ];
                  bluemap-sillicon = mkUrl' "https://staging.silliconproject.lunya.cc/bluemap/settings.json" [
                    "[STATUS] == 200"
                    "len([BODY].maps) > 0"
                  ];
                };
              });
            };
          };

          nyanbinary-rs = {
            port = 16041;
            settings = {
              metrics = true;
              ui.default-sort-by = "group";
              storage = {
                type = "sqlite";
                path = "/var/lib/gatus/data-nyanbinary-rs.db";
                maximum-number-of-results = 1440;
                maximum-number-of-events = 300;
              };
              alerting.ntfy = {
                topic = secrets.ntfy-topics.gatus-nyanbinary-rs;
                url = "https://${cfg-svc.ntfy.domain}";
                click = "https://status.nyanbinary.rs/";
              };
              endpoints = mergeAll withAlertsNtfy (mkGroups {
                hosts = mkEndpoints {
                  ex44 = mkPing secrets.nyanbinary.upstream.ipv4 // withHidden;
                };

                services = mkEndpoints {
                  web = mkUrl' "https://nyanbinary.rs/" [
                    "[STATUS] == 200"
                  ];
                  matrix-continuwuity = mkUrl' "https://matrix.nyanbinary.rs/_matrix/federation/v1/version" [
                    "[STATUS] == 200"
                    "[BODY].server.name == continuwuity"
                  ];
                };

                services-game-servers =
                  mergeAll (withIsConnected // withHidden // { interval = "5m"; })
                    (mkEndpoints {
                      minecraft-prominence = mkUrl "tcp://${secrets.nyanbinary.upstream.ipv4}:25565";
                      minecraft-vanilla = mkUrl "tcp://${secrets.nyanbinary.upstream.ipv4}:25565";
                      vintage-story = mkUrl "tcp://${secrets.nyanbinary.upstream.ipv4}:42420";
                    });
              });
            };
          };
        };
      };
    })
  ];
}
