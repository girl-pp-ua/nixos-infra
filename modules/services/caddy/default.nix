{
  config,
  lib,
  ...
}:
let
  cfg = config.polaris.services.caddy;
in
{
  imports = [
    ./endpoints/file-server.nix
    ./endpoints/authtest.nix
    ./sites.nix
  ];

  options.polaris.services.caddy = {
    enable = lib.mkEnableOption "caddy";
    metricsPort = lib.mkOption {
      type = lib.types.port;
      default = 9180;
    };
    # (only listen on loopback and this host's tailnet addresses)
    internalListenAddresses = lib.mkOption {
      type = with lib.types; listOf str;
      readOnly = true;
      default = with config.polaris.hosts.${config.networking.hostName}.internal; [
        "127.0.0.1"
        "::1"
        ipv4
        ipv6
      ];
    };

    deviceCert = {
      ca = lib.mkOption {
        type = lib.types.path;
        readOnly = true;
        default = ../../../data/device-ca/ca.pem;
      };
      header = lib.mkOption {
        type = lib.types.str;
        readOnly = true;
        default = "X-Polaris-Device";
      };
      fingerprints = lib.mkOption {
        type = with lib.types; attrsOf str;
        readOnly = true;
        default = import ../../../data/device-ca/devices.nix;
      };
    };
  };

  config = lib.mkIf cfg.enable {
    services.caddy = {
      enable = true;
      enableReload = true;
      adapter = "caddyfile";
      email = "prasol258@gmail.com";
      globalConfig = ''
        grace_period 30s
        skip_install_trust
        renew_interval 30m
        metrics {
          per_host
        }
        servers {
          trusted_proxies static ${lib.concatStringsSep " " config.polaris.trustedNetworks}
          trusted_proxies_strict
          enable_full_duplex
        }
      '';
      extraConfig = ''
        (cors) {
          @origin{args[0]} header Origin {args[0]}
          header @origin{args[0]} Access-Control-Allow-Origin "{args[0]}"
          header @origin{args[0]} Vary Origin
        }
        (encode) {
          encode zstd gzip
        }
        # on the tls-terminating site: verify an optional device cert and assert its fingerprint downstream
        (device_cert) {
          tls {
            client_auth {
              mode verify_if_given
              trust_pool file ${cfg.deviceCert.ca}
            }
          }
          request_header ${cfg.deviceCert.header} {http.request.tls.client.fingerprint}
        }
        (norobot) {
          header {
            X-Robots-Tag "noindex, nofollow"
          }
        }
      '';
    };
    services.caddy.virtualHosts."http://:${toString cfg.metricsPort}" = {
      listenAddresses = config.polaris.services.caddy.internalListenAddresses;
      extraConfig = "metrics";
    };
    polaris.services.monitoring.exports.caddy.port = cfg.metricsPort;

    networking.firewall = {
      allowedTCPPorts = [
        80
        443
      ];
      allowedUDPPorts = [ 443 ];
    };

    # caddy may start before tailscale brings up its addresses
    boot.kernel.sysctl = {
      "net.ipv4.ip_nonlocal_bind" = 1;
      "net.ipv6.ip_nonlocal_bind" = 1;
    };

    # force nginx off
    services.nginx.enable = lib.mkForce false;
  };
}
