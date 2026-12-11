{
  config,
  lib,
  libx,
  pkgs,
  ...
}:
let
  cfg = config.polaris.services.llms.claude-gateway;
  pkg = pkgs.callPackage ./package.nix { };
  user = "claude-gateway";
  stateDir = "/var/lib/claude-gateway";
  sock = "/run/claude-gateway/sock";
  secrets = config.security.nix-secrets;
  inherit (config.networking) hostName;
  inherit (config.polaris) hosts;
  paths = "/v1/messages /v1/chat/completions /v1/models /v1/models/*";
in
{
  options.polaris.services.llms.claude-gateway = libx.placement lib config cfg // {
    domain = lib.mkOption {
      type = lib.types.str;
      default = "claude.llm.lunya.cc";
    };
    devices = lib.mkOption {
      type = with lib.types; listOf str;
      default = [ ];
      description = "Devices allowed by client cert or token; see the pomerium route option";
    };
    clients = lib.mkOption {
      type = with lib.types; listOf str;
      default = [ ];
      description = ''
        Hosts whose services reach the gateway at `localUrl`: caddy there presents the host's
        device cert (`data/device-ca/certs/<host>.pem`), for apps that can't do mtls themselves.
      '';
    };
    localPort = lib.mkOption {
      type = lib.types.port;
      default = 16012;
    };
    localUrl = lib.mkOption {
      type = lib.types.str;
      readOnly = true;
      default = "http://127.0.0.1:${toString cfg.localPort}";
      description = "Base url on client hosts, without /v1.";
    };
  };

  config = lib.mkMerge [
    (lib.mkIf cfg.enable {
      polaris.services.caddy.sites.claude-gateway = {
        inherit (cfg) on edge domain;
        deviceCert = true;
        edgeConfig = ''
          import norobot
          @closed not path ${paths} /.pomerium/*
          respond @closed 404
        '';
        originConfig = ''
          import norobot
          import pomerium_handle
          import pomerium_secure
        '';
      };

      services.kanidm.provision = lib.mkIf config.polaris.services.kanidm.enabled-here {
        groups."claude.access" = { };
      };
    })
    (lib.mkIf cfg.enabled-here {
      polaris.services.pomerium = {
        enable = true;
        routes.claude-gateway = {
          inherit (cfg) domain;
          devices = cfg.devices ++ cfg.clients;
          to = "unix://${sock}";
          group = "claude.access";
          # the gateway enforces its own limit. a non-streamed reply is silent until it's done,
          # streamed ones get pings
          timeout = "0s";
          idleTimeout = "0s";
        };
      };
      systemd.services.pomerium.serviceConfig.SupplementaryGroups = [ user ];

      users.users.${user} = {
        isSystemUser = true;
        group = user;
        home = stateDir;
      };
      users.groups.${user} = { };

      security.nix-secrets = {
        secrets."claude-gateway/oauthToken" = { };
        templates."claude-gateway.env" = {
          mode = "0400";
          content = ''
            CLAUDE_CODE_OAUTH_TOKEN=${secrets.secrets."claude-gateway/oauthToken".templateKey}
          '';
        };
      };

      systemd.services.claude-gateway = {
        description = "Anthropic and OpenAI compatible API on Claude Code";
        wantedBy = [ "multi-user.target" ];
        wants = [ "network-online.target" ];
        after = [ "network-online.target" ];
        environment = {
          HOME = stateDir;
          WORKDIR = "${stateDir}/empty";
          DEFAULT_MODEL = "claude-sonnet-5-5";
        };
        serviceConfig = {
          ExecStart = "${lib.getExe pkg} --socket ${sock}";
          EnvironmentFile = secrets.templates."claude-gateway.env".path;
          User = user;
          Group = user;
          StateDirectory = [
            "claude-gateway"
            "claude-gateway/empty"
          ];
          StateDirectoryMode = "0700";
          RuntimeDirectory = "claude-gateway";
          RuntimeDirectoryMode = "0750";
          # chats pass through temp files and the cli's state, none of it for anyone else
          UMask = "0077";
          Restart = "on-failure";
          RestartSec = "10s";

          # up to MAX_CONCURRENT (4) claude processes, each with its mcp stub
          MemoryMax = "3G";
          TasksMax = 512;
          # nothing written at runtime can be executed
          NoExecPaths = [ "/" ];
          ExecPaths = [ "/nix/store" ];

          ProtectSystem = "strict";
          ProtectHome = true;
          PrivateIPC = true;
          RemoveIPC = true;
          PrivateTmp = true;
          PrivateDevices = true;
          PrivateUsers = true;
          ProtectKernelTunables = true;
          ProtectKernelModules = true;
          ProtectKernelLogs = true;
          ProtectControlGroups = true;
          ProtectClock = true;
          ProtectHostname = true;
          ProtectProc = "invisible";
          ProcSubset = "pid";
          RestrictNamespaces = true;
          RestrictRealtime = true;
          RestrictSUIDSGID = true;
          LockPersonality = true;
          NoNewPrivileges = true;
          CapabilityBoundingSet = "";
          RestrictAddressFamilies = [
            "AF_INET"
            "AF_INET6"
            "AF_UNIX"
          ];
          SystemCallArchitectures = "native";
          SystemCallFilter = [
            "@system-service"
            "~@privileged"
          ];
          # only the internet
          IPAddressDeny =
            let
              v4 = [
                "0.0.0.0/8"
                "10.0.0.0/8"
                "100.64.0.0/10"
                "127.0.0.0/8"
                "169.254.0.0/16"
                "172.16.0.0/12"
                "192.168.0.0/16"
                "${hosts.${hostName}.public.ipv4}/32"
              ];
              #... and over a ipv6 DS socket
              mapped = map (
                cidr:
                let
                  parts = lib.splitString "/" cidr;
                in
                "::ffff:${lib.head parts}/${toString (96 + lib.toInt (lib.last parts))}"
              ) v4;
            in
            v4
            ++ mapped
            ++ [
              "::/128"
              "::1/128"
              "fc00::/7"
              "fe80::/10"
              "${hosts.${hostName}.public.ipv6}/128"
            ];
        };
      };
    })
    (lib.mkIf (cfg.enable && lib.elem hostName cfg.clients) {
      services.caddy.virtualHosts."http://:${toString cfg.localPort}".extraConfig = ''
        bind 127.0.0.1 ::1
        @closed not path ${paths}
        respond @closed 404
        reverse_proxy https://${cfg.domain} {
          header_up Host {upstream_hostport}
          # pings and tokens go out as they come
          flush_interval -1
          transport http {
            tls_server_name ${cfg.domain}
            tls_client_auth ${../../../../data/device-ca/certs + "/${hostName}.pem"} ${
              secrets.secrets."claude-gateway/clientKey".path
            }
          }
        }
      '';
      security.nix-secrets.secrets."claude-gateway/clientKey" = {
        owner = config.services.caddy.user;
        mode = "0400";
      };
    })
  ];
}
