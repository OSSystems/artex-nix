# artex-panel-tools, offline, against the upstream panel image (BaaRai/ARTEX
# v0.7.3.1, Dockerfile).
{
  pkgs,
  perSystem,
  flake,
  ...
}:
let
  inherit (pkgs) lib;

  tools = perSystem.self.artex-panel-tools;

  pythonModules = [
    "bs4"
    "colorama"
    "impacket.smbconnection"
    "jinja2"
    "lxml.etree"
    "paramiko"
    "requests"
    "scapy.all"
    "tqdm"
    "urllib3"
    "yaml"
  ];

  impacketLaunchers = [
    "netview"
    "rpcdump"
    "samrdump"
    "secretsdump"
    "wmiexec"
  ];

  covers =
    packages:
    lib.all (
      pkg: lib.all (l: lib.elem l tools.meta.license.licenses) (flake.lib.licensesOf pkg)
    ) packages;
in
flake.lib.toolsCheck pkgs {
  name = "tools-panel";
  inherit tools;

  # Where a tool prints its version as is, expect it, so a version bump cannot leave the audit behind.
  commands =
    with pkgs;
    [
      {
        cmd = "arp-scan --version";
        expect = "arp-scan ${arp-scan.version}";
      }
      {
        cmd = "arping --help";
        expect = "ARPing ${arping.version}";
      }
      {
        cmd = "bbot --version";
        expect = perSystem.self.bbot.version;
      }
      {
        cmd = "curl --version";
        expect = "curl ${curl.version}";
      }
      {
        cmd = "dalfox --version";
        expect = "dalfox ${dalfox.version}";
      }
      {
        cmd = "dig -v";
        expect = "DiG ${bind.version}";
      }
      {
        cmd = "ffuf -V";
        expect = "ffuf version: ${ffuf.version}";
      }
      {
        cmd = "fping --version";
        expect = "Version ${fping.version}";
      }
      {
        cmd = "git --version";
        expect = "git version ${git.version}";
      }
      {
        cmd = "hashcat --version";
        expect = hashcat.version;
      }
      {
        cmd = "host -V";
        expect = "host ${bind.version}";
      }
      {
        cmd = "httpx -version";
        expect = "v${httpx.version}";
      }
      # -h is the only way to make hydra print its version.
      {
        cmd = "hydra -h";
        status = 255;
        expect = "Hydra v${thc-hydra.version}";
      }
      {
        cmd = "ifconfig --version";
        expect = "net-tools ${nettools.version}";
      }
      {
        cmd = "ip -V";
        expect = "iproute2-${iproute2.version}";
      }
      {
        cmd = "jq --version";
        expect = "jq-${jq.version}";
      }
      # The jumbo snapshot prints its own version scheme.
      {
        cmd = "john";
        expect = "John the Ripper";
      }
      {
        cmd = "katana -version";
        expect = "v${katana.version}";
      }
      # No version option.
      {
        cmd = "nc -h";
        expect = "usage: nc";
      }
      {
        cmd = "ncrack --version";
        expect = "Ncrack version ${ncrack.version}";
      }
      {
        cmd = "netdiscover -h";
        status = 1;
        expect = "Netdiscover ${netdiscover.version}";
      }
      {
        cmd = "nmap --version";
        expect = "Nmap version ${nmap.version}";
      }
      {
        cmd = "nuclei -version";
        expect = "v${nuclei.version}";
      }
      {
        cmd = "ping -V";
        expect = "iputils ${iputils.version}";
      }
      {
        cmd = "python3 --version";
        expect = "Python ${python3.version}";
      }
      {
        cmd = "rg --version";
        expect = "ripgrep ${ripgrep.version}";
      }
      # Neither has a version option.
      {
        cmd = "rpcbind -h";
        status = 1;
        expect = "usage: rpcbind";
      }
      {
        cmd = "rpcinfo -h";
        status = 1;
        expect = "rpcinfo -p";
      }
      # showmount reports an older version than nfs-utils has.
      {
        cmd = "showmount --version";
        expect = "showmount for";
      }
      {
        cmd = "sqlite3 --version";
        expect = sqlite.version;
      }
      {
        cmd = "sqlmap --version";
        expect = sqlmap.version;
      }
      {
        cmd = "ssh -V";
        expect = "OpenSSH_${openssh.version}";
      }
      {
        cmd = "ssh-audit --help";
        expect = "ssh-audit v${ssh-audit.version}";
      }
      {
        cmd = "sshpass -V";
        expect = "sshpass ${sshpass.version}";
      }
      {
        cmd = "subfinder -version";
        expect = "v${subfinder.version}";
      }
      {
        cmd = "telnet --version";
        expect = "(GNU inetutils) ${inetutils.version}";
      }
      {
        cmd = "unzip -v";
        expect = "UnZip ${unzip.version}";
      }
      {
        cmd = "vim --version";
        expect = "Vi IMproved ${lib.versions.majorMinor vim.version}";
      }
      {
        cmd = "wget --version";
        expect = "GNU Wget ${wget.version}";
      }
      {
        cmd = "whois --version";
        expect = "Version ${whois.version}";
      }
      {
        cmd = "mkpasswd --version";
        expect = "mkpasswd ${mkpasswd.version}";
      }
      {
        cmd = "xxd -v";
        expect = "tinyxxd ${xxd.version}";
      }
      {
        cmd = "xz --version";
        expect = "xz (XZ Utils) ${xz.version}";
      }
    ]
    ++ map (name: {
      cmd = "impacket-${name} -h";
      expect = "Impacket v${python3.pkgs.impacket.version}";
    }) impacketLaunchers
    ++ [
      {
        cmd = "for example in ${python3.pkgs.impacket}/bin/*.py; do ! command -v \${example##*/} || exit 1; done";
      }
      { cmd = "python3 -c 'import ${lib.concatStringsSep ", " pythonModules}'"; }
      { cmd = "test -s ${tools}/etc/ssl/certs/ca-bundle.crt"; }
      { cmd = "test ${tools}/share/nuclei-templates -ef ${tools.nucleiTemplates}"; }
      # More than 10000, as the upstream Dockerfile asserts.
      {
        cmd = "n=$(NUCLEI_TEMPLATES_DIR=${tools.nucleiTemplates} DISABLE_NUCLEI_TEMPLATES_PUBLIC_DOWNLOAD=true nuclei -tl -silent -duc | wc -l); echo \"nuclei lists $n templates\"; test \"$n\" -gt 10000";
      }
    ];

  # Debian ships these in openssh-server, ncat, hostname and nfs-kernel-server, not in the image.
  absent = [
    "sshd"
    "ncat"
    "hostname"
    "rpc.nfsd"
  ];

  # Upstream's Python 3.12 has these; Python 3.13 removed them (PEP 594).
  missingModules = [
    "cgi"
    "crypt"
    "imghdr"
    "nntplib"
    "pipes"
    "telnetlib"
  ];

  upstream = perSystem.self.artex.src;
  pins = with pkgs; [
    {
      pkg = dalfox;
      file = "Dockerfile";
      prefix = "ARG DALFOX_VERSION=";
    }
    {
      pkg = ffuf;
      file = "Dockerfile";
      prefix = "ARG FFUF_VERSION=";
    }
    {
      pkg = httpx;
      file = "Dockerfile";
      prefix = "ARG HTTPX_VERSION=";
    }
    {
      pkg = katana;
      file = "Dockerfile";
      prefix = "ARG KATANA_VERSION=";
    }
    {
      pkg = nuclei;
      file = "Dockerfile";
      prefix = "ARG NUCLEI_VERSION=";
    }
    {
      pkg = nuclei-templates;
      file = "Dockerfile";
      prefix = "ARG NUCLEI_TEMPLATES_VERSION=";
    }
    {
      pkg = sqlmap;
      file = "Dockerfile";
      prefix = "ARG SQLMAP_VERSION=";
    }
    {
      pkg = subfinder;
      file = "Dockerfile";
      prefix = "ARG SUBFINDER_VERSION=";
    }
    {
      pkg = python3;
      file = "Dockerfile";
      prefix = "FROM python:";
    }
    {
      pkg = python3.pkgs.beautifulsoup4;
      file = "requirements-system.lock";
      prefix = "beautifulsoup4==";
    }
    {
      pkg = python3.pkgs.colorama;
      file = "requirements-system.lock";
      prefix = "colorama==";
    }
    {
      pkg = python3.pkgs.jinja2;
      file = "requirements-system.lock";
      prefix = "jinja2==";
    }
    {
      pkg = python3.pkgs.lxml;
      file = "requirements-system.lock";
      prefix = "lxml==";
      older = true;
    }
    {
      pkg = python3.pkgs.pyyaml;
      file = "requirements-system.lock";
      prefix = "pyyaml==";
    }
    {
      pkg = python3.pkgs.requests;
      file = "requirements-system.lock";
      prefix = "requests==";
    }
    {
      pkg = python3.pkgs.tqdm;
      file = "requirements-system.lock";
      prefix = "tqdm==";
    }
    {
      pkg = python3.pkgs.urllib3;
      file = "requirements-system.lock";
      prefix = "urllib3==";
      older = true;
    }
    {
      pkg = perSystem.self.bbot;
      file = "Dockerfile";
      prefix = "ARG BBOT_VERSION=";
    }
    {
      pkg = python3.pkgs.meteorjson;
      file = "requirements-bbot-meteorjson.lock";
      prefix = "meteorjson==";
    }
  ];

  assertions = [
    {
      assertion = covers perSystem.self.bbot.bundled;
      message = "the license covers bbot's Python modules and tools";
    }
    {
      assertion = covers tools.python.paths;
      message = "the license covers the modules of the Python environment";
    }
    {
      assertion = lib.elem lib.licenses.asl20 tools.meta.license.licenses;
      message = "the license names Apache-2.0, which the Python modules and bbot's tools carry";
    }
  ];
}
