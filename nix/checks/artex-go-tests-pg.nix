# Runs ARTEX's Go tests against a throwaway PostgreSQL, as upstream CI does.
{ pkgs, perSystem, ... }:
let
  inherit (perSystem.self) artex;
  # Upstream CI's postgres service (.github/workflows/ci.yml, v0.7.3.1).
  pg = {
    user = "artex";
    password = "testpass";
    database = "artextest";
    port = 5432;
  };
  # TCP needs a password, as TestConnectWithoutPasswordRealPG expects.
  hba = pkgs.writeText "pg_hba.conf" ''
    local all all trust
    host all all 127.0.0.1/32 scram-sha-256
    host all all ::1/128 scram-sha-256
  '';
in
artex.overrideAttrs (old: {
  pname = "artex-go-tests-pg";
  # Under the new pname, the vendored modules would be fetched again.
  inherit (artex) goModules;

  dontBuild = true;
  doInstallCheck = false;
  # As upstream CI (-p 1): in parallel, test packages delete each other's rows.
  goTestJobs = 1;

  nativeCheckInputs =
    old.nativeCheckInputs
    ++ (with pkgs; [
      artex.postgresql
      postgresqlTestHook
    ]);
  PGUSER = pg.user;
  PGDATABASE = pg.database;
  PGPORT = pg.port;
  postgresqlTestUserOptions = "LOGIN SUPERUSER PASSWORD '${pg.password}'";
  postgresqlEnableTCP = 1;
  postgresqlExtraSettings = ''
    hba_file = '${hba}'
    port = ${toString pg.port}
    # The database is thrown away: without this, the tests that replay every migration take
    # the db package past go test's 10 minutes.
    fsync = off
    synchronous_commit = off
    full_page_writes = off
  '';
  # An attribute, not in a phase: phases are environment variables too, and
  # TestSealedEnvironmentHandoff fails on "ARTEX_PG_DSN=" in any of them.
  # Temporary: until an ARTEX release has https://github.com/BaaRai/ARTEX/pull/2757 (merged after v0.7.3.1).
  ARTEX_PG_DSN = "postgres://${pg.user}:${pg.password}@127.0.0.1:${toString pg.port}/${pg.database}?sslmode=disable";

  # Without a database the database tests skip themselves, so check that each
  # test database (db.SuffixTestDatabase) got a schema.
  postCheck = ''
    suffixes=$(grep -rho --include='*_test.go' --exclude-dir=vendor \
      'SuffixTestDatabase("[^"]*")' . | sed 's/.*("\(.*\)")/\1/' | sort -u) || true
    if [ -z "$suffixes" ]; then
      echo "FAIL: no SuffixTestDatabase calls, so no test databases to check"
      exit 1
    fi
    hasSchema() {
      [ "$(psql -d "${pg.database}_$1" -XAtc \
        "SELECT count(*) > 0 FROM pg_tables WHERE schemaname = 'public'" || echo f)" = t ]
    }
    missing=$(for suffix in $suffixes; do hasSchema "$suffix" || echo "$suffix"; done)
    [ -z "$missing" ] || {
      echo "FAIL: no schema in the test database (${pg.database}_<package>) of:" $missing
      exit 1
    }
    echo "Test databases created, with a schema:" $suffixes
  '';
})
