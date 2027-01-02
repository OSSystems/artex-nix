{
  pkgs,
  perSystem,
  flake,
  ...
}:
let
  inherit (pkgs) lib;
  inherit (perSystem.self) artex bbot;

  tools = perSystem.self.artex-panel-tools;
in
flake.lib.toolsCheck pkgs {
  name = "tools-panel";
  inherit tools;

  pinFiles = [
    "${artex.src}/Dockerfile"
    "${artex.src}/requirements-system.lock"
    "${artex.src}/requirements-bbot-meteorjson.lock"
    "${bbot}/${pkgs.python3.sitePackages}/bbot/modules/*.py"
  ];
  older = [
    "legba"
    "lxml"
    "urllib3"
  ];
  unchecked = [
    # Packages of the image, not of the toolset.
    "node"
    "playwright"
    "playwright-cli"
    "playwright-mcp"
    # nixpkgs lacks it.
    "retirejs"
    # Requirements of requirements, which change with most nixpkgs updates.
    "certifi"
    "charset-normalizer"
    "idna"
    "soupsieve"
  ];

  commands =
    with pkgs;
    {
      "arp-scan --version" = "arp-scan ${arp-scan.version}";
      "arping --help" = "ARPing ${arping.version}";
      "bbot --version" = perSystem.self.bbot.version;
      "curl --version" = "curl ${curl.version}";
      "dalfox --version" = "dalfox ${dalfox.version}";
      "dig -v" = "DiG ${bind.version}";
      "ffuf -V" = "ffuf version: ${ffuf.version}";
      "fping --version" = "Version ${fping.version}";
      "git --version" = "git version ${git.version}";
      "hashcat --version" = hashcat.version;
      "host -V" = "host ${bind.version}";
      "httpx -version" = "v${httpx.version}";
      # -h is the only way to make hydra print its version, and exits with an error, as the others'.
      "hydra -h || true" = "Hydra v${thc-hydra.version}";
      "ifconfig --version" = "net-tools ${nettools.version}";
      "ip -V" = "iproute2-${iproute2.version}";
      "jq --version" = "jq-${jq.version}";
      # The jumbo snapshot prints its own version scheme.
      "john" = "John the Ripper";
      "katana -version" = "v${katana.version}";
      # No version option.
      "nc -h" = "usage: nc";
      "ncrack --version" = "Ncrack version ${ncrack.version}";
      "netdiscover -h || true" = "Netdiscover ${netdiscover.version}";
      "nmap --version" = "Nmap version ${nmap.version}";
      "nuclei -version" = "v${nuclei.version}";
      "ping -V" = "iputils ${iputils.version}";
      "python3 --version" = "Python ${python3.version}";
      "rg --version" = "ripgrep ${ripgrep.version}";
      # Neither has a version option.
      "rpcbind -h || true" = "usage: rpcbind";
      "rpcinfo -h || true" = "rpcinfo -p";
      # showmount reports an older version than nfs-utils has.
      "showmount --version" = "showmount for";
      "sqlite3 --version" = sqlite.version;
      "sqlmap --version" = sqlmap.version;
      "ssh -V" = "OpenSSH_${openssh.version}";
      "ssh-audit --help" = "ssh-audit v${ssh-audit.version}";
      "sshpass -V" = "sshpass ${sshpass.version}";
      "subfinder -version" = "v${subfinder.version}";
      "telnet --version" = "(GNU inetutils) ${inetutils.version}";
      "unzip -v" = "UnZip ${unzip.version}";
      "vim --version" = "Vi IMproved ${lib.versions.majorMinor vim.version}";
      "wget --version" = "GNU Wget ${wget.version}";
      "whois --version" = "Version ${whois.version}";
      "mkpasswd --version" = "mkpasswd ${mkpasswd.version}";
      "xxd -v" = "tinyxxd ${xxd.version}";
      "xz --version" = "xz (XZ Utils) ${xz.version}";
    }
    // lib.genAttrs' [ "netview" "rpcdump" "samrdump" "secretsdump" "wmiexec" ] (
      name: lib.nameValuePair "impacket-${name} -h" "Impacket v${python3.pkgs.impacket.version}"
    );

  tests = [
    "python3 -c 'import bs4, colorama, impacket.smbconnection, jinja2, lxml.etree, paramiko, requests, scapy.all, tqdm, urllib3, yaml'"
    "for example in ${pkgs.python3.pkgs.impacket}/bin/*.py; do ! command -v \${example##*/} || exit 1; done"
    "test -s ${tools}/etc/ssl/certs/ca-bundle.crt"
    "test ${tools}/share/nuclei-templates -ef ${tools.nucleiTemplates}"
    # More than 10000, as the upstream Dockerfile asserts.
    "n=$(NUCLEI_TEMPLATES_DIR=${tools.nucleiTemplates} DISABLE_NUCLEI_TEMPLATES_PUBLIC_DOWNLOAD=true nuclei -tl -silent -duc | wc -l); test $n -gt 10000"
    # Debian ships these in openssh-server, ncat, hostname and nfs-kernel-server, not in the image.
    "! command -v sshd ncat hostname rpc.nfsd"
  ];
}
