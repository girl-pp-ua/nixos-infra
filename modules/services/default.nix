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
    ./firefly-iii
    ./garage.nix
    ./immich.nix
    ./karakeep
    ./kanidm.nix
    ./legacy01
    ./llms
    ./mail
    ./minecraft-servers
    ./monitoring
    ./ntfy.nix
    ./pomerium.nix
    ./paperless.nix
    ./svn.nix
    ./tailscale.nix
  ];
}
