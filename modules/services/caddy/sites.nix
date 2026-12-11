#   edge:   `domain` over tls on `edge`, reverse proxies to the origin
#   origin: `http://domain` on `on`'s internal addresses, serves the app
#           (on `originPort` when edge and origin share a host)
{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.polaris.services.caddy;
  inherit (config.networking) hostName;
  inherit (config.polaris) hosts;

  sameHost = site: site.edge == site.on;
  originAddr =
    site:
    if sameHost site then
      "127.0.0.1:${toString cfg.originPort}"
    else
      # plain :80 so either side can be deployed first
      "${hosts.${site.on}.internal.fqdn}:80";
  edgeAddrs =
    site:
    if sameHost site then "127.0.0.1 ::1" else with hosts.${site.edge}.internal; "${ipv4} ${ipv6}";
  publicTarget = host: "${hosts.${host}.public.fqdn}.";

  siteType = lib.types.submodule (
    { config, ... }:
    {
      options = {
        domain = lib.mkOption { type = lib.types.str; };
        aliases = lib.mkOption {
          type = with lib.types; listOf str;
          default = [ ];
          description = "More public names served by the same site.";
        };
        redirectFrom = lib.mkOption {
          type = with lib.types; listOf str;
          default = [ ];
          description = "Old names, permanently redirected to `domain` on the edge.";
        };
        intraDomain = lib.mkOption {
          type = with lib.types; nullOr str;
          default = null;
          description = "Tailnet name served by the origin over plain http.";
        };
        intraRedirect = lib.mkOption {
          type = lib.types.bool;
          default = false;
          description = "Redirect `intraDomain` to `https://domain` instead of serving it.";
        };
        on = lib.mkOption {
          type = lib.types.str;
          description = "Origin host.";
        };
        edge = lib.mkOption {
          type = lib.types.str;
          default = config.on;
          defaultText = lib.literalExpression "on";
          description = "Host terminating tls.";
        };
        dns = lib.mkOption {
          type = lib.types.bool;
          default = true;
          description = "Generate CNAMEs for the public names (off for names fronted by a cdn).";
        };
        deviceCert = lib.mkOption {
          type = lib.types.bool;
          default = false;
          description = "Verify optional device certs on the edge, see `import device_cert`.";
        };
        edgeConfig = lib.mkOption {
          type = lib.types.lines;
          default = "";
          description = "Caddy config on the edge, before proxying to the origin.";
        };
        originConfig = lib.mkOption {
          type = lib.types.lines;
          default = "";
          description = "Caddy config on the origin, the vhost may also be filled in elsewhere.";
        };
      };
    }
  );
  redirectType = lib.types.submodule {
    options = {
      to = lib.mkOption {
        type = lib.types.str;
        example = "https://old.reddit.com";
      };
      on = lib.mkOption { type = lib.types.str; };
      permanent = lib.mkOption {
        type = lib.types.bool;
        default = true;
      };
    };
  };

  sites = lib.attrValues cfg.sites;
  redirects =
    cfg.redirects
    // lib.listToAttrs (
      lib.concatMap (
        site:
        map (
          from:
          lib.nameValuePair from {
            to = "https://${site.domain}";
            on = site.edge;
            permanent = true;
          }
        ) site.redirectFrom
      ) sites
    );

  dns = config.polaris.services.dns-server;
  zoneOf = fqdn: lib.findFirst (zone: lib.hasSuffix ".${zone}" fqdn) null (lib.attrNames dns.zones);
  nameServers =
    zone: map (ns: if lib.hasSuffix "." ns then ns else "${ns}.${zone}.") (dns.zones.${zone}.NS or [ ]);
  # public names this host gets certs for, with the CNAME target they should have
  tlsNames = lib.filterAttrs (name: _: zoneOf name != null) (
    lib.mergeAttrsList (
      map (site: lib.genAttrs ([ site.domain ] ++ site.aliases) (_: publicTarget site.edge)) (
        lib.filter (site: site.edge == hostName && site.dns) sites
      )
    )
    // lib.mapAttrs (_: r: publicTarget r.on) (lib.filterAttrs (_: r: r.on == hostName) redirects)
  );
  # certmagic backs off for up to hours after a name fails to resolve, a reload starts it over
  awaitDns = pkgs.writeShellScript "caddy-await-dns" ''
    PATH=${
      lib.makeBinPath [
        pkgs.dig
        pkgs.systemd
        pkgs.coreutils
      ]
    }
    declare -A want=(${lib.concatStrings (lib.mapAttrsToList (n: t: "[${n}]=${t} ") tlsNames)})
    declare -A ns=(${
      lib.concatStrings (
        lib.mapAttrsToList (n: _: "[${n}]='${toString (nameServers (zoneOf n))}' ") tlsNames
      )
    })
    published() {
      for server in ''${ns[$1]}; do
        [ "$(dig +short +norecurse +time=3 +tries=2 "@$server" "$1" CNAME)" = "''${want[$1]}" ] || return 1
      done
    }
    missing=()
    for name in "''${!want[@]}"; do
      published "$name" || missing+=("$name")
    done
    [ ''${#missing[@]} -eq 0 ] && exit 0
    echo "waiting for ''${missing[*]}"
    for _ in $(seq 720); do
      sleep 30
      left=()
      for name in "''${missing[@]}"; do
        published "$name" || left+=("$name")
      done
      if [ ''${#left[@]} -lt ''${#missing[@]} ]; then
        echo "published, reloading caddy"
        systemctl reload caddy
      fi
      missing=("''${left[@]}")
      [ ''${#missing[@]} -eq 0 ] && exit 0
    done
    echo "gave up on ''${missing[*]}"
  '';

  edgeVhost = site: {
    serverAliases = site.aliases;
    extraConfig = ''
      ${lib.optionalString site.deviceCert "import device_cert\n"}${site.edgeConfig}
      reverse_proxy http://${originAddr site}
    '';
  };
  # keyed `http://domain` so modules (and nextcloud-extras) can add to it, the port is only in hostName
  originVhost = site: {
    hostName = "http://${site.domain}${lib.optionalString (sameHost site) ":${toString cfg.originPort}"}";
    listenAddresses = cfg.internalListenAddresses;
    serverAliases = lib.optional (site.intraDomain != null) "http://${site.intraDomain}";
    extraConfig = ''
      # device header is only trusted from the edge
      @edge_untrusted not remote_ip ${edgeAddrs site}
      request_header @edge_untrusted -${cfg.deviceCert.header}

      ${lib.optionalString site.intraRedirect ''
        @intra host ${site.intraDomain}
        redir @intra https://${site.domain}{uri}
      ''}
      ${site.originConfig}
    '';
  };
in
{
  options.polaris.services.caddy = {
    sites = lib.mkOption {
      type = lib.types.attrsOf siteType;
      default = { };
    };
    redirects = lib.mkOption {
      type = lib.types.attrsOf redirectType;
      default = { };
      description = "Standalone redirects, keyed by the name redirected from.";
    };
    originPort = lib.mkOption {
      type = lib.types.port;
      default = 16000;
      description = "Port for origin vhosts on their edge's host, so they don't collide with the edge's :80.";
    };
  };

  config = {
    assertions = lib.concatMap (s: [
      {
        assertion = !s.intraRedirect || s.intraDomain != null;
        message = "polaris.services.caddy.sites: ${s.domain}: `intraRedirect` needs `intraDomain`";
      }
      {
        assertion = hosts ? ${s.on} && hosts.${s.edge}.public.fqdn or null != null;
        message = "polaris.services.caddy.sites: ${s.domain}: unknown origin or edge without a public name";
      }
    ]) sites;

    services.caddy.virtualHosts = lib.mkMerge (
      map (site: lib.optionalAttrs (site.edge == hostName) { ${site.domain} = edgeVhost site; }) sites
      ++ map (
        site:
        lib.optionalAttrs (site.on == hostName) {
          "http://${site.domain}" = originVhost site;
        }
      ) sites
      ++ lib.mapAttrsToList (
        from: r:
        lib.optionalAttrs (r.on == hostName) {
          ${from}.extraConfig = "redir ${r.to}{uri} ${if r.permanent then "permanent" else "temporary"}";
        }
      ) redirects
    );

    systemd.services.caddy-await-dns = lib.mkIf (config.services.caddy.enable && tlsNames != { }) {
      description = "Reload caddy once new names resolve";
      after = [ "caddy.service" ];
      requires = [ "caddy.service" ];
      wantedBy = [ "multi-user.target" ];
      serviceConfig = {
        Type = "exec";
        ExecStart = awaitDns;
      };
    };

    polaris.services.dns-server.cnames = lib.mkMerge (
      map (
        site:
        lib.genAttrs (lib.optionals site.dns ([ site.domain ] ++ site.aliases)) (_: publicTarget site.edge)
        // lib.optionalAttrs (site.intraDomain != null) {
          ${site.intraDomain} = "${hosts.${site.on}.internal.fqdn}.";
        }
      ) sites
      ++ lib.mapAttrsToList (from: r: { ${from} = publicTarget r.on; }) redirects
    );
  };
}
