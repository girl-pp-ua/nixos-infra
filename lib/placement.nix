# options for a service placed on one host by services.nix
lib: config: cfg: {
  enable = lib.mkOption {
    type = lib.types.bool;
    default = cfg.on != null;
    defaultText = lib.literalExpression "on != null";
    description = "Whether the service is enabled at all.";
  };
  on = lib.mkOption {
    type = with lib.types; nullOr str;
    default = null;
    description = "Host running this service.";
  };
  edge = lib.mkOption {
    type = with lib.types; nullOr str;
    default = cfg.on;
    defaultText = lib.literalExpression "on";
    description = "Host terminating tls for the service's site, if it has one.";
  };
  enabled-here = lib.mkOption {
    type = lib.types.bool;
    readOnly = true;
    default = cfg.enable && cfg.on == config.networking.hostName;
    description = "Whether the service runs on this host.";
  };
}
