{ ... }:
{
  imports = [
    # Base services
    ./caddy
    ./dns-server
    ./experimental
    ./gatus
    ./nextcloud
    ./attic.nix
    ./backup.nix
    ./bookorbit.nix
    ./dashy.nix
    ./forgejo.nix
    ./home-assistant.nix
    ./hydra.nix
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
    ./tailscale.nix
  ];
}
