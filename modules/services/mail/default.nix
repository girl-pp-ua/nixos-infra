{
  config,
  inputs,
  lib,
  libx,
  ...
}:
let
  cfg = config.polaris.services.mail;

  # on the web domain, everything else is bulwark. stalwart's own web ui and api stay off it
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
    inputs.nixpkgs-backports.nixosModules.default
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
    postmaster = lib.mkOption {
      type = lib.types.str;
      default = "luna";
      description = "Account that gets postmaster@, abuse@, hostmaster@ and dmarc@";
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
  };

  config = lib.mkIf cfg.enable {
    polaris.services.caddy.sites.mail = {
      inherit (cfg) on edge;
      domain = cfg.webDomain;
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
  };
}
