{
  config,
  lib,
  inputs,
  ...
}:
let
  cfg = config.polaris.services.dns-server;

  # "a.b.lunya.cc" -> [ "lunya.cc" "subdomains" "b" "subdomains" "a" ]
  zoneOf = fqdn: lib.findFirst (zone: lib.hasSuffix ".${zone}" fqdn) null (lib.attrNames cfg.zones);
  cnamePaths = lib.mapAttrs (
    fqdn: _:
    let
      zone = zoneOf fqdn;
      labels = lib.reverseList (lib.splitString "." (lib.removeSuffix ".${zone}" fqdn));
    in
    [ zone ]
    ++ lib.concatMap (label: [
      "subdomains"
      label
    ]) labels
  ) (lib.filterAttrs (fqdn: _: zoneOf fqdn != null) cfg.cnames);
  allZones = lib.foldl' (
    zones: fqdn:
    lib.recursiveUpdate zones (lib.setAttrByPath cnamePaths.${fqdn} { CNAME = [ cfg.cnames.${fqdn} ]; })
  ) cfg.zones (lib.attrNames cnamePaths);
in
{
  imports = [
    ./zones/girl_pp_ua.nix
    ./zones/lunya_cc.nix
    ./zones/polaris.nix
  ];

  options.polaris.services.dns-server = {
    enable = lib.mkEnableOption "dns-server";
    loopbackAddress = lib.mkOption {
      type = lib.types.str;
      default = "127.0.17.53";
    };
    zones = lib.mkOption {
      type = lib.types.attrsOf lib.types.attrs;
      default = { };
    };
    cnames = lib.mkOption {
      type = with lib.types; attrsOf str;
      default = { };
      example = {
        "paperless.lunya.cc" = "astra.lunya.cc.";
      };
      description = "CNAMEs merged into whichever zone the name falls under, names outside our zones are ignored.";
    };
  };

  config = lib.mkIf cfg.enable {
    assertions = lib.mapAttrsToList (fqdn: path: {
      assertion = lib.all (record: !lib.hasAttrByPath (path ++ [ record ]) cfg.zones) [
        "CNAME"
        "A"
        "AAAA"
      ];
      message = "dns-server: ${fqdn} is generated from `cnames`, drop it from the zone file";
    }) cnamePaths;

    # TODO switch to coredns
    # services.coredns = {
    #   enable = true;
    # };
    services.nsd = rec {
      enable = true;
      interfaces = [
        cfg.loopbackAddress
        "eth0"
        "tailscale0"
      ];
      ipTransparent = true;
      ipFreebind = true;
      serverCount = 1;
      reuseport = serverCount > 1;
      roundRobin = true;
      ratelimit.enable = true;
      extraConfig = ''
        server:
          refuse-any: yes
      '';
      zones = lib.mapAttrs (name: zone: {
        data = inputs.dns.lib.toString name zone;
      }) allZones;
    };
    networking.firewall = {
      allowedTCPPorts = [ 53 ];
      allowedUDPPorts = [ 53 ];
    };
  };
}
