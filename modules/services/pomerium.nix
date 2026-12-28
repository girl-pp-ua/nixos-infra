{
  config,
  lib,
  libx,
  root,
  inputs,
  system,
  ...
}:
let
  cfg = config.polaris.services.pomerium;
  inherit (config.networking) hostName;
  isAuthHost = hostName == cfg.authHost;
  authHostAddr = config.polaris.hosts.${cfg.authHost}.internal.ipv4;
  grpcAddr = if isAuthHost then authHostAddr else "127.0.0.1";
  cookieExpire = 14 * 3600; # (in seconds)
  idp = libx.idp {
    inherit (config.polaris.services.kanidm) domain;
    inherit (cfg) client_id;
  };

  groupSpn = group: "${group}@${config.polaris.services.kanidm.domain}";

  deviceCert = config.polaris.services.caddy.deviceCert;
  deviceTokenHeader = "X-Polaris-Device-Token";
  deviceTokens = import "${inputs.secrets}/device-tokens.nix";
  regoSet =
    names: set:
    "{${
      lib.concatMapStringsSep ", " builtins.toJSON (lib.attrVals (lib.filter (n: set ? ${n}) names) set)
    }}";
  devicePolicy = names: ''
    package pomerium.policy

    import rego.v1

    default allow := false

    allow if input.http.headers["${deviceCert.header}"] in ${regoSet names deviceCert.fingerprints}

    allow if crypto.sha256(input.http.headers["${deviceTokenHeader}"]) in ${regoSet names deviceTokens}
  '';

  isUnix = r: r.to != null && lib.hasPrefix "unix://" r.to;
  mkRoute =
    r:
    {
      from = "https://${r.domain}";
      preserve_host_header = true;
      allow_websockets = true;
      pass_identity_headers = r.identityHeaders;
      remove_request_headers = [
        deviceCert.header
        deviceTokenHeader
      ]
      ++ lib.optionals (r.public && !r.passCredentials) [
        "Cookie"
        "Authorization"
      ];
    }
    // lib.filterAttrs (_: v: v != null) {
      inherit (r)
        prefix
        regex
        to
        response
        timeout
        ;
    }
    // (
      if r.public then
        {
          allow_public_unauthenticated_access = true;
        }
        // lib.optionalAttrs (!r.passCredentials) {
          set_response_headers = {
            X-Content-Type-Options = "nosniff";
            Referrer-Policy = "no-referrer";
            Cache-Control = "private, no-store";
          };
        }
      else
        {
          policy.allow."or" = [
            { "claim/groups" = groupSpn r.group; }
          ];
        }
    )
    // lib.optionalAttrs (r.idleTimeout != null) {
      idle_timeout = r.idleTimeout;
    }
    // lib.optionalAttrs (isUnix r) {
      prefix_rewrite = if r.prefix != null then r.prefix else "/";
    }
    // lib.optionalAttrs (r.devices != [ ]) {
      sub_policies = [
        {
          id = "devices";
          name = "device certificate or token";
          rego = [ (devicePolicy r.devices) ];
        }
      ];
    };
  # pomerium takes the first matching route: regex routes, then longest prefix
  routeOrder = r: [
    (if r.regex != null then 0 else 1)
    (-(lib.stringLength (toString r.prefix)))
  ];

  pomeriumUpstream = "127.0.0.1:${toString cfg.port}";
  forward = ''
    @pomerium_background header_regexp Sec-Fetch-Mode ^(cors|no-cors|same-origin|websocket)$
    handle @pomerium_background {
      reverse_proxy ${pomeriumUpstream} {
        @pomerium_signin header Location https://${cfg.authDomain}/*
        handle_response @pomerium_signin {
          respond 403
        }
      }
    }
    handle {
      reverse_proxy ${pomeriumUpstream}
    }
  '';
