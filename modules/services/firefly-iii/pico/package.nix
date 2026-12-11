{
  lib,
  fetchFromGitHub,
  php84,
  buildNpmPackage,
  nodejs,
  dataDir ? "/var/lib/firefly-pico",
}:
let
  version = "1.13.2";
  src = fetchFromGitHub {
    owner = "cioraneanu";
    repo = "firefly-pico";
    rev = version;
    hash = "sha256-A9gQmBe5+E+tNVr2zUHaf49WDK6xFcgef0z+DLhjSG0=";
  };
  php = php84.buildEnv {
    extensions =
      { enabled, all }:
      enabled ++ [ all.pdo_pgsql ];
  };
  front = buildNpmPackage {
    pname = "firefly-pico-front";
    inherit version nodejs;
    src = "${src}/front";
    npmDepsHash = "sha256-CtniuLg9vOV+f+NQPzdKjYXWhPkaWubm+lGpjkvO0gM=";
    makeCacheWritable = true;
    env = {
      NUXT_PUBLIC_VERSION = version;
      NUXT_TELEMETRY_DISABLED = "1";
    };
    npmBuildScript = "generate";
    installPhase = ''
      runHook preInstall
      cp -r .output/public $out
      runHook postInstall
    '';
  };
in
php.buildComposerProject2 {
  pname = "firefly-pico";
  inherit version;
  src = "${src}/back";
  vendorHash = "sha256-xV7bGMRE49lVXJzJ9GxtYf7PJT4my4tzAKG+Q2V9vUs=";
  composerNoScripts = true;

  postInstall = ''
    mv $out/share/php/firefly-pico/* $out/
    rm -r $out/share $out/storage $out/bootstrap/cache
    ln -s ${dataDir}/storage $out/storage
    ln -s ${dataDir}/cache $out/bootstrap/cache
    echo ${version} > $out/VERSION
  '';

  passthru = {
    inherit php;
    front = front;
    phpPackage = php;
  };

  meta = {
    description = "Mobile friendly companion web app for Firefly III";
    homepage = "https://github.com/cioraneanu/firefly-pico";
    license = lib.licenses.agpl3Only;
  };
}
