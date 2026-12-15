# Moves the packages in playwright-browsers' passthru.pins to the
# PLAYWRIGHT*_VERSION ARGs of an ARTEX tag's Dockerfile, then regenerates
# browsers.json from their playwright-core copies.

usage="usage: playwright-browsers-update <ARTEX release tag, such as v0.7.2>"
if [[ ${1-} == -h || ${1-} == --help ]]; then
  echo "$usage"
  exit 0
fi
# MAJOR.MINOR.PATCH, as ARTEX's server/playwright_pins_test.go (v0.7.2) parses it.
release='(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)'
if [[ $# -ne 1 || ! $1 =~ ^v$release$ ]]; then
  echo "$usage" >&2
  exit 2
fi
ref=$1

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

# browser-registry passes a local Dockerfile, as its sandbox has no network.
dockerfile=${ARTEX_DOCKERFILE-}
if [[ -z $dockerfile ]]; then
  dockerfile=$work/Dockerfile
  curl -fsSL -o "$dockerfile" "https://raw.githubusercontent.com/BaaRai/ARTEX/$ref/Dockerfile"
fi
pins=$(jq -r --arg ref "$ref" --rawfile dockerfile "$dockerfile" -f "$PINS_JQ" "$PINS_JSON")
attrs=()
declare -A versions
while read -r attr version; do
  echo "ARTEX $ref pins $attr $version"
  attrs+=("$attr")
  versions[$attr]=$version
done <<<"$pins"

cd "$(git rev-parse --show-toplevel)"
dir=nix/packages/playwright-browsers

for attr in "${attrs[@]}"; do
  if [[ -f nix/packages/$attr/package-lock.json ]]; then
    nix-update --flake "$attr" --version="${versions[$attr]}" --generate-lockfile
  else
    nix-update --flake "$attr" --version="${versions[$attr]}"
  fi
done

# Every locked playwright-core copy except dev ones, which the build prunes.
cores=()
for attr in "${attrs[@]}"; do
  lock=nix/packages/$attr/package-lock.json
  if [[ ! -f $lock ]]; then
    lock=$(nix build --no-link --print-out-paths ".#$attr.src")/package-lock.json
  fi
  copies=$(jq -c '.packages | to_entries[]
    | select((.key | test("(^|/)node_modules/playwright-core$")) and .value.dev != true)
    | .value' "$lock")
  if [[ -z $copies ]]; then
    echo "$attr: $lock locks no playwright-core" >&2
    exit 1
  fi
  while IFS= read -r core; do
    tarball=$(nix store prefetch-file --json --hash-type sha512 "$(jq -r .resolved <<<"$core")")
    if [[ $(jq -r .hash <<<"$tarball") != "$(jq -r .integrity <<<"$core")" ]]; then
      echo "$attr: a playwright-core tarball does not match the integrity in $lock" >&2
      exit 1
    fi
    unpacked=$work/${#cores[@]}
    mkdir "$unpacked"
    tar -xzf "$(jq -r .storePath <<<"$tarball")" -C "$unpacked"
    cores+=("$unpacked/package")
  done <<<"$copies"
done

node "$REGISTRY_JS" list "${cores[@]}" >"$work/builds.json"

jq --slurpfile old "$dir/browsers.json" 'map(. as $build | . + {
  hash: (first($old[0][] | select(.directory == $build.directory and .urls == $build.urls) | .hash) // null)
})' "$work/builds.json" >"$work/carried.json"
jq -r '.[] | select(.hash == null) | "\(.directory) \(.urls[0])"' "$work/carried.json" |
  while read -r directory url; do
    nix store prefetch-file --json "$url" | jq --arg directory "$directory" '{($directory): .hash}'
  done |
  jq -s --slurpfile carried "$work/carried.json" \
    'add as $fetched | $carried[0] | map(.hash //= $fetched[.directory])' >"$work/browsers.json"
mv "$work/browsers.json" "$dir/browsers.json"

echo "$dir/browsers.json:"
jq -r '.[] | "  \(.directory) \(.browserVersion // "")"' "$dir/browsers.json"
echo "Check it with: nix build .#checks.x86_64-linux.browser-registry .#checks.x86_64-linux.browser-offline"
