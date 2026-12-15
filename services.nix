{ ... }:
{
  polaris.services = {
    # all hosts
    caddy.enable = true;
    dns-server.enable = true;

    # oci1
    kanidm.on = "oci1";
    gatus.on = "oci1";
    pomerium.authHost = "oci1";
    caddy.endpoints.authtest.on = "oci1";

    # oci2
    ntfy.on = "oci2";
    caddy.redirects."redlib.girl.pp.ua" = {
      to = "https://old.reddit.com";
      on = "oci2";
      permanent = true;
    };

    # astra
    svn.on = "astra";
    caddy.endpoints = {
      file-server.on = "astra";
      webdav.on = "astra";
    };

    # dell-sv
    nextcloud = {
      on = "dell-sv";
      edge = "astra";
    };
    paperless = {
      on = "dell-sv";
      edge = "astra";
    };
    firefly-iii = {
      on = "dell-sv";
      edge = "astra";
      sync2.enable = true;
      pico.enable = true;
    };
    immich = {
      on = "dell-sv";
      edge = "astra";
    };
    forgejo = {
      on = "dell-sv";
      edge = "astra";
    };
    home-assistant = {
      on = "dell-sv";
      edge = "astra";
      # zbt-1, flashed with openthread rcp firmware
      matter.threadRadio = "/dev/serial/by-id/usb-Nabu_Casa_SkyConnect_v1.0_ec9d0ed490e5ed119ed6646262c613ac-if00-port0";
    };
    backup = {
      on = "dell-sv";
      repo = "/mnt/data/backups";
    };

    # amoeba
    bookorbit.on = "amoeba";
    karakeep.on = "amoeba";
    llms.claude-gateway = {
      on = "amoeba";
      clients = [ "dell-sv" ];
    };
    mail.on = "amoeba";
    attic.on = "amoeba";
    monitoring.server.on = "amoeba";
    gatus.snapshot.renderer = "amoeba";
    legacy01.on = "amoeba"; # devlootbox
    minecraft-servers.sillicon = {
      on = "amoeba";
      bluemap.domain = "staging.silliconproject.lunya.cc";
    };
    hydra = {
      on = "amoeba";
      builders = {
        amoeba = {
          maxJobs = 8;
          speedFactor = 20;
        };
        astra = {
          maxJobs = 8;
          speedFactor = 10;
        };
        dell-sv = {
          maxJobs = 4;
          speedFactor = 10;
        };
      };
    };
  };
}
