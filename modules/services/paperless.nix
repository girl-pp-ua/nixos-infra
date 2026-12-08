{
  config,
  pkgs,
  lib,
  libx,
  ...
}:
let
  cfg = config.polaris.services.paperless;
  cfg-svc = config.polaris.services;
  route =
    r:
    {
      inherit (cfg) domain;
      to = "http://127.0.0.1:${toString cfg.port}";
    }
    // r;
  edgeAddrs = with config.polaris.hosts.${cfg.edgeHost}.internal; "${ipv4} ${ipv6}";
  idp = libx.idp {
    inherit (cfg-svc.kanidm) domain;
    inherit (cfg) client_id;
  };
in
{
  options.polaris.services.paperless = {
    enable = lib.mkEnableOption "paperless-ng service";
    client_id = lib.mkOption {
      type = lib.types.str;
      default = "paperless";
    };
    domain = lib.mkOption {
      type = lib.types.str;
      default = "paperless.lunya.cc";
    };
    intraDomain = lib.mkOption {
      type = lib.types.str;
      default = "paperless.polaris";
    };
    port = lib.mkOption {
      type = lib.types.int;
      default = 16008;
    };
    edgeHost = lib.mkOption {
      type = lib.types.str;
      default = "astra";
      description = "Host terminating tls";
    };
  };

  config = lib.mkIf cfg.enable {
    polaris.services.pomerium = {
      enable = true;
      routes = {
        paperless = route { group = "paperless_access"; };
        paperless-api = route {
          prefix = "/api/";
          group = "paperless_access";
          devices = lib.attrNames config.polaris.services.caddy.deviceCert.fingerprints;
        };
        paperless-share = route {
          # slugs are get_random_string(50)
          regex = "^/share/[A-Za-z0-9]{50}/?$";
          public = true;
        };
        paperless-admin = route {
          prefix = "/admin/";
          group = "paperless_django_admin";
        };
      };
    };

    polaris.backup2 = {
      paths = [
        config.services.paperless.dataDir
        config.services.paperless.mediaDir
      ];
      postgresql.databases = [
        "paperless"
      ];
    };

    services.paperless = {
      enable = true;

      package =
        (pkgs.paperless-ngx.override {
          # TODO: submit the pr for this upstream
          # this allows qpdf to ignore warnings about extra non-pdf stuff in pdf files...
          # ...like "CAdES enveloped" signatures
          qpdf = pkgs.symlinkJoin {
            name = "qpdf";
            paths = [ pkgs.qpdf ];
            nativeBuildInputs = [ pkgs.makeWrapper ];
            postBuild = ''
              wrapProgram $out/bin/qpdf --add-flags --warning-exit-0
            '';
          };
        }).overrideAttrs
          (prev: {
            # (pytest check takes ridiculously long time)
            dontUsePythonImportsCheck = true;
            dontUsePytestCheck = true;
          });

      # package = pkgs.paperless-ngx.overrideAttrs (prev: {
      #   # XXX: build failure
      #   disabledTests = prev.disabledTests ++ [
      #     "test_consume_file"
      #     "test_mac_write"
      #     "test_slow_write_and_move"
      #     "test_slow_write_incomplete"
      #     "test_slow_write_pdf"
      #   ];
      # });

      # TODO: fix patch
      # package = pkgs.paperless-ngx.overrideAttrs (old: {
      #   doInstallCheck = false;
      #   patches = (old.patches or [ ]) ++ [
      #     # oidc is mostly unusable without this feature
      #     # https://github.com/paperless-ngx/paperless-ngx/discussions/7307#discussion-6972082
      #     # https://github.com/paperless-ngx/paperless-ngx/pull/7655
      #     # ./paperless-oidc.patch
      #   ];
      # });

      inherit (cfg) domain port;

      database.createLocally = true;
      configureTika = true;

      passwordFile = config.security.nix-secrets.secrets."paperless/password".path;
      environmentFile = config.security.nix-secrets.templates."paperless.env".path;

      settings = {
        PAPERLESS_URL = "https://${cfg.domain}";

        PAPERLESS_OCR_LANGUAGE = "eng+ukr+pol";
        PAPERLESS_OCR_LANGUAGES = "ukr pol";
        PAPERLESS_OCR_DESKEW = "false"; # fucks up some documents
        PAPERLESS_OCR_USER_ARGS = builtins.toJSON {
          # this is okay since Paperless saves the original documents
          invalidate_digital_signatures = true;
        };

        # XXX: django-ipware/python ipware expects partial ips like "127.0." here
        # NOT CIDR notation. but this should still work for fixed ips
        PAPERLESS_TRUSTED_PROXIES = config.polaris.trustedNetworks;
        # caddy@localhost -> caddy@astra
        PAPERLESS_ALLAUTH_TRUSTED_PROXY_COUNT = 2;
        # TODO set this instead: (ie X-Real-IP)
        # PAPERLESS_ALLAUTH_TRUSTED_CLIENT_IP_HEADER = ;

        PAPERLESS_APPS = "allauth.socialaccount.providers.openid_connect";

        PAPERLESS_SOCIALACCOUNT_ALLOW_SIGNUPS = true;
        PAPERLESS_SOCIAL_AUTO_SIGNUP = true;
        PAPERLESS_DISABLE_REGULAR_LOGIN = true;
        PAPERLESS_REDIRECT_LOGIN_TO_SSO = true;
        PAPERLESS_ACCOUNT_SESSION_REMEMBER = false;

        PAPERLESS_SOCIAL_ACCOUNT_DEFAULT_GROUPS = "New Users";
        PAPERLESS_ACCOUNT_DEFAULT_GROUPS = "New Users";
        # PAPERLESS_SOCIALACCOUNT_DEFAULT_PERMISSIONS = "view_uisettings";
        # PAPERLESS_SOCIALACCOUNT_ADMIN_GROUPS = "paperless.admin@${cfg-svc.kanidm.domain}";

        # TODO: add PAPERLESS_ADMIN_USER

        # TODO: PAPERLESS_AI_ENABLED, maybe consider PAPERLESS_REMOTE_OCR_ENGINE?
      };
    };

    security.nix-secrets =
      let
        owned = {
          owner = "paperless";
          group = "paperless";
          mode = "0440";
        };
      in
      {
        secrets."paperless/password" = owned;

        secrets."paperless/secretKey" = { };
        secrets."paperless/clientSecret" = { };
        templates."paperless.env" = owned // {
          content = ''
            PAPERLESS_SECRET_KEY=${config.security.nix-secrets.secrets."paperless/secretKey".templateKey}
            PAPERLESS_SOCIALACCOUNT_PROVIDERS=${
              builtins.toJSON {
                openid_connect = {
                  OAUTH_PKCE_ENABLED = true;
                  SCOPE = [
                    "profile"
                    "email"
                    "groups"
                    "openid"
                  ];
                  APPS = [
                    {
                      provider_id = "kanidm";
                      name = "Girlcock";
                      client_id = "paperless";
                      secret = config.security.nix-secrets.secrets."paperless/clientSecret".templateKey;
                      settings = {
                        server_url = idp.oidc_discovery;
                        fetch_userinfo = true;
                        oauth_pkce_enabled = true;
                        token_auth_method = "client_secret_basic";
                      };
                    }
                  ];
                };
              }
            }
          '';
        };
      };

    services.caddy.virtualHosts."http://${cfg.domain}" = {
      listenAddresses = config.polaris.services.caddy.internalListenAddresses;
      extraConfig = ''
        import encode
        import norobot

        @device_untrusted not remote_ip ${edgeAddrs}
        request_header @device_untrusted -${config.polaris.services.caddy.deviceCert.header}

        @share_write {
          path /share/*
          not method GET HEAD
        }
        respond @share_write 405

        import pomerium_handle
        import pomerium_secure
      '';
    };

    services.caddy.virtualHosts."http://${cfg.intraDomain}" = {
      listenAddresses = config.polaris.services.caddy.internalListenAddresses;
      extraConfig = "redir https://${cfg.domain}{uri}";
    };
  };
}
