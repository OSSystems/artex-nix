# The runner image of upstream's Dockerfile.runner (BaaRai/ARTEX v0.7.3.1): the one container
# with the engine socket. curl and /bin/sh are for its compose healthcheck.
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
flake.lib.image pkgs {
  name = "artex-runner";
  packages = with pkgs; [
    curl
    dash
    (flake.lib.debianAlternatives pkgs { sh = lib.getExe dash; })
  ];
  copies = [ artex ];
  extraCommands = ''
    mkdir -p usr/local/bin
    cp ${artex}/bin/artex-runner usr/local/bin/
  '';
  config = {
    Entrypoint = [ "/usr/local/bin/artex-runner" ];
    ExposedPorts."8789/tcp" = { };
    Labels = {
      "org.opencontainers.image.title" = "ARTEX runner";
      "org.opencontainers.image.version" = artex.version;
    };
  };
  meta.description = "ARTEX sandbox runner image";
}
