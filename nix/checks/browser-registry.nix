# Without a VM or network: playwright-browsers against its playwright-core
# copies, and registry.js, pins.jq, update.sh and the packages' wrappers.
{ pkgs, perSystem, ... }:
let
  inherit (pkgs) lib;
  inherit (perSystem.self) artex playwright-browsers;
  inherit (playwright-browsers) pins;

  packages = map (name: perSystem.self.${name}) (lib.attrNames pins);
  registryJs = ../packages/playwright-browsers/registry.js;
  browsersJson = ../packages/playwright-browsers/browsers.json;
  pinsJq = ../packages/playwright-browsers/pins.jq;

  bulkUpdated = lib.filter (package: !(package.skipBulkUpdate or false)) (
    [ playwright-browsers ] ++ packages
  );

  # Preloaded by a wrapper's node, it exits before the wrapped program runs.
  probe = pkgs.writeText "probe.js" ''
    console.log(process.env.PLAYWRIGHT_BROWSERS_PATH ?? "unset");
    process.exit(0);
  '';

  args =
    versions:
    lib.concatStrings (
      lib.mapAttrsToList (attr: version: "ARG ${pins.${attr}.arg}=${version}\n") versions
    );
  dockerfile = name: text: pkgs.writeText "${name}.Dockerfile" text;
  current = lib.mapAttrs (name: _: perSystem.self.${name}.version) pins;
  currentPins = pkgs.writeText "current-pins" (
    lib.concatStrings (lib.mapAttrsToList (attr: version: "${attr} ${version}\n") current)
  );
  currentRun = pkgs.writeText "current-run" (
    lib.concatStrings (
      lib.mapAttrsToList (attr: version: "ARTEX v0.7.3.1 pins ${attr} ${version}\n") current
    )
  );
  # ARTEX v0.7.1's pins, which bundle Chromium 155 and 156: below each floor.
  older = lib.mapAttrs (
    name: _:
    {
      playwright = "1.64.1";
      playwright-mcp = "0.0.83";
      playwright-cli = "0.1.22";
    }
    .${name} or "0.0.0"
  ) pins;
  below = name: dockerfile "below-${name}" (args (current // { ${name} = older.${name}; }));
  belowMessage =
    chromiumFloor: name:
    "ARTEX v0.7.1: ARG ${pins.${name}.arg}=${older.${name}} bundles Chromium older than ${chromiumFloor}; need ${pins.${name}.floor} or later";
  first = lib.head (lib.attrNames pins);
  malformed = [
    {
      name = "missing";
      text = args (removeAttrs current [ first ]);
      found = "";
    }
    {
      name = "conflicting";
      text = args current + args { ${first} = "0.0.0"; };
      found = "0.0.0', '${current.${first}}";
    }
    {
      name = "latest";
      text = args (current // { ${first} = "latest"; });
      found = "latest";
    }
    {
      name = "leading-zero";
      text = args (current // { ${first} = "1.065.1"; });
      found = "1.065.1";
    }
  ];

  fakeCore =
    name: builds:
    pkgs.runCommand "fake-playwright-core-${name}"
      {
        packageJson = builtins.toJSON { version = "0.0.0-${name}"; };
        coreBundle = ''
          const path = require("path");
          const builds = ${builtins.toJSON builds};
          const executable = (name) => ({
            ...builds[name],
            name,
            directory: path.join("/browsers", builds[name].directory),
            executablePath: () => path.join("/browsers", builds[name].directory, builds[name].executable),
            downloadURLs: builds[name].urls,
          });
          exports.registry = { registry: { findExecutable: executable } };
        '';
        passAsFile = [
          "packageJson"
          "coreBundle"
        ];
      }
      ''
        mkdir -p $out/lib
        cp $packageJsonPath $out/package.json
        cp $coreBundlePath $out/lib/coreBundle.js
      '';
  fakeBuilds = chromiumVersion: ffmpegUrls: {
    chromium = {
      revision = "1";
      browserVersion = chromiumVersion;
      directory = "chromium-1";
      executable = "chrome-linux64/chrome";
      urls = [ "https://a.example/chromium.zip" ];
    };
    chromium-headless-shell = {
      revision = "1";
      browserVersion = chromiumVersion;
      directory = "chromium_headless_shell-1";
      executable = "chrome-headless-shell-linux64/chrome-headless-shell";
      urls = [ "https://a.example/headless-shell.zip" ];
    };
    ffmpeg = {
      revision = "1";
      directory = "ffmpeg-1";
      executable = "ffmpeg-linux";
      urls = ffmpegUrls;
    };
  };
  mirrorsA = [
    "https://a.example/ffmpeg.zip"
    "https://b.example/ffmpeg.zip"
  ];
  mirrorsB = [
    "https://b.example/ffmpeg.zip"
    "https://c.example/ffmpeg.zip"
  ];
in
assert lib.assertMsg (bulkUpdated == [ ])
  "${toString (map lib.getName bulkUpdated)}: missing passthru.skipBulkUpdate, the marker the update workflow filters on to keep ARTEX's pins";
pkgs.runCommand "browser-registry"
  {
    nativeBuildInputs = with pkgs; [
      jq
      nodejs
      playwright-browsers.updateScript
    ];
    PLAYWRIGHT_BROWSERS_PATH = playwright-browsers;
  }
  ''
    cores=()
    for package in ${lib.escapeShellArgs packages}; do
      mapfile -t found < <(find "$package" -type d -path '*/node_modules/playwright-core' | sort)
      if (( ''${#found[@]} == 0 )); then
        echo "$package has no playwright-core" >&2
        exit 1
      fi
      cores+=("''${found[@]}")
    done
    node ${registryJs} check "''${cores[@]}"

    PLAYWRIGHT_HOST_PLATFORM_OVERRIDE=ubuntu-24.04 \
      PLAYWRIGHT_DOWNLOAD_HOST=https://mirror.example \
      PLAYWRIGHT_CHROMIUM_DOWNLOAD_HOST=https://mirror.example \
      npm_config_playwright_download_host=https://mirror.example \
      node ${registryJs} list "''${cores[@]}" >listed.json
    if ! jq -e --slurpfile listed listed.json 'map(del(.hash)) == $listed[0]' ${browsersJson} >/dev/null; then
      echo "registry.js list does not give back browsers.json:" >&2
      jq 'map(del(.hash))' ${browsersJson} | diff - listed.json >&2 || true
      exit 1
    fi

    for package in ${lib.escapeShellArgs packages}; do
      for wrapper in "$package"/bin/*; do
        default=$(env -u PLAYWRIGHT_BROWSERS_PATH NODE_OPTIONS="--require ${probe}" "$wrapper")
        if [[ $default != "${playwright-browsers}" ]]; then
          echo "$wrapper: PLAYWRIGHT_BROWSERS_PATH unset became '$default', not ${playwright-browsers}" >&2
          exit 1
        fi
        kept=$(PLAYWRIGHT_BROWSERS_PATH=/elsewhere NODE_OPTIONS="--require ${probe}" "$wrapper")
        if [[ $kept != /elsewhere ]]; then
          echo "$wrapper: PLAYWRIGHT_BROWSERS_PATH=/elsewhere became '$kept'" >&2
          exit 1
        fi
      done
    done

    widevine=$(find -L "$PLAYWRIGHT_BROWSERS_PATH" -iname '*widevine*')
    if [[ -n $widevine ]]; then
      echo "Widevine is not redistributable, and it is here: $widevine" >&2
      exit 1
    fi

    # As ARTEX's findChromium picks (server/sharedbrowser.go, v0.7.3.1).
    newest=$(printf '%s\n' "$PLAYWRIGHT_BROWSERS_PATH"/chromium-[0-9]*/chrome-linux64/chrome | sort -V | tail -n 1)
    if [[ $newest != "${playwright-browsers.chromiumExecutable}" ]]; then
      echo "chromiumExecutable is ${playwright-browsers.chromiumExecutable}, ARTEX would pick $newest" >&2
      exit 1
    fi
    test -x ${playwright-browsers.headlessShellExecutable}

    node ${registryJs} list ${fakeCore "a" (fakeBuilds "1.0" mirrorsA)} \
      ${fakeCore "b" (fakeBuilds "1.0" mirrorsB)} >merged.json
    merged=$(jq -c '.[] | select(.directory == "ffmpeg-1") | .urls' merged.json)
    if [[ $merged != '${builtins.toJSON (lib.unique (mirrorsA ++ mirrorsB))}' ]]; then
      echo "registry.js did not merge the mirrors of ffmpeg-1: $merged" >&2
      exit 1
    fi
    if node ${registryJs} list ${fakeCore "a" (fakeBuilds "1.0" mirrorsA)} \
      ${fakeCore "c" (fakeBuilds "2.0" mirrorsA)} 2>disagree.log; then
      echo "registry.js took two different builds for chromium-1" >&2
      exit 1
    fi
    grep -F 'copies disagree on chromium-1' disagree.log

    playwright-browsers-update --help
    for ref in main 1418228fc374b9df6bcb2fa1dded695571bf7ceb v0.7 v0.8.0-rc.1 v0.07.2 v0.7.3.01 v0.7.3.1.1 ""; do
      status=0
      playwright-browsers-update "$ref" 2>/dev/null || status=$?
      if (( status != 2 )); then
        echo "the update script took the ref '$ref' (exit $status)" >&2
        exit 1
      fi
    done
    # v0.7.3.1 passes the ref check and pins.jq, then fails: no checkout to update.
    status=0
    ARTEX_DOCKERFILE=${dockerfile "current" (args current)} \
      playwright-browsers-update v0.7.3.1 >update.log 2>&1 || status=$?
    if (( status == 0 || status == 2 )) || ! diff ${currentRun} <(grep '^ARTEX v0.7.3.1 pins ' update.log); then
      echo "the update script did not take v0.7.3.1's pins (exit $status):" >&2
      cat update.log >&2
      exit 1
    fi

    pins() {
      jq -r --arg ref v0.7.1 --rawfile dockerfile "$1" -f ${pinsJq} "$2"
    }
    refused() {
      if pins "$1" "$2" >/dev/null 2>refused.log; then
        echo "pins.jq took $1" >&2
        exit 1
      fi
      if [[ $(<refused.log) != "$3" ]]; then
        echo "pins.jq refused $1 with '$(<refused.log)', not '$3'" >&2
        exit 1
      fi
    }
    pinsJson=${playwright-browsers.pinsJson}

    pinsTest=${artex.src}/server/playwright_pins_test.go
    sed -nE 's/^\t"(PLAYWRIGHT[A-Z_]*_VERSION)": +"([^"]+)",$/\1 \2/p' "$pinsTest" | sort >upstream-floors
    grep -oE 'bundles Chromium older than [0-9.]+' "$pinsTest" | sed 's/.* /chromium /' >>upstream-floors
    jq -r '(.pins[] | "\(.arg) \(.floor)"), "chromium \(.chromiumFloor)"' "$pinsJson" | sort -f >floors
    if ! diff <(sort -f upstream-floors) floors; then
      echo "the floors in playwright-browsers are not those of ARTEX's server/playwright_pins_test.go" >&2
      exit 1
    fi

    for file in ${artex.src}/Dockerfile ${dockerfile "current" (args current)} \
      ${dockerfile "repeated" (args current + args current)}; do
      pins "$file" "$pinsJson" >pins.txt
      if ! diff ${currentPins} pins.txt; then
        echo "pins.jq did not take the current pins from $file" >&2
        exit 1
      fi
    done
    ${lib.concatMapStrings (name: ''
      refused ${below name} "$pinsJson" \
        ${lib.escapeShellArg (belowMessage playwright-browsers.chromiumFloor name)}
    '') (lib.attrNames pins)}
    jq '.chromiumFloor = "1.2.3.4"' "$pinsJson" >other-floor.json
    refused ${below first} other-floor.json ${lib.escapeShellArg (belowMessage "1.2.3.4" first)}
    ${lib.concatMapStrings (case: ''
      refused ${dockerfile case.name case.text} "$pinsJson" \
        ${lib.escapeShellArg "ARTEX v0.7.1: expected one exact ARG ${pins.${first}.arg} in the Dockerfile, found '${case.found}'"}
    '') malformed}

    touch $out
  ''
