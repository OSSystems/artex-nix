# The per-task worker image of upstream's Dockerfile.worker (BaaRai/ARTEX v0.7.3.1). The runner
# starts one per task. `.override { extraPackages = [ … ]; }` adds programs to it.
{
  pkgs,
  perSystem,
  flake,
  extraPackages ? [ ],
  ...
}:
let
  inherit (pkgs) lib python3 android-tools;
  inherit (perSystem.self) artex artex-worker-tools;
  inherit (artex-worker-tools) python;

  # sandbox/types.go (v0.7.3.1), WorkerPycachePrefix: the runner's PYTHONPYCACHEPREFIX, on a
  # read-only rootfs. Dockerfile.worker prebuilds the bytecode of the stdlib and
  # of the installed packages there.
  pycachePrefix = "usr/local/lib/artex-pycache";
in
flake.lib.image pkgs {
  name = "artex-worker";
  packages = flake.lib.debianBase pkgs ++ [ (lib.hiPrio artex-worker-tools) ] ++ extraPackages;
  copies = [
    artex
    android-tools
  ];
  users.exec = {
    uid = 10001;
    gid = 10001;
    home = "/home/exec";
    shell = "/bin/bash";
  };
  extraCommands = ''
    mkdir -p usr/local/bin workspace home/exec mnt/extra opt app usr/local/lib/artex-adb ${pycachePrefix}
    # Upstream's Landlock policy (landlock/worker_policy.go), which the runner applies to each
    # command, lets it read and run what is in /usr, /lib and the like, not in /nix/store,
    # where every program here is. The policy names /libx32 too, which x86_64 has no use for,
    # and follows a link there. Temporary: until an ARTEX release has ARTEX_WORKER_EXEC_DIR
    # (https://github.com/BaaRai/ARTEX/pull/2801, open) or another way to name an image's directory.
    ln -s /nix/store libx32
    cp ${artex}/bin/{artex-exec-wrap,artex-adb-relay,artex-adb-broker,artex-android-surface} usr/local/bin/
    # The adb on PATH is upstream's shim, which reaches the task's device through its proxy.
    cp ${artex}/bin/artex-adb usr/local/bin/adb
    ln -s ${lib.getExe' android-tools "adb"} usr/local/lib/artex-adb/adb.real
    # The task-proxy connect scan shadows nmap, as upstream installs it.
    cp ${artex}/bin/artex-nmap usr/local/bin/nmap
    ln -s /usr/bin/ffuf usr/local/bin/ffuf
    cp -r ${artex.src}/wordlists opt/wordlists
    cp -r ${artex.src}/skills app/skills
    chmod -R u+w,a+rX opt/wordlists app/skills
    # The packages one by one: compileall does not follow the links that the environment has.
    ${python}/bin/python3 -X pycache_prefix="$PWD/${pycachePrefix}" -m compileall -q -j0 \
      -x '/(test|tests|idle_test)/' ${python3}/lib/${python3.libPrefix} \
      ${python}/${python.sitePackages} ${python}/${python.sitePackages}/*/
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
    Labels = {
      "org.opencontainers.image.title" = "ARTEX worker";
      "org.opencontainers.image.version" = artex.version;
    };
  };
  passthru = { inherit pycachePrefix; };
  meta.description = "ARTEX per-task worker image";
}
