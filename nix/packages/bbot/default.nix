# nixpkgs bbot with the module dependencies that upstream's image installs at
# build time (`bbot --install-all-deps`), so a scan installs nothing, with or
# without --no-deps.
{ pkgs, ... }:
let
  inherit (pkgs) lib;

  # Must be the interpreter nixpkgs builds bbot with.
  python3Packages = pkgs.python3.pkgs;

  # deps_pip of bbot's scan and output modules.
  modulePythonDeps = with python3Packages; [
    # baddns, baddns_direct, baddns_zone
    (toPythonModule pkgs.baddns)
    # badsecrets, telerik
    badsecrets
    # crt_db, output module postgres
    asyncpg
    # gowitness, output module sqlite
    aiosqlite
    # output modules kafka, mysql, rabbitmq, web_report, nats, neo4j and mongo
    aiokafka
    aiomysql
    aio-pika
    markdown
    nats-py
    neo4j
    pymongo
    # output modules mysql, postgres and sqlite (sqlmodel[asyncio]; sqlalchemy brings greenlet)
    sqlmodel
    # wafw00f
    (toPythonModule pkgs.wafw00f)
    # webbrute_shortnames
    numpy
  ];

  # Temporary: until nixpkgs' legba has sqlx 0.8; Rust 1.100 infers `!`, not `()`, in 0.7.4 (https://github.com/transact-rs/sqlx/issues/4247).
  legba = pkgs.legba.overrideAttrs (old: {
    postPatch = (old.postPatch or "") + ''
      pushd "$cargoDepsCopy"/source-registry-0/sqlx-postgres-0.7.4/src
      substituteInPlace connection/executor.rs \
        --replace-fail "recv_expect(MessageFormat::ParseComplete)" "recv_expect::<()>(MessageFormat::ParseComplete)"
      substituteInPlace copy.rs \
        --replace-fail "recv_expect(MessageFormat::ReadyForQuery)" "recv_expect::<()>(MessageFormat::ReadyForQuery)" \
        --replace-fail "conn.stream.recv_expect(MessageFormat::CommandComplete)" "conn.stream.recv_expect::<()>(MessageFormat::CommandComplete)"
      popd
    '';
  });

  # deps_ansible, deps_apt and deps_common of the modules, and unarchive's tools.
  moduleTools = with pkgs; [
    bzip2 # unarchive, through tar
    fingerprintx
    git # git_clone, gitdumper
    gnutar # unarchive
    gowitness
    gzip # unarchive, through tar
    legba
    masscan # portscan
    medusa
    nuclei
    p7zip # unarchive
    trajan
    trufflehog
    xz # unarchive, through tar
  ];

  # As upstream's requirements-bbot-meteorjson.lock: meteorjson-orjson's .pth hook makes
  # `import orjson` load meteorjson, since orjson 3.13.0 is unpatched (orjson stays for blastdns).
  dependencies = pkgs.bbot.dependencies ++ [ python3Packages.meteorjson-orjson ] ++ modulePythonDeps;
in
pkgs.bbot.overridePythonAttrs (old: {
  patches = (old.patches or [ ]) ++ [ ./no-deps-skips-core-deps.patch ];

  # trufflehog.py: nixpkgs' trufflehog wrapper already adds --no-update, and a repeat fails.
  # Temporary: until nixpkgs' trufflehog accepts --no-update (https://github.com/NixOS/nixpkgs/issues/597907).
  # defaults.yml: installs off by default, as with --no-deps: Nix supplies the dependencies.
  # Temporary: until bbot lets a package set its deps.behavior default (not reported: bbot takes
  # feature ideas on its Discord only).
  postPatch = (old.postPatch or "") + ''
    substituteInPlace bbot/modules/trufflehog.py \
      --replace-fail '"--no-update",' ""
    substituteInPlace bbot/defaults.yml \
      --replace-fail "behavior: abort_on_failure" "behavior: disable"
    # The modules' requirements become the wheel's own, for pythonRuntimeDepsCheckHook.
    HOME=$TMPDIR python - <<'EOF'
    from json import dumps
    from pathlib import Path
    from bbot.core.modules import MODULE_LOADER

    # nixpkgs lacks kreuzberg.
    modules = [m for name, m in MODULE_LOADER.preloaded().items() if name != "kreuzberg"]
    requirements = sorted({r for m in modules for r in m["deps"]["pip"]})
    project = Path("pyproject.toml")
    text = project.read_text()
    assert text.count("\ndependencies = [") == 1
    project.write_text(text.replace("\ndependencies = [", "\ndependencies = [" + "".join(dumps(r) + "," for r in requirements)))
    EOF
  '';

  inherit dependencies;
  nativeBuildInputs = (old.nativeBuildInputs or [ ]) ++ dependencies;

  # Newer than their modules declare, with the calls that the modules make.
  pythonRelaxDeps = old.pythonRelaxDeps ++ [
    "aio-pika"
    "aiokafka"
    "markdown"
    "wafw00f"
  ];

  # bbot's modules run these tools by name from PATH.
  makeWrapperArgs = (old.makeWrapperArgs or [ ]) ++ [
    "--suffix"
    "PATH"
    ":"
    (lib.makeBinPath moduleTools)
  ];

  # For the check of the versions that upstream pins.
  passthru = (old.passthru or { }) // {
    bundled = python3Packages.requiredPythonModules dependencies ++ moduleTools;
  };

  meta = old.meta // {
    # bbot 3 is AGPL-3.0 (pyproject.toml); nixpkgs still says GPL-3.0.
    # Temporary: until nixpkgs' bbot has meta.license agpl3Only (not reported upstream yet).
    license = lib.licenses.agpl3Only;
    platforms = lib.platforms.linux;
  };
})
