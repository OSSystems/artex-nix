# bbot as ARTEX runs it: offline, no sudo, a fresh home and only coreutils on PATH.
{ pkgs, perSystem, ... }:
let
  inherit (pkgs) lib;
  inherit (perSystem.self) artex bbot;

  # Those of bbot's own module tests that need no network, container or Chromium.
  moduleTests = [
    "baddns_zone"
    "badsecrets"
    "crt_db"
    "fingerprintx"
    "git_clone"
    "sqlite"
    "telerik"
    "trajan"
    "trufflehog"
    "wafw00f"
    "web_report"
  ];

  moduleToolsPath = lib.makeBinPath (lib.filter (p: !p ? pythonModule) bbot.bundled);

  python = pkgs.python3.withPackages (
    ps:
    bbot.dependencies
    ++ (with ps; [
      fastapi
      pytest
      pytest-asyncio
      pytest-benchmark
      pytest-env
      pytest-httpserver
      pytest-rerunfailures
      pytest-timeout
      pytest-xdist
      uvicorn
      werkzeug
    ])
  );
in
pkgs.runCommand "tools-bbot" { nativeBuildInputs = [ pkgs.libredirect.hook ]; } ''
  # The module tests below run without the wrapper.
  moduleToolsPath=${moduleToolsPath}
  for dir in ''${moduleToolsPath//:/ }; do
    grep -qF "$dir" ${lib.getExe bbot} || { echo "bbot's wrapper lacks $dir"; exit 1; }
  done

  # bbot's DNS client needs a resolver, and the sandbox has none; nothing answers here.
  echo nameserver 127.0.0.1 >resolv.conf
  export NIX_REDIRECTS=/etc/resolv.conf=$PWD/resolv.conf

  dry_run() {
    echo "bbot $*"
    mkdir -p "$TMPDIR/$1"
    HOME=$TMPDIR/$1 PATH=${pkgs.coreutils}/bin ${lib.getExe bbot} -t example.com --dry-run --no-color "''${@:2}" \
      </dev/null >log 2>&1 || { cat log; exit 1; }
    ! grep -E 'Installing|\[(ERRR|CRIT)\]' log
  }
  # The modules of upstream's image test; gowitness needs Chromium, and retirejs network access.
  modules=$(sed -nE '/gowitness,/s/.*bbot --dry-run .* -m (\S+) --no-color.*/\1/p' ${artex.src}/Dockerfile | sed 's/,gowitness,retirejs//')
  [[ -n $modules ]]
  dry_run image -m "$modules"
  dry_run skill -m "$modules,baddns,badsecrets,fingerprintx,legba,trufflehog" -om json,txt -o bbot-output -n skill -y --no-deps

  export HOME=$TMPDIR/tests PATH=${python}/bin:${moduleToolsPath}:$PATH
  mkdir -p "$HOME" tests
  cp -r ${bbot}/${pkgs.python3.sitePackages}/bbot tests
  chmod -R u+w tests
  cd tests
  sed -i 's/behavior: retry_failed/behavior: disable/' bbot/test/test.conf
  printf '[pytest]\nenv = BBOT_TESTING=True\nasyncio_mode = auto\nasyncio_default_fixture_loop_scope = session\n' >pytest.ini
  python - <<'EOF'
  import orjson, meteorjson
  from bbot.core.modules import MODULE_LOADER
  assert orjson is meteorjson, orjson.__file__
  for name in MODULE_LOADER.preloaded():
      if name != "kreuzberg":
          MODULE_LOADER.load_module(name)
  EOF
  pytest -q -k 'not RAWText' -n "$NIX_BUILD_CORES" --timeout 120 bbot/test/test_step_2/module_tests/test_module_{${lib.concatStringsSep "," moduleTests}}.py
  touch $out
''
