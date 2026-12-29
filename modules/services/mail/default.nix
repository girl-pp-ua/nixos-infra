{
  config,
  inputs,
  lib,
  libx,
  pkgs,
  ...
}:
let
  cfg = config.polaris.services.mail;

  #HACK
  kanidm =
    inputs.self.nixosConfigurations.${config.polaris.services.kanidm.on}.config.services.kanidm.provision;
  membersOf = group: lib.filter (m: kanidm.persons ? ${m}) kanidm.groups.${group}.members;
  stalwartPaths = [
    "/jmap"
    "/jmap/*"
    "/dav/*"
    "/.well-known/jmap"
    "/.well-known/caldav"
    "/.well-known/carddav"
    "/.well-known/autoconfig/*"
    "/autodiscover/*"
    "/mail/config-v1.1.xml"
  ];
in
{
  imports = [
    inputs.packages.nixosModules.default
    ./stalwart.nix
    ./bulwark.nix
  ];

  options.polaris.services.mail = libx.placement lib config cfg // {
    domain = lib.mkOption {
      type = lib.types.str;
      default = "lunya.cc";
      description = "Mail domain, users get <kanidm username>@domain.";
    };
    webDomain = lib.mkOption {
      type = lib.types.str;
      default = "mail.lunya.cc";
      description = "Webmail, jmap, dav, and the name mail clients connect to.";
    };
    adminDomain = lib.mkOption {
      type = lib.types.str;
      default = "admin.mail.lunya.cc";
      description = "Stalwart admin ui";
    };
    pushDomain = lib.mkOption {
      type = lib.types.str;
      default = "push.mail.lunya.cc";
      description = "Bulwark push relay address";
    };
    client_id = lib.mkOption {
      type = lib.types.str;
      default = "bulwark";
    };
    stalwartPort = lib.mkOption {
      type = lib.types.port;
      default = 16170;
    };
    bulwarkPort = lib.mkOption {
      type = lib.types.port;
      default = 16171;
    };
    relayPort = lib.mkOption {
      type = lib.types.port;
      default = 16172;
    };
    submit = {
      port = lib.mkOption {
        type = lib.types.port;
        default = 16173;
      };
      senders = lib.mkOption {
        type = with lib.types; attrsOf str;
        readOnly = true;
        description = "Address -> host allowed to send as it without a password, over the tailnet";
        default = {
          "photos@${cfg.domain}" = config.polaris.services.immich.on;
        };
      };
    };
    users = lib.mkOption {
      readOnly = true;
      description = "Members of kanidm's mail.access, plus admins";
      default = lib.unique (membersOf "mail.access" ++ cfg.admins);
    };
    admins = lib.mkOption {
      readOnly = true;
      description = "Admins in stalwart and bulwark";
      default = membersOf "mail.admin";
    };
    dkim = lib.mkOption {
      readOnly = true;
      default = {
        rsa2026 = {
          k = "rsa";
          p = "MIIBIjANBgkqhkiG9w0BAQEFAAOCAQ8AMIIBCgKCAQEAvlYuzAr4NhD/yplBK79aMFpvIZ1wIsLjsTin2kPQNqeXuRqQtlh4esOw/ypd9HNamKk+rnXMVSHcIYWwoEnUjtj8wELfUbhpC3v86CkcQKjgVlzvFoC3gLjP55as3mpOVgYzKJaLQwwZoKESq4THbuUTcVIX4RknUD/a0Dx2Z5ky/kuKWyp1DhwDcb+jEepo3kpz8N4k84mXM2yePwPbgzrbUn4DVyVDh69VSICkyt4+FwNrXHLARadL7AFbb588p/K09as7z1QUoim/s+b4VubJG3gE+Arnb7w3K8VM4ntMuh7wtpgtlEwwYzI4PwSqJOKR9sO1uLWNGxuz70VOzQIDAQAB";
        };
        ed2026 = {
          k = "ed25519";
          p = "W+Y2R8VopeRPhz9+JFj0nt8imy+JkFsQkeQBs+fs/rc=";
        };
      };
    };
    mtaSts = lib.mkOption {
      readOnly = true;
      description = "RFC 8461 policy for `mta-sts.<domain>`";
      default = rec {
        policy = ''
          version: STSv1
          mode: enforce
          mx: ${cfg.webDomain}
          max_age: 604800
        '';
        id = builtins.substring 0 16 (builtins.hashString "sha256" policy);
      };
    };
  };

  config = lib.mkIf cfg.enable {
    assertions = [
      {
        assertion = cfg.edge == cfg.on;
        message = "polaris.services.mail: edge must be the host for stalwart";
      }
    ];

    polaris.services.caddy.sites.mail = {
      inherit (cfg) on edge;
      domain = cfg.webDomain;
      dns = false;
      originConfig = ''
        import norobot
        @stalwart path ${lib.concatStringsSep " " stalwartPaths}
        handle @stalwart {
          reverse_proxy 127.0.0.1:${toString cfg.stalwartPort} {
            flush_interval -1
          }
        }
        handle {
          import encode
          reverse_proxy 127.0.0.1:${toString cfg.bulwarkPort}
        }
      '';
    };

    polaris.services.caddy.sites.mail-admin = {
      inherit (cfg) on edge;
      domain = cfg.adminDomain;
      originConfig = ''
        import norobot
        redir / /admin/
        import pomerium_handle
        import pomerium_secure
      '';
    };

    polaris.services.caddy.sites.mail-push = {
      inherit (cfg) on edge;
      domain = cfg.pushDomain;
      originConfig = ''
        import norobot
        reverse_proxy 127.0.0.1:${toString cfg.relayPort}
      '';
    };

    polaris.services.caddy.sites.mta-sts = {
      inherit (cfg) on edge;
      domain = "mta-sts.${cfg.domain}";
      originConfig = ''
        root * ${pkgs.writeTextDir ".well-known/mta-sts.txt" cfg.mtaSts.policy}
        file_server
      '';
    };
  };
}
