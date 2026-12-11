{
  config,
  pkgs,
  lib,
}:
let
  ff = config.services.firefly-iii;
in
rec {
  identityHeader = "X-Pomerium-Claim-Email";
  upstreamDir = "/run/pomerium-upstreams";

  php = pkg: pool: fastcgiExtra: ''
    root * ${pkg}/public
    php_fastcgi unix/${config.services.phpfpm.pools.${pool}.socket} {
      ${fastcgiExtra}
    }
    file_server
  '';
  # the port only keys the vhost, it listens on the socket alone
  socketVhost = port: sock: pkg: pool: {
    "http://:${toString port}".extraConfig = ''
      bind unix/${sock}|0666
      # unix peers have no REMOTE_ADDR, so laravel never trusts X-Forwarded-Proto here
      ${php pkg pool "env HTTPS on"}
    '';
  };
  caddyOwnsSocket = {
    "listen.owner" = config.services.caddy.user;
    "listen.group" = config.services.caddy.group;
  };
}
