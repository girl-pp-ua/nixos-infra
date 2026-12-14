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
  svc = config.polaris.services;
  secrets = config.security.nix-secrets.secrets;
  idp = libx.idp {
    inherit (svc.kanidm) domain;
    inherit (cfg) client_id;
  };
  webUrl = "https://${cfg.webDomain}";

  kanidm = inputs.self.nixosConfigurations.${svc.kanidm.on}.config.services.kanidm.provision;
  # HACK
  admins = lib.filter (m: kanidm.persons ? ${m}) kanidm.groups."mail.admin".members;
in
{
  config = lib.mkMerge [
    (lib.mkIf cfg.enable {
      services.kanidm.provision = lib.mkIf svc.kanidm.enabled-here {
        groups."mail.access" = { };
        groups."mail.admin" = { };
        systems.oauth2.${cfg.client_id} = {
          displayName = "Mail";
          imageFile = ../../../assets/sso-images/bulwark.svg;
          originLanding = "${webUrl}/";
          # the address is <this>@domain
          preferShortUsername = true;
          basicSecretFile = config.security.nix-secrets.templates."kanidm/${cfg.client_id}/clientSecret".path;
          # bulwark puts the ui locale in the callback path
          originUrl = map (locale: "${webUrl}/${locale}/auth/callback") [
            "ar"
            "ca"
            "cs"
            "da"
            "de"
            "el"
            "en"
            "es"
            "et"
            "fa"
            "fr"
            "he"
            "hu"
            "it"
            "ja"
            "ko"
            "lv"
            "mn"
            "nb"
            "nl"
            "nn"
            "pl"
            "pt"
            "ro"
            "ru"
            "sk"
            "sv"
            "th"
            "tr"
            "uk"
            "vi"
            "zh"
            "zh-TW"
          ];
          scopeMaps."mail.access" = [
            "openid"
            "email"
            "profile"
          ];
        };
      };
    })

    (lib.mkIf cfg.enabled-here {
      security.nix-secrets.secrets = {
        "${cfg.client_id}/clientSecret" = { };
        "bulwark/sessionSecret" = { };
        "bulwark/pluginSigningKey" = { };
        "bulwark-relay/vapidPublicKey" = { };
        "bulwark-relay/vapidPrivateKey" = { };
      };
      security.nix-secrets.templates."bulwark-relay.env".content = ''
        VAPID_PUBLIC_KEY=${secrets."bulwark-relay/vapidPublicKey".templateKey}
        VAPID_PRIVATE_KEY=${secrets."bulwark-relay/vapidPrivateKey".templateKey}
      '';

      services.bulwark-relay = {
        enable = true;
        port = cfg.relayPort;
        environmentFile = config.security.nix-secrets.templates."bulwark-relay.env".path;
        settings = {
          VAPID_SUBJECT = "mailto:postmaster@${cfg.domain}";
          TRUST_PROXY = 2; # edge + origin
        };
      };

      services.bulwark = {
        enable = true;
        hostname = "127.0.0.1";
        port = cfg.bulwarkPort;
        updateCheck = {
          enabled = false;
          url = null;
        };
        settings = {
          jmapServerUrl = webUrl;
          oauth = {
            enabled = true;
            only = true;
            clientId = cfg.client_id;
            clientSecretFile = secrets."${cfg.client_id}/clientSecret".path;
            issuerUrl = idp.oidc_issuer_uri;
            authorizeUrl = null;
          };
          autoSsoEnabled = true;
          sessionSecretFile = secrets."bulwark/sessionSecret".path;
          settingsSyncEnabled = true;
          pluginSigningKeyFile = secrets."bulwark/pluginSigningKey".path;
          stalwartAdminAccess = "auto";
          adminAccounts = map (name: {
            serverUrl = webUrl;
            account = "${name}@${cfg.domain}";
          }) admins;
          branding.appName = "Mail";
        };
        policies = {
          themePolicy = {
            defaultThemeId = null;
            defaultColorMode = null;
          };
          pushRelays = [
            {
              label = cfg.domain;
              url = "https://${cfg.pushDomain}";
            }
          ];
          pushRelayUrl = "https://${cfg.pushDomain}";
          pushRelayUrlLocked = true;
          defaults = {
            showAdvancedSettings = true;
            enableUnifiedMailbox = true;
            includeGroupInUnified = false;
            compactSharedMailboxes = true;
            keepAppsLoaded = true;
            readingWidth = "comfortable";
            showAccessibilityButton = true;
          };
        };

        plugins =
          let
            p = pkgs.bulwark-plugins;
            plugin = package: { inherit package; };
            # not in nixpkgs
            mail-cleanup = p.mkBulwarkPlugin (finalAttrs: {
              pname = "bulwark-plugin-mail-cleanup";
              version = "1.0.0";
              src = pkgs.fetchzip {
                url = "https://extensions.bulwarkmail.org/api/v1/bundle/mail-cleanup/${finalAttrs.version}";
                hash = "sha256-s9Ze2WStRCM0c6tQX187prs2y9lh+S+qs2Ae7aSbr2s=";
                extension = "zip";
                stripRoot = false;
              };
            });
          in
          map plugin [
            p.calendar-plugin # calendar-true-end-to-end
            p.calendar-agenda
            p.smime
            p.spam-score
            p.gravatar
            p.libravatar
            p.translate
            p.reply-all-guardrail
            p.parcels
            mail-cleanup
          ]
          ++ [
            {
              package = p.pgp-true-end-to-end;
              config.allowPersistentKeys = true;
            }
            {
              package = p.external-link-warning;
              config.trustedDomains = lib.concatStringsSep "\n" [
                cfg.domain
                "girl.pp.ua"
              ];
            }
            {
              package = p.email-to-task;
              config.caldavUrl = "${webUrl}/dav/";
            }
            {
              package = p.nextcloud;
              config.serverUrl = "https://${svc.nextcloud.domain}";
            }
          ];
        # TODO ai-assistant (claude gateway) and paperless: both want a device cert
      };
    })
  ];
}
