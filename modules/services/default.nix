{ ... }:
{
  imports = [
    # Base services
    ./caddy
    ./dns-server
    ./gatus
    ./nextcloud
    ./attic.nix
    ./backup.nix
    ./bookorbit.nix
    ./forgejo.nix
    ./home-assistant.nix
    ./hydra.nix
    ./firefly-iii.nix
    ./garage.nix
    ./immich.nix
    ./karakeep
    ./kanidm.nix
    ./legacy01
    ./minecraft-servers
    ./monitoring
    ./ntfy.nix
    ./pomerium.nix
    ./paperless.nix
    ./svn.nix
    ./tailscale.nix
  ];
}
