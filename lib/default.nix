{ ... }:
{
  idp = import ./idp.nix;
  placement = import ./placement.nix;
  gitInsteadOfEnv = import ./git-insteadof.nix;
}
