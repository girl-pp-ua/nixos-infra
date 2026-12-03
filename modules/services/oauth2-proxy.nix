{
  config,
  lib,
  libx,
  ...
}:
let
  cfg = config.polaris.services.oauth2_proxy;
  cookieExpire = 3600; # (in seconds)
  forwardAuth = ''
    forward_auth http://127.0.0.1:${toString cfg.port} {
      uri ${cfg.urlPrefix}/auth?allowed_groups={args[0]}
      header_up X-Real-IP {remote_host}
      @error status 401
      handle_response @error {
        @oauth2_proxy_background_{args[0]} header_regexp Sec-Fetch-Mode ^(cors|no-cors|same-origin|websocket)$
        handle @oauth2_proxy_background_{args[0]} {
          respond 403
        }
        handle {
          redir * ${cfg.urlPrefix}/sign_in?rd={uri}
        }
      }
    }
  '';
  idp = libx.idp {
    inherit (config.polaris.services.kanidm) domain;
    inherit (cfg) client_id;
  };
in
{
  options.polaris.services.oauth2_proxy = {
    enable = lib.mkEnableOption "oauth2_proxy";
    port = lib.mkOption {
      type = lib.types.int;
      default = 16022;
    };
    urlPrefix = lib.mkOption {
      type = lib.types.str;
      default = "/_oauth2_proxy";
    };
    client_id = lib.mkOption {
      type = lib.types.str;
      default = "oauth2-proxy";
    };
  };

  config = lib.mkIf cfg.enable {
    services.oauth2-proxy = {
      enable = true;

      keyFile = config.security.nix-secrets.templates."oauth2_proxy.keyFile".path;

      httpAddress = "http://127.0.0.1:${toString cfg.port}";
      proxyPrefix = cfg.urlPrefix;
      reverseProxy = true;
      approvalPrompt = "auto";
      setXauthrequest = true;
      cookie.expire = "${toString cookieExpire}s";

      provider = "oidc";
      clientID = cfg.client_id;
      oidcIssuerUrl = idp.oidc_issuer_uri;
      loginURL = idp.api_auth; # ui?
      redeemURL = idp.token_endpoint;
      validateURL = idp.rfc7662_token_introspection;
      profileURL = idp.oidc_user_info;

      email.domains = [ "*" ];
      scope = "openid profile email";

      extraConfig = {
        provider-display-name = "Kanidm";
        skip-provider-button = true;
        prompt = "login"; # force-reauthenticate if session expires
        code-challenge-method = "S256";
        cookie-csrf-per-request = true;
        cookie-csrf-per-request-limit = 10;
        set-authorization-header = true;
        pass-access-token = true;
        skip-jwt-bearer-tokens = true;
        upstream = "static://202";
        # upstream "static://202" has passHostHeader, but is a static upstream, this will have no effect.
        # pass-host-header = false;
        # upstream "static://202" has proxyWebSockets, but is a static upstream, this will have no effect.
        # proxy-websockets = false;
      };
    };

    systemd.services.oauth2-proxy = {
      after = [
        "nss-lookup.target"
      ]
      ++ lib.optionals config.polaris.services.kanidm.enable [
        "kanidm.service"
      ];
      environment = {
        GODEBUG = "netdns=cgo";
      };
      # oidc discovery fails if sso doesn't resolve, keep retrying
      startLimitIntervalSec = 0;
      serviceConfig = {
        RestartSec = "5s";
        ProtectSystem = "strict";
        ProtectHome = true;
        PrivateTmp = true;
        PrivateDevices = true;
        NoNewPrivileges = true;
        ProtectKernelTunables = true;
        ProtectKernelModules = true;
        ProtectControlGroups = true;
        RestrictNamespaces = true;
        RestrictAddressFamilies = [
          "AF_INET"
          "AF_INET6"
          "AF_UNIX"
        ];
        SystemCallFilter = [ "@system-service" ];
        CapabilityBoundingSet = "";
      };
    };

    services.caddy.extraConfig = ''
      (oauth2_proxy_handle) {
        handle ${cfg.urlPrefix}/* {
          @callback path ${cfg.urlPrefix}/callback
          header @callback +Set-Cookie "_oauth2_proxy_pass=1; Path=/; Max-Age=${toString cookieExpire}; Secure; SameSite=Lax"
          reverse_proxy http://127.0.0.1:${toString cfg.port} {
            header_up X-Real-IP {remote_host}
            header_up X-Forwarded-Uri {uri}
          }
        }
      }
      (oauth2_proxy_secure) {
        handle {
          ${forwardAuth}
        }
      }
      # (implicitly trust requests from inside tailnet)
      (oauth2_proxy_secure_external) {
        @oauth2_proxy_external_{args[0]} not client_ip ${lib.concatStringsSep " " config.polaris.trustedNetworks}
        handle @oauth2_proxy_external_{args[0]} {
          ${forwardAuth}
        }
      }
    '';

    security.nix-secrets =
      let
        perms = {
          mode = "0400";
          owner = "oauth2-proxy";
          group = "oauth2-proxy";
        };
      in
      {
        secrets."oauth2_proxy/clientSecret" = { };
        secrets."oauth2_proxy/cookieSecret" = { };
        templates."oauth2_proxy.keyFile" = perms // {
          content = ''
            OAUTH2_PROXY_CLIENT_SECRET=${
              config.security.nix-secrets.secrets."oauth2_proxy/clientSecret".templateKey
            }
            OAUTH2_PROXY_COOKIE_SECRET=${
              config.security.nix-secrets.secrets."oauth2_proxy/cookieSecret".templateKey
            }
          '';
        };
      };
  };
}