in
{
  options.polaris.services.pomerium = {
    enable = lib.mkEnableOption "pomerium";
    port = lib.mkOption {
      type = lib.types.port;
      default = 16022;
    };
    grpcPort = lib.mkOption {
      type = lib.types.port;
      default = 16023;
    };
    metricsPort = lib.mkOption {
      type = lib.types.port;
      default = 16024;
    };
    authHost = lib.mkOption {
      type = lib.types.str;
      description = "Host running authenticate and the databroker.";
    };
    authDomain = lib.mkOption {
      type = lib.types.str;
      default = "auth.lunya.cc";
    };
    client_id = lib.mkOption {
      type = lib.types.str;
      default = "pomerium";
    };
    routes = lib.mkOption {
      description = "Pomerium routes, matched by domain and prefix or regex.";
      default = { };
      type = lib.types.attrsOf (
        lib.types.submodule {
          options = {
            domain = lib.mkOption {
              type = lib.types.str;
            };
            prefix = lib.mkOption {
              type = with lib.types; nullOr str;
              default = null;
              example = "/admin/";
            };
            regex = lib.mkOption {
              type = with lib.types; nullOr str;
              default = null;
              example = "^/share/[A-Za-z0-9]+$";
            };
            to = lib.mkOption {
              type = with lib.types; nullOr str;
              default = null;
              example = "http://127.0.0.1:8080";
            };
            response = lib.mkOption {
              type = with lib.types; nullOr attrs;
              default = null;
              example = {
                status = 200;
                body = "OK";
              };
            };
            group = lib.mkOption {
              type = with lib.types; nullOr str;
              default = null;
              description = "Kanidm group required for access";
            };
            identityHeaders = lib.mkOption {
              type = lib.types.bool;
              default = false;
              description = "Send the pomerium jwt and `jwt_claims_headers` upstream";
            };
            public = lib.mkOption {
              type = lib.types.bool;
              default = false;
              description = "Allow unauthenticated access";
            };
            passCredentials = lib.mkOption {
              type = lib.types.bool;
              default = false;
              description = "Keep upstream `Cookie`/`Authorization`/cache headers on public routes";
            };
            timeout = lib.mkOption {
              type = with lib.types; nullOr str;
              default = null;
              example = "0s";
              description = "Upstream request timeout, `0s` to disable";
            };
            idleTimeout = lib.mkOption {
              type = with lib.types; nullOr str;
              default = null;
              example = "0s";
              description = "How long a request may go without any bytes either way, `0s` to disable";
            };
            devices = lib.mkOption {
              type = with lib.types; listOf str;
              default = [ ];
              description = ''
                Devices allowed without SSO, by cert from `polaris.services.caddy.deviceCert.fingerprints`
                (only on sites that `import device_cert` at the tls edge) or by token from device-tokens.nix in the secrets repo.
              '';
            };
          };
        }
      );
    };
  };

  config = lib.mkMerge [
    {
      polaris.services.caddy.sites.pomerium-auth = {
        on = cfg.authHost;
        domain = cfg.authDomain;
        originConfig = ''
          import norobot
          reverse_proxy ${pomeriumUpstream}
        '';
      };

      services.kanidm.provision = lib.mkIf config.polaris.services.kanidm.enabled-here {
        groups."authtest.access" = { };

        systems.oauth2.${cfg.client_id} = {
          displayName = "Pomerium";
          imageFile = "${root + "/assets/sso-images/pomerium.svg"}";
          originLanding = "https://${cfg.authDomain}/.pomerium/";
          preferShortUsername = true;
          basicSecretFile = config.security.nix-secrets.templates."kanidm/pomerium/clientSecret".path;
          originUrl = "https://${cfg.authDomain}/oauth2/callback";
          scopeMaps.idm_all_persons = [
            "profile"
            "email"
            "groups"
            "openid"
          ];
        };
      };

    }
    (lib.mkIf cfg.enable {
      assertions =
        let
          routes = lib.attrValues cfg.routes;
          checks = {
            "set exactly one of `to` or `response`" = r: (r.to == null) != (r.response == null);
            "set either `group` or `public`" = r: r.public == (r.group == null);
            "`passCredentials` only applies to public routes" = r: r.public || !r.passCredentials;
            "`prefix` and `regex` are exclusive" = r: r.prefix == null || r.regex == null;
            "`regex` routes can't use a unix `to`" = r: !(isUnix r && r.regex != null);
            "unknown device in `devices`" =
              r: lib.all (n: deviceCert.fingerprints ? ${n} || deviceTokens ? ${n}) r.devices;
          };
        in
        [
          {
            assertion = lib.allUnique (
              map (r: [
                r.domain
                r.prefix
                r.regex
              ]) routes
            );
            message = "polaris.services.pomerium.routes: duplicate domain + prefix/regex";
          }
        ]
        ++ lib.mapAttrsToList (message: check: {
          assertion = lib.all check routes;
          message = "polaris.services.pomerium.routes: ${message}";
        }) checks;

      # TODO: drop once pomerium-envoy builds with clang 23
      nixpkgs.overlays = [
        (_: prev: {
          pomerium = prev.pomerium.override {
            callPackage = _: _: inputs.nixpkgs-prev.legacyPackages.${system}.pomerium.envoy;
          };
        })
      ];

      services.pomerium = {
        enable = true;
        secretsFile = config.security.nix-secrets.templates."pomerium.env".path;
        settings = {
          services = if isAuthHost then "all" else "proxy,authorize";
          address = pomeriumUpstream;
          insecure_server = true; # caddy terminates tls
          xff_num_trusted_hops = 1;
          skip_xff_append = true; # keep the hop count apps see the same as without pomerium

          grpc_address = "${grpcAddr}:${toString cfg.grpcPort}";
          grpc_insecure = true; # tailnet only, requests are signed with the shared secret
          authorize_service_url = "http://${grpcAddr}:${toString cfg.grpcPort}";
          databroker_service_url = "http://${authHostAddr}:${toString cfg.grpcPort}";
          authenticate_service_url = "https://${cfg.authDomain}";

          idp_provider = "oidc";
          idp_provider_url = idp.oidc_issuer_uri;
          idp_client_id = cfg.client_id;
          idp_scopes = [
            "openid"
            "profile"
            "email"
            "groups"
          ];
          cookie_expire = "${toString cookieExpire}s";
          timeout_read = "0s"; # 0s = disable :p

          metrics_address = ":${toString cfg.metricsPort}";

          routes = map mkRoute (lib.sortOn routeOrder (lib.attrValues cfg.routes));
        }
        // lib.optionalAttrs isAuthHost {
          databroker_storage_type = "file";
          databroker_storage_connection_string = "file:///var/lib/pomerium/databroker";
        };
      };

      polaris.services.monitoring.exports.pomerium = {
        port = cfg.metricsPort;
      };

      networking.firewall.interfaces.${config.services.tailscale.interfaceName}.allowedTCPPorts =
        lib.mkIf isAuthHost
          [ cfg.grpcPort ];

      systemd.services.pomerium = {
        after = [
          "nss-lookup.target"
          "tailscaled.service"
        ]
        ++ lib.optionals config.polaris.services.kanidm.enabled-here [
          "kanidm.service"
        ];
        # oidc discovery fails if sso doesn't resolve, keep retrying
        startLimitIntervalSec = lib.mkForce 0;
        serviceConfig = {
          Restart = "always";
          RestartSec = "5s";
        };
      };

      services.caddy.extraConfig = ''
        (pomerium_handle) {
          handle /.pomerium/* {
            @callback path /.pomerium/callback /.pomerium/callback/
            header @callback +Set-Cookie "_pomerium_pass=1; Path=/; Max-Age=${toString cookieExpire}; Secure; SameSite=Lax"
            reverse_proxy ${pomeriumUpstream}
          }
        }
        (pomerium_secure) {
          ${forward}
        }
        # (implicitly trust requests from inside tailnet)
        (pomerium_secure_external) {
          @pomerium_external not client_ip ${lib.concatStringsSep " " config.polaris.trustedNetworks}
          handle @pomerium_external {
            ${forward}
          }
        }
      '';

      security.nix-secrets = {
        secrets."pomerium/clientSecret" = { };
        secrets."pomerium/sharedSecret" = { };
        secrets."pomerium/cookieSecret" = { };
        templates."pomerium.env" = {
          mode = "0400";
          content = ''
            IDP_CLIENT_SECRET=${config.security.nix-secrets.secrets."pomerium/clientSecret".templateKey}
            SHARED_SECRET=${config.security.nix-secrets.secrets."pomerium/sharedSecret".templateKey}
            COOKIE_SECRET=${config.security.nix-secrets.secrets."pomerium/cookieSecret".templateKey}
          '';
        };
      };
    })
  ];
}
