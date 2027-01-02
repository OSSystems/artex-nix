# Starts the panel against a throwaway PostgreSQL and checks that it reports
# the packaged version and commit, and serves the web UI from its own binary.
{ pkgs, perSystem, ... }:
let
  inherit (perSystem.self) artex;
in
pkgs.stdenvNoCC.mkDerivation {
  name = "artex-embedded-ui";
  dontUnpack = true;

  nativeCheckInputs = with pkgs; [
    artex
    curl
    jq
    artex.postgresql
    postgresqlTestHook
  ];
  # As upstream's docker-compose.yml (v0.7.3.1).
  PGUSER = "artex";
  PGDATABASE = "artex";

  doCheck = true;
  checkPhase = ''
    runHook preCheck

    export ARTEX_PG_DSN="postgres://$PGUSER@/$PGDATABASE?host=$PGHOST&sslmode=disable"
    export ARTEX_CONFIG=$TMPDIR/config.json
    export ARTEX_SKILL_DIR=$TMPDIR/skills
    export ARTEX_JWT_KEY_DIR=$TMPDIR/keys
    # The build user is not root: the isolation self-test would stop the panel.
    export ARTEX_ALLOW_UNISOLATED=1

    addr=127.0.0.1:8787
    artex -addr "$addr" -proxy "" -data "$TMPDIR/data" -exec-uid -1 >panel.log 2>&1 &
    panel=$!
    fail() {
      echo "FAIL: $1"
      cat panel.log
      exit 1
    }

    for _ in $(seq 120); do
      curl -fsS "http://$addr/api/health" >health.json 2>/dev/null && break
      kill -0 "$panel" 2>/dev/null || fail "the panel exited"
      sleep 1
    done
    jq -e '.ok == true' health.json >/dev/null || fail "no answer on /api/health"

    # /api/health shows the build only when signed in, so use the banner.
    # An empty commit would match any binary, so check it is a hash first.
    grep -qF "version ${artex.version} " panel.log || fail "no version ${artex.version} in the banner"
    commit=$(cat ${artex.src}/COMMIT || true)
    [[ $commit =~ ^[0-9a-f]{40}$ ]] || fail "no commit hash in ${artex.src}/COMMIT"
    grep -qaF "$commit" ${artex}/bin/artex || fail "no commit $commit in the binary"

    curl -fsS "http://$addr/" -o index.html || fail "GET /"
    cmp index.html ${artex.webui}/index.html || fail "/ is not the export's index.html"
    chunk=$(grep -oE '/_next/static/chunks/[^"]+\.js' index.html | head -n 1 || true)
    [ -n "$chunk" ] || fail "no script chunk in index.html"
    curl -fsS "http://$addr$chunk" -o chunk.js || fail "GET $chunk"
    cmp chunk.js "${artex.webui}$chunk" || fail "$chunk differs from the export"

    kill "$panel"
    wait "$panel" || true

    runHook postCheck
  '';

  installPhase = ''
    touch $out
  '';
}
