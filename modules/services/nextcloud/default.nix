{
  libx,
  inputs,
  config,
  pkgs,
  lib,
  ...
}:
let
  cfg = config.polaris.services.nextcloud;
  nc4nix = pkgs.callPackage inputs.nc4nix { };
in
{
  imports = [
    "${inputs.nextcloud-testumgebung}/nextcloud-extras.nix"
    ./apps/whiteboard-server.nix
    ./apps/notify-push.nix
    ./apps/memories.nix
    ./apps/richdocuments.nix
    ./theming.nix
    ./oidc.nix
    ./previews.nix
    ./side_menu.nix
  ];

  options.polaris.services.nextcloud = libx.placement lib config cfg // {
    domain = lib.mkOption {
      type = lib.types.str;
      default = "cloud.lunya.cc";
    };
    intraDomain = lib.mkOption {
      type = lib.types.str;
      default = "nextcloud.polaris";
    };
    client_id = lib.mkOption {
      type = lib.types.str;
      default = "nextcloud";
    };

    package = lib.mkPackageOption pkgs "nextcloud35" { };

    apps-packages = lib.mkOption {
      default = nc4nix."nextcloud-${lib.versions.major cfg.package.version}" // cfg.package.packages.apps;
    };
  };

  config = lib.mkMerge [
    (lib.mkIf cfg.enable {
      # the origin vhost itself comes from nextcloud-extras and the apps
      polaris.services.caddy.sites.nextcloud = {
        inherit (cfg) on edge;
        inherit (cfg) domain intraDomain;
        redirectFrom = [ "cloud.girl.pp.ua" ];
        edgeConfig = ''
          import encode
          @dist {
            path ${
              lib.concatStringsSep " " [
                "/dist/*"
                "/core/robots.txt"
                "/core/css/*"
                "/core/js/*"
                "/core/fonts/*"
                "/core/vendor/*"
                "/core/skeleton/*"
                "/core/doc/*"
                "/core/l10n/*"
                "/apps/activity/img/*"
                "/apps/app_api/img/*"
                "/apps/circles/img/*"
                "/apps/comments/img/*"
                "/apps/dashboard/img/*"
                "/apps/dav/img/*"
                "/apps/encryption/img/*"
                "/apps/federatedfilesharing/img/*"
                "/apps/federation/img/*"
                "/apps/files/img/*"
                "/apps/files_external/img/*"
                "/apps/files_pdfviewer/img/*"
                "/apps/files_reminders/img/*"
                "/apps/files_sharing/img/*"
                "/apps/files_trashbin/img/*"
                "/apps/files_versions/img/*"
                "/apps/firstrunwizard/img/*"
                "/apps/logreader/img/*"
                "/apps/nextcloud_announcements/img/*"
                "/apps/notifications/img/*"
                "/apps/password_policy/img/*"
                "/apps/photos/img/*"
                "/apps/privacy/img/*"
                "/apps/provisioning_api/img/*"
                "/apps/serverinfo/img/*"
                "/apps/settings/img/*"
                "/apps/sharebymail/img/*"
                "/apps/support/img/*"
                "/apps/survey_client/img/*"
                "/apps/suspicious_login/img/*"
                "/apps/systemtags/img/*"
                "/apps/testing/img/*"
                "/apps/text/img/*"
                # "/apps/theming/img/*" # XXX: serves generated shit in there
                "/apps/twofactor_nextcloud_notification/img/*"
                "/apps/twofactor_totp/img/*"
                "/apps/updatenotification/img/*"
                "/apps/user_ldap/img/*"
                "/apps/user_status/img/*"
                "/apps/viewer/img/*"
                "/apps/weather_status/img/*"
                "/apps/webhook_listeners/img/*"
                "/apps/workflowengine/img/*"
                "/apps/activity/css/*"
                "/apps/app_api/css/*"
                "/apps/circles/css/*"
                "/apps/dashboard/css/*"
                "/apps/dav/css/*"
                "/apps/encryption/css/*"
                "/apps/federation/css/*"
                "/apps/files_downloadlimit/css/*"
                "/apps/files_pdfviewer/css/*"
                "/apps/files_sharing/css/*"
                "/apps/firstrunwizard/css/*"
                "/apps/logreader/css/*"
                "/apps/notifications/css/*"
                "/apps/password_policy/css/*"
                "/apps/photos/css/*"
                "/apps/related_resources/css/*"
                "/apps/serverinfo/css/*"
                "/apps/settings/css/*"
                "/apps/support/css/*"
                "/apps/survey_client/css/*"
                "/apps/text/css/*"
                "/apps/theming/css/*"
                "/apps/twofactor_backupcodes/css/*"
                "/apps/twofactor_totp/css/*"
                "/apps/viewer/css/*"
                "/apps/activity/js/*"
                "/apps/app_api/js/*"
                "/apps/bruteforcesettings/js/*"
                "/apps/circles/js/*"
                "/apps/files_downloadlimit/js/*"
                "/apps/files_pdfviewer/js/*"
                "/apps/firstrunwizard/js/*"
                "/apps/logreader/js/*"
                "/apps/notifications/js/*"
                "/apps/password_policy/js/*"
                "/apps/photos/js/*"
                "/apps/privacy/js/*"
                "/apps/recommendations/js/*"
                "/apps/related_resources/js/*"
                "/apps/serverinfo/js/*"
                "/apps/settings/js/*"
                "/apps/support/js/*"
                "/apps/survey_client/js/*"
                "/apps/text/js/*"
                "/apps/twofactor_nextcloud_notification/js/*"
                "/apps/twofactor_totp/js/*"
                "/apps/viewer/js/*"
                "/apps/activity/l10n/*"
                "/apps/admin_audit/l10n/*"
                "/apps/app_api/l10n/*"
                "/apps/bruteforcesettings/l10n/*"
                "/apps/circles/l10n/*"
                "/apps/cloud_federation_api/l10n/*"
                "/apps/comments/l10n/*"
                "/apps/contactsinteraction/l10n/*"
                "/apps/dashboard/l10n/*"
                "/apps/dav/l10n/*"
                "/apps/encryption/l10n/*"
                "/apps/federatedfilesharing/l10n/*"
                "/apps/federation/l10n/*"
                "/apps/files/l10n/*"
                "/apps/files_downloadlimit/l10n/*"
                "/apps/files_external/l10n/*"
                "/apps/files_pdfviewer/l10n/*"
                "/apps/files_reminders/l10n/*"
                "/apps/files_sharing/l10n/*"
                "/apps/files_trashbin/l10n/*"
                "/apps/files_versions/l10n/*"
                "/apps/firstrunwizard/l10n/*"
                "/apps/logreader/l10n/*"
                "/apps/lookup_server_connector/l10n/*"
                "/apps/nextcloud_announcements/l10n/*"
                "/apps/notifications/l10n/*"
                "/apps/oauth2/l10n/*"
                "/apps/password_policy/l10n/*"
                "/apps/photos/l10n/*"
                "/apps/privacy/l10n/*"
                "/apps/profile/l10n/*"
                "/apps/provisioning_api/l10n/*"
                "/apps/recommendations/l10n/*"
                "/apps/related_resources/l10n/*"
                "/apps/serverinfo/l10n/*"
                "/apps/settings/l10n/*"
                "/apps/sharebymail/l10n/*"
                "/apps/support/l10n/*"
                "/apps/survey_client/l10n/*"
                "/apps/suspicious_login/l10n/*"
                "/apps/systemtags/l10n/*"
                "/apps/text/l10n/*"
                "/apps/theming/l10n/*"
                "/apps/twofactor_backupcodes/l10n/*"
                "/apps/twofactor_nextcloud_notification/l10n/*/*"
                "/apps/twofactor_totp/l10n/*"
                "/apps/updatenotification/l10n/*"
                "/apps/user_ldap/l10n/*"
                "/apps/user_status/l10n/*"
                "/apps/viewer/l10n/*"
                "/apps/weather_status/l10n/*"
                "/apps/webhook_listeners/l10n/*"
                "/apps/workflowengine/l10n/*"
                "/apps/activity/docs/*"
                "/apps/notifications/docs/*"
              ]
            }
          }
          handle @dist {
            import norobot
            root * ${cfg.package}

            @immutable {
              path *.css *.js *.mjs *.svg *.gif *.png *.jpg *.ico *.wasm *.tflite
              query v=*
            }
            header @immutable Cache-Control "max-age=15778463, immutable"

            @static {
              path *.css *.js *.mjs *.svg *.gif *.png *.jpg *.ico *.wasm *.tflite
              not query v=*
            }
            header @static Cache-Control "max-age=15778463"

            @woff2 path *.woff2
            header @woff2 Cache-Control "max-age=604800"

            file_server
          }

          @force-immutable {
            path /apps/side_menu/css/stylesheet /core/preview
            query v=*
          }
          header @force-immutable >Cache-Control "max-age=15778463, immutable"
        '';
        originConfig = "import encode";
      };
    })
    (lib.mkIf cfg.enabled-here {
      polaris.backup2 = {
        paths = [ config.services.nextcloud.datadir ];
        exclude = [ "${config.services.nextcloud.datadir}/data/appdata_*/preview" ];
        postgresql.databases = [ config.services.nextcloud.config.dbname ];
      };

      services.nextcloud = {
        enable = true;
        inherit (cfg) package;

        # web server
        webserver = "caddy";
        hostName = cfg.domain;
        https = false;

        # enable redis cache
        configureRedis = true;

        # database
        config.dbtype = "pgsql";
        database.createLocally = true;

        # options
        maxUploadSize = "16G";
        # config = {
        #   adminuser = "root";
        #   adminpassFile = config.security.nix-secrets.secrets."nextcloud/adminpass".path;
        # };
        settings = {
          "overwrite.cli.url" = "https://${cfg.domain}";
          overwriteprotocol = "https";

          trusted_domains = [
            cfg.domain
            cfg.intraDomain
          ];
          trusted_proxies = config.polaris.trustedNetworks;

          updatechecker = false;
          "profile.enabled" = true;
          token_auth_enforced = true; # disable username/password auth in 3rd party apps
          maintenance_window_start = 2; # 2 AM UTC ~= 3-4 AM Europe/Warsaw
          default_locale = "en_150"; # English (Europe)
          "simpleSignUpLink.shown" = false; # disable sign-up ad
        };

        # php stuff
        phpOptions = {
          "opcache.interned_strings_buffer" = "64";
          "opcache.memory_consumption" = "256";
          "opcache.save_comments" = "1";
          "opcache.jit" = "1255";
          "opcache.jit_buffer_size" = "8M";
          # https://docs.nextcloud.com/server/23/admin_manual/installation/server_tuning.html#enable-php-opcache
          "opcache.revalidate_freq" = "60";
          "opcache.validate_timestamps" = "0";
          # "opcache.optimization_level" =
          "session.use_strict_mode" = "1";
        };
        poolSettings = {
          "pm" = "dynamic";
          "pm.max_children" = "120";
          "pm.start_servers" = "24";
          "pm.min_spare_servers" = "24";
          "pm.max_spare_servers" = "48";
          "pm.max_requests" = "500";
          "pm.status_path" = "/status";
        };
        phpExtraExtensions =
          ext: with ext; [
            imagick
            gd
          ];

        extraOCCCommands = lib.mkBefore (
          ''
            tmpdir=$(mktemp -d)
            ln -s "${config.services.nextcloud.occ}/bin/nextcloud-occ" "$tmpdir/occ"
            export PATH="$tmpdir:$PATH"
          ''
          + ''
            occ config:app:set bookmarks privacy.enableScraping --type=boolean --value=true
            occ config:app:set recognize node_binary --type=string --value="${pkgs.nodejs}/bin/node"
            occ config:app:set recognize ffmpeg_binary --type=string --value="${pkgs.ffmpeg}/bin/ffmpeg"
            occ config:app:set recognize nice_binary --type=string --value="${pkgs.coreutils}/bin/nice"
          ''
        );

        # apps
        extraAppsEnable = true;
        extraApps = {
          inherit (cfg.apps-packages)
            calendar
            tasks
            contacts
            notes
            deck
            forms
            tables
            bookmarks
            # groupfolders
            impersonate
            end_to_end_encryption
            integration_paperless
            dav_push
            qownnotesapi
            files_retention
            guests

            integration_immich
            # files_lock
            sketch_picker
            # markdownreadme # (no nextcloud35 support)
            # transfer
            # ak_language_switcher
            ;

          # inherit (nc4nix.nextcloud-31)
          #   pride_flags
          #   ;
          # https://apps.nextcloud.com/apps/integration_google
          # automatically migrate your Google calendars, contacts, and files into Nextcloud
          # TODO: needs oauth setup
          #
          # also:
          # # integration_giphy
          # markdownreadme
          # iframewidget
          # external
          # externalportal
          # linkboard # seems interesting
        };
      };

      # bend nextcloud domain to it's tailscale ip
      # required for the trusted proxy chain to be valid when reaching ourselves over public domain
      # which is needded by notify_push
      networking.hosts = {
        ${config.polaris.hosts.${cfg.edge}.internal.ipv6} = [ cfg.domain ];
      };

      users.users.nextcloud = {
        extraGroups = [
          "render"
          "video"
          "audio"
        ];
      };

      security.nix-secrets =
        let
          nextcloudSecret = {
            mode = "0400";
            owner = "nextcloud";
            group = "nextcloud";
          };
        in
        {
          secrets."nextcloud/adminpass" = nextcloudSecret;
          secrets."nextcloud/clientSecret" = { };
        };
    })
  ];
}
