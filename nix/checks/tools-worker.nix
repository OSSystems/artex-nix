# artex-worker-tools, offline, against the upstream worker image (BaaRai/ARTEX
# v0.7.3.1, Dockerfile.worker).
{
  pkgs,
  perSystem,
  flake,
  ...
}:
let
  inherit (pkgs) lib;

  tools = perSystem.self.artex-worker-tools;

  member =
    toolset: name:
    lib.findSingle (pkg: lib.getName pkg == name) (throw "${toolset.name} has no package named ${name}")
      (throw "${toolset.name} has more than one package named ${name}")
      toolset.packages;

  ping = member tools "iputils-ping";
  panelPing = member perSystem.self.artex-panel-tools "iputils-ping";
in
flake.lib.toolsCheck pkgs {
  name = "tools-worker";
  inherit tools;

  # Where a tool prints its version as is, expect it, so a version bump cannot leave the audit behind.
  commands = with pkgs; [
    {
      cmd = "bash --version";
      expect = "GNU bash, version ${lib.versions.majorMinor bashInteractive.version}";
    }
    {
      cmd = "curl --version";
      expect = "curl ${curl.version}";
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
      cmd = "git --version";
      expect = "git version ${git.version}";
    }
    {
      cmd = "host -V";
      expect = "host ${bind.version}";
    }
    {
      cmd = "jq --version";
      expect = "jq-${jq.version}";
    }
    # No version option.
    {
      cmd = "nc -h";
      expect = "usage: nc";
    }
    {
      cmd = "perl --version";
      expect = "(v${perl.version})";
    }
    {
      cmd = "ping -V";
      expect = "iputils ${iputils.version}";
    }
    {
      cmd = "ps --version";
      expect = "procps-ng ${procps.version}";
    }
    {
      cmd = "python3 --version";
      expect = "Python ${python3.version}";
    }
    {
      cmd = "ssh -V";
      expect = "OpenSSH_${openssh.version}";
    }
    {
      cmd = "tmux -V";
      expect = "tmux ${tmux.version}";
    }
    {
      cmd = "wget --version";
      expect = "GNU Wget ${wget.version}";
    }
    {
      cmd = "frida --version";
      expect = python3.pkgs.frida-python.version;
    }
    {
      cmd = "frida-ps --version";
      expect = python3.pkgs.frida-python.version;
    }
    # As Dockerfile.worker checks its own.
    {
      cmd = "python3 -c 'import frida, frida_tools, requests; print(frida.__version__)'";
      expect = python3.pkgs.frida-python.version;
    }
    { cmd = "test -s ${tools}/etc/ssl/certs/ca-bundle.crt"; }
  ];

  absent = [
    "nmap"
    # openssh-client, as Debian ships it: no server.
    "sshd"
  ];

  # Debian bookworm's Python 3.11 has these; Python 3.12 and 3.13 (PEP 594) removed them.
  missingModules = [
    "asynchat"
    "asyncore"
    "distutils"
    "imp"
    "smtpd"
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
      pkg = ffuf;
      file = "Dockerfile.worker";
      prefix = "ARG FFUF_VERSION=";
    }
    {
      pkg = python3.pkgs.frida-python;
      file = "Dockerfile.worker";
      prefix = "ARG FRIDA_VERSION=";
    }
    {
      pkg = frida-tools;
      file = "Dockerfile.worker";
      prefix = "ARG FRIDA_TOOLS_VERSION=";
    }
    {
      pkg = android-tools;
      file = "Dockerfile.worker";
      prefix = "ARG ANDROID_PLATFORM_TOOLS_VERSION=";
      older = true;
    }
  ];

  assertions = [
    {
      assertion = ping.outPath == panelPing.outPath;
      message = "the worker's ping ${ping} is the panel's ${panelPing}";
    }
  ];
}
