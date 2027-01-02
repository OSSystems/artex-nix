# curl and /bin/sh are for the healthcheck.
{
  pkgs,
  perSystem,
  flake,
  ...
}:
let
  inherit (pkgs) lib;
  inherit (perSystem.self) artex;
in
flake.lib.image pkgs artex {
  name = "artex-runner";
  dockerfile = "Dockerfile.runner";
  packages = with pkgs; [
    curl
    dash
    (flake.lib.debianAlternatives pkgs { sh = lib.getExe dash; })
  ];
  extraCommands = ''
    mkdir -p usr/local/bin
    cp ${artex}/bin/artex-runner usr/local/bin/
  '';
  meta.description = "ARTEX sandbox runner image";
}
