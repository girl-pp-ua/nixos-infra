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

  # `tok mint` prints a fresh personal access token for the firefly owner, `tok revoke` drops it.
  # for jobs that only take a PAT, mint per run and revoke on exit
  ownerToken =
    name:
    let
      script = pkgs.writeText "firefly-iii-owner-token.php" ''
        <?php
        require $argv[1] . '/vendor/autoload.php';
        $app = require $argv[1] . '/bootstrap/app.php';
        $app->make(Illuminate\Contracts\Console\Kernel::class)->bootstrap();
        $user = FireflyIII\User::whereHas('roles', fn ($q) => $q->where('name', 'owner'))->firstOrFail();
        $user->tokens()->where('name', $argv[3])->delete();
        if ($argv[2] === 'mint') {
            // bootstrap can log to stdout, the token is the last line
            echo "\n", $user->createToken($argv[3])->accessToken;
        }
      '';
    in
    ''
      tok() {
        ${pkgs.util-linux}/bin/runuser -u ${ff.user} -- \
          ${ff.package.phpPackage}/bin/php ${script} ${ff.package} "$1" ${lib.escapeShellArg name} | ${pkgs.coreutils}/bin/tail -n1
      }
    '';

  # root jobs that mint an owner token and drop to their own user
  tokenJobHardening = {
    # root only to runuser to firefly-iii and the job user
    CapabilityBoundingSet = [
      "CAP_SETUID"
      "CAP_SETGID"
    ];
    NoNewPrivileges = true;
    ProtectSystem = "strict";
    ProtectHome = true;
    PrivateTmp = true;
    PrivateDevices = true;
    ProtectProc = "invisible";
    ProcSubset = "pid";
    ProtectKernelTunables = true;
    ProtectKernelModules = true;
    ProtectKernelLogs = true;
    ProtectControlGroups = true;
    ProtectClock = true;
    ProtectHostname = true;
    RestrictNamespaces = true;
    RestrictRealtime = true;
    RestrictSUIDSGID = true;
    LockPersonality = true;
    RemoveIPC = true;
    UMask = "0077";
    RestrictAddressFamilies = [
      "AF_UNIX"
      "AF_INET"
      "AF_INET6"
    ];
    SystemCallArchitectures = "native";
    SystemCallFilter = [ "@system-service" ];
    SystemCallErrorNumber = "EPERM";
    # the internet and the loopback firefly vhost only
    IPAddressDeny = [
      "10.0.0.0/8"
      "100.64.0.0/10"
      "172.16.0.0/12"
      "192.168.0.0/16"
      "link-local"
      "fc00::/7"
    ];
    IPAddressAllow = "localhost";
  };
}
