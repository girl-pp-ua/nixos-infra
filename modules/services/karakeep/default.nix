{
  config,
  pkgs,
  lib,
  libx,
  ...
}:
let
  cfg = config.polaris.services.karakeep;
  idp = libx.idp {
    inherit (config.polaris.services.kanidm) domain;
    inherit (cfg) client_id;
  };
  # prevent usage of karakeep to leak internal stuff
  crawlerDeny = [
    "100.64.0.0/10"
    "fd7a:115c:a1e0::/48"
    "10.0.0.0/8"
    "172.16.0.0/12"
    "192.168.0.0/16"
    "169.254.0.0/16"
    "fc00::/7"
    "fe80::/10"
  ];
in
{
  options.polaris.services.karakeep = libx.placement lib config cfg // {
    port = lib.mkOption {
      type = lib.types.port;
      default = 16140;
    };
    domain = lib.mkOption {
      type = lib.types.str;
      default = "keep.lunya.cc";
    };
    client_id = lib.mkOption {
      type = lib.types.str;
      default = "karakeep";
    };
    roleClaim = lib.mkOption {
      type = lib.types.str;
      default = "karakeep_role";
    };
    embeddingModel = lib.mkOption {
      type = lib.types.str;
      default = "bge-m3"; # (multilingual)
    };
  };

  config = lib.mkMerge [
    (lib.mkIf cfg.enable {
      polaris.services.caddy.sites.karakeep = {
        inherit (cfg) on edge;
        inherit (cfg) domain;
        originConfig = ''
          import encode
          import norobot
          header /_next/static/* >Cache-Control "public, max-age=31536000, immutable"

          import pomerium_handle

          @admin expression `path('/admin', '/admin/*', '/api/v1/admin/*') || path_regexp('^/api/trpc/(.*,)?(admin[.][^,]+|users[.](list|delete)|invites[.](create|list|revoke|resend))(,|$)')`
          handle @admin {
            import pomerium_secure_external
            reverse_proxy 127.0.0.1:${toString cfg.port}
          }

          reverse_proxy 127.0.0.1:${toString cfg.port}
        '';
      };
    })
    (lib.mkIf cfg.enabled-here {
      polaris.services.pomerium = {
        enable = true;
        routes.karakeep-admin = {
          inherit (cfg) domain;
          to = "http://127.0.0.1:${toString cfg.port}";
          group = "karakeep.admin";
        };
      };

      nixpkgs.overlays = [
        # TODO: drop once NixOS/nixpkgs#607287 is in unstable
        (final: prev: {
          karakeep = (prev.karakeep.override { pnpm_11_27_0 = final.pnpm_11; }).overrideAttrs (old: {
            pnpmDeps = old.pnpmDeps.overrideAttrs {
              outputHash = "sha256-B66ta91nInnrmR9OIzdx2gPsb0gMvaMkKtXa9PcDWWw=";
            };
          });
        })
      ];

      services.karakeep = {
        enable = true;

        package =
          let
            patches = [
              # sync user role from an oidc claim on login
              ./oidc-role-claim.patch
            ];
          in
          # this insanity is needed to avoid rebuilding all of the deps from source
          # (better-sqlite3 pulls in entire sqlite3 built-from-source like wtf)
          pkgs.karakeep.overrideAttrs (
            old:
            let
              cached = "${pkgs.karakeep}/lib/karakeep";
              reuseDeps = [
                {
                  from =
                    lib.findFirst (lib.hasPrefix "npm run build-release --offline ")
                      (throw "karakeep: better-sqlite3 build step not found in buildPhase")
                      (lib.splitString "\n" old.buildPhase);
                  to = "cp -r --no-preserve=mode ${cached}/node_modules/better-sqlite3/build .";
                }
                {
                  from = "pushd apps/cli\npnpm run build\npopd";
                  to = "cp -r --no-preserve=mode ${cached}/apps/cli/dist apps/cli/";
                }
                {
                  from = "pushd apps/workers\npnpm run build\npopd";
                  to = "cp -r --no-preserve=mode ${cached}/apps/workers/dist apps/workers/";
                }
              ];
            in
            assert lib.all (
              step:
              lib.hasInfix (builtins.unsafeDiscardStringContext step.from) (
                builtins.unsafeDiscardStringContext old.buildPhase
              )
            ) reuseDeps;
            {
              patches = (old.patches or [ ]) ++ patches;
              postPatch =
                let
                  body = "<body className={inter.className}>";
                  # if navigating to any admin page and not re-authenticated...
                  # ...force a full page load so the pomerium redirect properly takes over
                  script = ''
                    document.addEventListener('click', (e) => {
                      const a = e.target.closest?.('a[href="/admin"], a[href^="/admin/"]');
                      if (a && !document.cookie.includes('_pomerium_pass=')) {
                        e.preventDefault();
                        e.stopPropagation();
                        location.assign(a.href);
                      }
                    }, true);
                  '';
                  adminReload = "<script dangerouslySetInnerHTML={{ __html: ${builtins.toJSON script} }} />";
                in
                (old.postPatch or "")
                + ''
                  substituteInPlace apps/web/app/layout.tsx \
                    --replace-fail ${lib.escapeShellArg body} ${lib.escapeShellArg (body + adminReload)}
                '';
              inherit (pkgs.karakeep) pnpmDeps;
              postFixup = (old.postFixup or "") + ''
                rm -rf $out/lib/karakeep/node_modules
                ln -s ${cached}/node_modules $out/lib/karakeep/node_modules
              '';
              dontStrip = true;
              dontPatchELF = true;
              doInstallCheck = false;
              buildPhase = lib.replaceStrings (map (step: step.from) reuseDeps) (map (
                step: step.to
              ) reuseDeps) old.buildPhase;
            }
          );

        extraEnvironment = {
          PORT = toString cfg.port;
          NEXTAUTH_URL = "https://${cfg.domain}";
          DISABLE_NEW_RELEASE_CHECK = "true";
          DISABLE_PASSWORD_AUTH = "true";
          OAUTH_AUTO_REDIRECT = "true";
          OAUTH_PROVIDER_NAME = "Girlcock";
          OAUTH_WELLKNOWN_URL = idp.oidc_discovery;
          OAUTH_CLIENT_ID = cfg.client_id;
          OAUTH_ID_TOKEN_SIGNED_RESPONSE_ALG = "ES256";
          OAUTH_ROLE_CLAIM = cfg.roleClaim;

          # crawl offline copies of webpages
          CRAWLER_FULL_PAGE_ARCHIVE = "true";
          CRAWLER_MONOLITH_TIMEOUT_SEC = "30";

          # save videos via yt-dlp
          CRAWLER_VIDEO_DOWNLOAD = "true";
          CRAWLER_VIDEO_DOWNLOAD_MAX_SIZE = "250";
          CRAWLER_NUM_WORKERS = "2";

          MAX_ASSET_SIZE_MB = "250";

          OCR_LANGS = "eng,ukr,pol";
          OCR_CACHE_DIR = "/var/cache/karakeep-ocr";

          # semantic search
          EMBEDDING_OPENAI_BASE_URL = "http://127.0.0.1:${toString config.services.ollama.port}/v1";
          EMBEDDING_OPENAI_API_KEY = "ollama"; # (required; but ignored by ollama)
          EMBEDDING_TEXT_MODEL = cfg.embeddingModel;
          EMBEDDING_DIMENSIONS = "1024";
          EMBEDDING_CONTEXT_LENGTH = "4096";
          EMBEDDING_ENABLE_AUTO_INDEXING = "true";

          LOG_LEVEL = "info";
          NO_COLOR = "true";
        };
        environmentFile = config.security.nix-secrets.templates."karakeep.env".path;
      };

      polaris.backup2 = {
        paths = [ "/var/lib/karakeep" ];
        exclude = [ "/var/lib/karakeep/queue.db*" ];
        sqlite = [ "/var/lib/karakeep/db.db" ];
      };

      services.ollama = {
        enable = true;
        loadModels = [
          cfg.embeddingModel
        ];
      };
      systemd.services.karakeep-workers = {
        after = [ "ollama-model-loader.service" ];
        wants = [ "ollama-model-loader.service" ];
      };

      systemd.services.karakeep-web.environment.HOSTNAME = "127.0.0.1";

      # prevent usage of karakeep to leak internal stuff
      systemd.services.karakeep-workers.serviceConfig.IPAddressDeny = crawlerDeny;
      systemd.services.karakeep-browser.serviceConfig.IPAddressDeny = crawlerDeny;

      # headless chromium requires fonts/fontconfig
      fonts = {
        fontconfig.enable = true;
        enableDefaultPackages = true;
        packages = [ pkgs.noto-fonts ];
      };

      # (tesseract downloads language data on first use)
      systemd.services.karakeep-workers.serviceConfig.CacheDirectory = "karakeep-ocr";

      security.nix-secrets.secrets."karakeep/clientSecret" = { };
      security.nix-secrets.templates."karakeep.env" = {
        mode = "0400";
        owner = "karakeep";
        group = "karakeep";
        content = ''
          OAUTH_CLIENT_SECRET=${config.security.nix-secrets.secrets."karakeep/clientSecret".templateKey}
        '';
      };
    })
  ];
}
