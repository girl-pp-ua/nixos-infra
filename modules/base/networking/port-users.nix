{ config, lib, ... }:
let
  cfg = config.polaris.portUsers;
  users = lib.unique (lib.concatLists (lib.attrValues cfg));
in
{
  options.polaris.portUsers = lib.mkOption {
    type = with lib.types; attrsOf (listOf str);
    default = { };
    example = {
      "11434" = [ "paperless" ];
    };
    description = "TCP port -> the only users (besides root) that may connect to it from this host, locally or elsewhere";
  };

  config = lib.mkIf (cfg != { }) {
    # nft refuses the whole ruleset over one unknown user
    assertions = map (user: {
      assertion = config.users.users ? ${user};
      message = "polaris.portUsers: no such user: ${user}";
    }) users;

    networking.nftables = {
      tables.port-users = {
        family = "inet";
        content = ''
          chain output {
            type filter hook output priority filter; policy accept;
            ${lib.concatLines (
              lib.mapAttrsToList (
                port: allowed:
                "tcp dport ${port} ct state new meta skuid != { ${
                  lib.concatMapStringsSep ", " (u: ''"${u}"'') (lib.unique ([ "root" ] ++ allowed))
                } } counter reject with tcp reset"
              ) cfg
            )}
          }
        '';
      };
      # the users don't exist in the build sandbox
      preCheckRuleset = "sed -i 's/skuid != {[^}]*}/skuid != 0/' ruleset.conf";
    };
  };
}
