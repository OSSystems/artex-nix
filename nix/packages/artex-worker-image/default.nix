# The per-task worker image of upstream's Dockerfile.worker (BaaRai/ARTEX v0.7.2). The runner
# starts one per task. `.override { extraPackages = [ … ]; }` adds programs to it.
{
  pkgs,
  perSystem,
  flake,
  extraPackages ? [ ],
  ...
}:
let
  inherit (pkgs) lib python3;
  inherit (perSystem.self) artex artex-worker-tools;

  # sandbox/types.go (v0.7.2), WorkerPycachePrefix: the runner's PYTHONPYCACHEPREFIX, on a
  # read-only rootfs. Dockerfile.worker prebuilds the stdlib's bytecode there.
  pycachePrefix = "usr/local/lib/artex-pycache";
in
flake.lib.image pkgs {
  name = "artex-worker";
  packages = flake.lib.debianBase pkgs ++ [ (lib.hiPrio artex-worker-tools) ] ++ extraPackages;
  copies = [ artex ];
  users.exec = {
    uid = 10001;
    gid = 10001;
    home = "/home/exec";
    shell = "/bin/bash";
  };
  extraCommands = ''
    mkdir -p usr/local/bin workspace home/exec mnt/extra opt app ${pycachePrefix}
    cp ${artex}/bin/artex-exec-wrap usr/local/bin/
    # The task-proxy connect scan shadows nmap, as upstream installs it.
    cp ${artex}/bin/artex-nmap usr/local/bin/nmap
    ln -s /usr/bin/ffuf usr/local/bin/ffuf
    cp -r ${artex.src}/wordlists opt/wordlists
    cp -r ${artex.src}/skills app/skills
    chmod -R u+w,a+rX opt/wordlists app/skills
    ${lib.getExe python3} -X pycache_prefix="$PWD/${pycachePrefix}" -m compileall -q -j0 \
      -x '/(test|tests|idle_test)/' ${python3}/lib/${python3.libPrefix}
  '';
  fakeRootCommands = ''
    chown 10001:10001 workspace home/exec
  '';
  config = {
    User = "10001:10001";
    WorkingDir = "/workspace";
    Env = [
      "HOME=/home/exec"
      "LANG=C.UTF-8"
      "TERM=xterm"
      "WORDLISTS_DIR=/opt/wordlists"
      "FFUF_WORDLISTS_DIR=/opt/wordlists"
    ];
    Cmd = [
      "sleep"
      "infinity"
    ];
  };
  meta.description = "ARTEX per-task worker image";
}
