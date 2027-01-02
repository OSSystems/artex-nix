# Tools of the upstream worker image (BaaRai/ARTEX v0.7.3.1, Dockerfile.worker),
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

  python = pkgs.python3.withPackages (
    ps: with ps; [
      frida-python
      (toPythonModule pkgs.frida-tools)
      requests
    ]
  );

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
      python
      tmux
      wget
    ]
  );
in
flake.lib.toolset pkgs {
  name = pname;
  description = "Tools of the upstream ARTEX worker image, from nixpkgs";
  inherit packages;
  # For the worker image, which prebuilds its modules' bytecode.
  passthru = { inherit python; };
}
