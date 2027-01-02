# Tools of the upstream panel image (BaaRai/ARTEX v0.7.3.1, Dockerfile: tools
# stage, runtime apt and pip, bbot), at nixpkgs versions.
{
  pkgs,
  perSystem,
  flake,
  pname,
  ...
}:
let
  inherit (pkgs) lib;

  debian = flake.lib.debianSubsets pkgs;

  # Like Debian's python3-impacket: five examples on PATH as impacket-<name>, the rest off PATH.
  python = pkgs.python3.buildEnv.override {
    extraLibs = with pkgs.python3.pkgs; [
      beautifulsoup4
      colorama
      impacket
      jinja2
      lxml
      paramiko
      pyyaml
      requests
      scapy
      tqdm
      urllib3
    ];
    postBuild = ''
      for name in netview rpcdump samrdump secretsdump wmiexec; do
        mv $out/bin/$name.py $out/bin/impacket-$name
      done
      for example in ${pkgs.python3.pkgs.impacket}/bin/*.py; do
        rm -f $out/bin/''${example##*/}
      done
    '';
  };

  packages = map lib.getBin (
    with pkgs;
    [
      # tools stage
      dalfox
      ffuf
      httpx
      katana
      nuclei
      nuclei-templates
      sqlmap
      subfinder

      # runtime stage: apt
      arp-scan
      arping
      # host: Debian's dnsutils depends on bind9-host
      bind.host
      cacert
      curl
      dnsutils
      fping
      git
      hashcat
      iproute2
      debian.inetutils-telnet
      debian.iputils-ping
      jq
      john
      ncrack
      netcat-openbsd
      netdiscover
      debian.net-tools
      debian.nfs-common
      debian.nmap
      debian.openssh-client
      ripgrep
      rpcbind
      sqlite
      ssh-audit
      sshpass
      thc-hydra
      unzip
      vim
      wget
      whois
      # mkpasswd: Debian's whois package ships it too
      mkpasswd
      xxd
      xz

      # runtime stage: pip, and python3-impacket, python3-paramiko and python3-scapy from apt
      python

      # runtime stage: bbot
      perSystem.self.bbot
    ]
  );
in
flake.lib.toolset pkgs {
  name = pname;
  description = "Tools of the upstream ARTEX panel image, from nixpkgs";
  inherit packages;

  passthru = {
    # For worker.extraPackages: the worker's own python3 has only requests and frida.
    inherit python;
    # For NUCLEI_TEMPLATES_DIR, with DISABLE_NUCLEI_TEMPLATES_PUBLIC_DOWNLOAD=true, as upstream
    # sets them. The package's path, not the env's: nuclei finds no templates through a symlink.
    nucleiTemplates = "${pkgs.nuclei-templates}/share/nuclei-templates";
  };
}
