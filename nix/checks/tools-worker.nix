{
  pkgs,
  perSystem,
  flake,
  ...
}:
let
  inherit (pkgs) lib;

  tools = perSystem.self.artex-worker-tools;
in
flake.lib.toolsCheck pkgs {
  name = "tools-worker";
  inherit tools;

  pinFiles = [ "${perSystem.self.artex.src}/Dockerfile.worker" ];
  older = [ "android-platform-tools" ];
  aliases.android-platform-tools = pkgs.android-tools;

  commands = with pkgs; {
    "bash --version" = "GNU bash, version ${lib.versions.majorMinor bashInteractive.version}";
    "curl --version" = "curl ${curl.version}";
    "dig -v" = "DiG ${bind.version}";
    "ffuf -V" = "ffuf version: ${ffuf.version}";
    "git --version" = "git version ${git.version}";
    "host -V" = "host ${bind.version}";
    "jq --version" = "jq-${jq.version}";
    # No version option.
    "nc -h" = "usage: nc";
    "perl --version" = "(v${perl.version})";
    "ping -V" = "iputils ${iputils.version}";
    "ps --version" = "procps-ng ${procps.version}";
    "python3 --version" = "Python ${python3.version}";
    "ssh -V" = "OpenSSH_${openssh.version}";
    "tmux -V" = "tmux ${tmux.version}";
    "wget --version" = "GNU Wget ${wget.version}";
    "frida --version" = python3.pkgs.frida-python.version;
    "frida-ps --version" = python3.pkgs.frida-python.version;
    # As Dockerfile.worker checks its own.
    "python3 -c 'import frida, frida_tools, requests; print(frida.__version__)'" =
      python3.pkgs.frida-python.version;
  };

  tests = [
    "test -s ${tools}/etc/ssl/certs/ca-bundle.crt"
    # openssh-client, as Debian ships it: no server.
    "! command -v nmap sshd"
  ];
}
