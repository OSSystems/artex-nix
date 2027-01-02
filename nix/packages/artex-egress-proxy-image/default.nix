# The per-task egress proxy image of upstream's Dockerfile.egress-proxy (BaaRai/ARTEX v0.7.3.1).
# The runner starts one per task.
{
  pkgs,
  perSystem,
  flake,
  ...
}:
let
  inherit (perSystem.self) artex;
in
flake.lib.image pkgs {
  name = "artex-egress-proxy";
  packages = [ ];
  copies = [ artex ];
  users.exec = {
    uid = 10001;
    gid = 10001;
    home = "/nonexistent";
    shell = "/usr/sbin/nologin";
  };
  extraCommands = ''
    mkdir -p usr/local/bin
    cp ${artex}/bin/artex-egress-proxy usr/local/bin/
  '';
  config = {
    User = "10001:10001";
    Entrypoint = [ "/usr/local/bin/artex-egress-proxy" ];
    ExposedPorts = {
      "3128/tcp" = { };
      "1080/tcp" = { };
    };
    Labels = {
      "org.opencontainers.image.title" = "ARTEX egress proxy";
      "org.opencontainers.image.version" = artex.version;
    };
  };
  meta.description = "ARTEX per-task egress proxy image";
}
