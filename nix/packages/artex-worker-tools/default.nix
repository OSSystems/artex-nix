# Tools of the upstream worker image (BaaRai/ARTEX v0.7.2, Dockerfile.worker),
# at nixpkgs versions. No nmap: upstream shadows it with the artex-nmap shim.
{
  pkgs,
  flake,
  pname,
  ...
}:
let
  inherit (pkgs) lib;

  debian = flake.lib.debianSubsets pkgs;

  packages = map lib.getBin (
    with pkgs;
    [
      bashInteractive
      # host: Debian's dnsutils depends on bind9-host
      bind.host
      cacert
      curl
      dnsutils
      ffuf
      git
      jq
      netcat-openbsd
      debian.openssh-client
      perl
      debian.iputils-ping
      procps
      python3
      tmux
    ]
  );
in
flake.lib.toolset pkgs {
  name = pname;
  description = "Tools of the upstream ARTEX worker image, from nixpkgs";
  inherit packages;
}
