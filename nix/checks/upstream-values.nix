# The values that this flake repeats from ARTEX are still those of the packaged source.
{
  pkgs,
  perSystem,
  ...
}:
let
  inherit (pkgs) lib;
  inherit (perSystem.self) artex artex-worker-image;
  changes = ../../.github/update/upstream-changes.sh;
  files = ../../.github/update/upstream-files;
in
pkgs.runCommand "upstream-values" { } ''
  cd ${artex.src}
  failed=0
  same() {
    if [[ $2 == "$3" ]]; then
      echo "ok   $1: $2"
    else
      echo "FAIL $1: $2 here, '$3' upstream"
      failed=1
    fi
  }

  same "the web UI's Node.js" ${lib.versions.major artex.webui.nodejs.version} \
    "$(sed -nE 's/^FROM .*node:([0-9]+)-.* AS web$/\1/p' Dockerfile)"
  same PostgreSQL ${lib.versions.major artex.postgresql.version} \
    "$(sed -nE 's/^ *image: postgres:([0-9]+)-.*/\1/p' docker-compose.yml)"
  same "the worker's bytecode directory" /${artex-worker-image.pycachePrefix} \
    "$(sed -nE 's/^\tWorkerPycachePrefix = "(.*)"$/\1/p' sandbox/types.go)"

  while IFS= read -r path; do
    [[ -e $path ]] || { echo "FAIL .github/update/upstream-files: ARTEX has no $path"; failed=1; }
  done <${files}

  mkdir -p $TMPDIR/{old,new}/{same,edited}
  echo 1 | tee $TMPDIR/{old,new}/{same/file,edited/file,gone} >/dev/null
  echo 2 >$TMPDIR/new/edited/file
  rm $TMPDIR/new/gone
  same "the changes that the daily update reports" \
    "$(printf '%s\n' same edited gone new | bash ${changes} $TMPDIR/old $TMPDIR/new)" \
    $'- `edited`\n- `gone` (gone)\n- `new` (gone)'

  [ "$failed" = 0 ]
  touch $out
''
