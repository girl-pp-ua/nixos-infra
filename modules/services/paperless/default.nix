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
  ocr = pkgs.callPackage ./ocr.nix { };
  ollama = config.services.ollama;
  embeddingModel = "bge-m3"; # (multilingual)
  idp = libx.idp {
    inherit (cfg-svc.kanidm) domain;
    inherit (cfg) client_id;
  };
in
{
  options.polaris.services.paperless = libx.placement lib config cfg // {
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
  };

  config = lib.mkMerge [
    (lib.mkIf cfg.enable {
      polaris.services.caddy.sites.paperless = {
        inherit (cfg) on edge;
        inherit (cfg) domain intraDomain;
        redirectFrom = [ "paperless.girl.pp.ua" ];
        intraRedirect = true;
        deviceCert = true;
        edgeConfig = ''
          import encode
          import norobot
        '';
        originConfig = ''
          import encode
          import norobot

          @share_write {
            path /share/*
            not method GET HEAD
          }
          respond @share_write 405

          import pomerium_handle
          import pomerium_secure
        '';
      };
    })
    (lib.mkIf cfg.enabled-here {
      polaris.services.pomerium = {
        enable = true;
        routes = {
          paperless = route { group = "paperless.access"; };
          paperless-api = route {
            prefix = "/api/";
            group = "paperless.access";
            devices = lib.attrNames config.polaris.services.caddy.deviceCert.fingerprints;
          };
          paperless-share = route {
            # slugs are get_random_string(50)
            regex = "^/share/[A-Za-z0-9]{50}/?$";
            public = true;
          };
          paperless-admin = route {
            prefix = "/admin/";
            group = "paperless.django_admin";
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
            extraPythonPackageOverrides = ocr.pythonOverrides;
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

            # paddleocr models. ocrmypdf refuses to mix scripts, the plugin adds cyrillic
            ocr_engine = "rapidocr";
            plugins = [ "${./latin_cyrillic_ocr.py}" ];
            language = [
              "eng"
              "pol"
              "nld"
            ];
            rapidocr_model_dir = "${ocr.models}";
          };

          PAPERLESS_AI_ENABLED = true;
          PAPERLESS_AI_LLM_BACKEND = "openai-like";
          PAPERLESS_AI_LLM_ENDPOINT = "${cfg-svc.llms.claude-gateway.localUrl}/v1";
          PAPERLESS_AI_LLM_MODEL = "sonnet";
          PAPERLESS_AI_LLM_CONTEXT_SIZE = 32768;
          # the first embedding run is slow on cpu
          PAPERLESS_AI_LLM_REQUEST_TIMEOUT = 600;
          # the gateway has no embeddings
          PAPERLESS_AI_LLM_EMBEDDING_BACKEND = "ollama";
          PAPERLESS_AI_LLM_EMBEDDING_ENDPOINT = "http://127.0.0.1:${toString ollama.port}";
          PAPERLESS_AI_LLM_EMBEDDING_MODEL = embeddingModel;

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
        };
      };

      services.ollama = {
        enable = true;
        user = "ollama";
        group = "ollama";
        loadModels = [ embeddingModel ];
      };
      systemd.services.ollama-model-loader.serviceConfig.User = ollama.user;

      polaris.portUsers = {
        ${toString cfg-svc.llms.claude-gateway.localPort} = [ config.services.paperless.user ];
        ${toString ollama.port} = [
          config.services.paperless.user
          ollama.user
        ];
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

    })
  ];
}
