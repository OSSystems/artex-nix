{
  pkgs,
  perSystem,
  flake,
  ...
}:
let
  inherit (perSystem.self) artex;
in
flake.lib.image pkgs artex {
  name = "artex-egress-proxy";
  dockerfile = "Dockerfile.egress-proxy";
  packages = [ ];
  extraCommands = ''
    mkdir -p usr/local/bin
    cp ${artex}/bin/artex-egress-proxy usr/local/bin/
  '';
  meta.description = "ARTEX per-task egress proxy image";
}
