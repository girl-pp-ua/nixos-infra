{
  config,
  inputs,
  lib,
  ...
}:
let
  inherit (inputs.dns.lib.combinators) spf host;
  inherit (config.polaris) hosts;
  mail = config.polaris.services.mail;
  name = "lunya.cc";
in
{
  polaris.services.dns-server.zones.${name} = {
    TTL = 1800; # 30 minutes
    SOA = {
      nameServer = "ns1.${name}.";
      adminEmail = "hostmaster@${name}";
      serial = 2026121302; # YYYYMMDDNN
    };

    NS = [
      "ns1"
      "ns2"
    ];

    MX = [
      {
        preference = 10;
        exchange = "${mail.webDomain}.";
      }
    ];
    DMARC = [
      {
        p = "reject";
        sp = "reject";
        adkim = "strict";
        aspf = "strict";
        rua = "mailto:postmaster@${name}";
      }
    ];
    TXT = [
      (spf.strict [ "mx" ])
      "$argon2id$v=19$m=512,t=256,p=1$9qUkhB9I4tK2n5v00pLnvg$yAO8W0NDNMJY/CwJPieSTfWUh8OqCSEFY0xMrunlD6U" # keyoxide
      "google-site-verification=-4kbF70BCsXL41ZLeBYq_U40bHqFwuM04XwRtkhvR5M"
    ];

    subdomains = {
      oci1 = with hosts.oci1.public; host ipv4 ipv6;
      oci2 = with hosts.oci2.public; host ipv4 ipv6;
      astra = with hosts.astra.public; host ipv4 ipv6;
      amoeba = (with hosts.amoeba.public; host ipv4 ipv6) // {
        TXT = [ (spf.strict [ "a" ]) ];
      };

      # mx, not cname
      ${lib.removeSuffix ".${name}" mail.webDomain} = with hosts.${mail.on}.public; host ipv4 ipv6;
      _mta-sts.TXT = [ "v=STSv1; id=${mail.mtaSts.id}" ];
      _tls.subdomains._smtp.TXT = [ "v=TLSRPTv1; rua=mailto:postmaster@${name}" ];

      ns1 = with hosts.oci1.public; host ipv4 ipv6;
      ns2 = with hosts.oci2.public; host ipv4 ipv6;

      # services are generated, see polaris.services.dns-server.cnames

      # garage web
      on.subdomains.devlootbox.subdomains.media-cdn = {
        CNAME = [ "t.sni.global.fastly.net." ];
        subdomains._acme-challenge.CNAME = [ "nctt1lrellffmz7wiv.fastly-validations.com." ];
      };

      _atproto.TXT = [ "did=did:plc:wvftnj7awmh4gwf3pt5mlvwq" ];
    };
  };
}
