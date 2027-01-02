# Without network: what the daily update (.github/workflows/update.yml) does,
# given what it fetched, as .github/update/plan.jq decides it, and the packages
# it follows, as .github/update/packages.nix selects them.
{ pkgs, perSystem, ... }:
let
  planJq = ../../.github/update/plan.jq;
  select = packages: (import ../../.github/update/packages.nix packages).selected;

  release = tag: {
    tag_name = tag;
    draft = false;
    prerelease = false;
  };
  artex = version: {
    attr = "artex";
    inherit version;
    repo = "BaaRai/ARTEX";
  };
  input =
    {
      packages ? [ (artex "0.7.2") ],
      releases ? [ ],
      open ? null,
      closed ? null,
    }:
    {
      base = "b0";
      inherit packages open closed;
      releases."BaaRai/ARTEX" = releases;
    };
  title = version: "chore(deps): update artex to ${version}";
  update = version: {
    action = "update";
    title = title version;
    bumps = [
      {
        attr = "artex";
        inherit version;
      }
    ];
    artexTag = "v${version}";
  };
  nothing = {
    action = "none";
    title = null;
    bumps = [ ];
    artexTag = null;
  };

  # One package of each kind that the selection meets.
  kinds = select {
    artex = {
      version = "0.7.2";
      src = {
        tag = "v0.7.2";
        owner = "BaaRai";
        repo = "ARTEX";
        gitRepoUrl = "https://github.com/BaaRai/ARTEX.git";
      };
    };
    toolset = { };
    pinned = {
      version = "1.65.1";
      src = { };
      skipBulkUpdate = true;
    };
    formatter = {
      version = "1.5.0";
      src = { };
    };
    calendar = {
      version = "2026.01.15";
      src = {
        tag = "v2026.01.15";
        owner = "example";
        repo = "calendar";
        gitRepoUrl = "https://github.com/example/calendar.git";
      };
    };
    codeberg = {
      version = "1.2.0";
      src = {
        tag = "v1.2.0";
        owner = "example";
        repo = "codeberg";
        gitRepoUrl = "https://codeberg.org/example/codeberg.git";
      };
    };
    at-a-rev = {
      version = "1.0.0";
      src = {
        rev = "0123abc";
        owner = "example";
        repo = "at-a-rev";
      };
    };
    tarball = {
      version = "2.0.0";
      src.url = "https://example.org/tarball-2.0.0.tar.gz";
    };
    local = {
      version = "1.0.0";
      src = ./.;
    };
  };
  noGitHubSrc = "no GitHub src at tag v<version> to follow, and no passthru.skipBulkUpdate";

  # Each case: the input, and the output's fields it fixes.
  cases = [
    {
      name = "a newer release";
      input = input {
        releases = map release [
          "v0.8.0"
          "v0.7.2"
        ];
      };
      expect = update "0.8.0" // {
        report = [ "artex: 0.7.2 here, 0.8.0 upstream" ];
      };
    }
    {
      name = "drafts and pre-releases left out";
      input = input {
        releases = [
          (release "v0.9.0" // { draft = true; })
          (release "v0.8.1" // { prerelease = true; })
          (release "v0.8.0")
        ];
      };
      expect = update "0.8.0";
    }
    {
      name = "the highest version, not the newest release";
      input = input {
        releases = map release [
          "v0.7.9"
          "v0.8.0"
        ];
      };
      expect = update "0.8.0";
    }
    {
      name = "versions compare as numbers";
      input = input {
        packages = [ (artex "0.9.0") ];
        releases = map release [
          "v0.10.0"
          "v0.9.0"
        ];
      };
      expect = update "0.10.0";
    }
    {
      name = "a hotfix release, with a fourth part";
      input = input {
        packages = [ (artex "0.7.3") ];
        releases = map release [
          "v0.7.3.1"
          "v0.7.3"
        ];
      };
      expect = update "0.7.3.1" // {
        warnings = [ ];
        errors = [ ];
      };
    }
    {
      name = "the release after a hotfix";
      input = input {
        packages = [ (artex "0.7.3.1") ];
        releases = map release [
          "v0.7.4"
          "v0.7.3.1"
        ];
      };
      expect = update "0.7.4" // {
        errors = [ ];
      };
    }
    {
      name = "the base has the hotfix";
      input = input {
        packages = [ (artex "0.7.3.1") ];
        releases = map release [
          "v0.7.3.1"
          "v0.7.3"
        ];
      };
      expect = nothing // {
        errors = [ ];
      };
    }
    {
      name = "the base has the newest release";
      input = input { releases = map release [ "v0.7.2" ]; };
      expect = nothing // {
        report = [ "artex: 0.7.2 here, 0.7.2 upstream" ];
      };
    }
    {
      name = "no release: warned";
      input = input { };
      expect = nothing // {
        report = [ "artex: 0.7.2 here, no release upstream" ];
        warnings = [ "BaaRai/ARTEX has no vX.Y.Z release, so this run cannot bump artex." ];
      };
    }
    {
      name = "an older release only";
      input = input { releases = map release [ "v0.7.1" ]; };
      expect = nothing;
    }
    {
      name = "two packages, one pull request";
      input =
        input {
          packages = [
            (artex "0.7.2")
            {
              attr = "other";
              version = "1.0.0";
              repo = "example/other";
            }
          ];
        }
        // {
          releases = {
            "BaaRai/ARTEX" = map release [ "v0.8.0" ];
            "example/other" = map release [ "v1.1.0" ];
          };
        };
      expect = {
        action = "update";
        title = "chore(deps): update artex to 0.8.0, other to 1.1.0";
        artexTag = "v0.8.0";
      };
    }
    {
      name = "the open pull request holds this update on this base";
      input = input {
        releases = map release [ "v0.8.0" ];
        open = {
          number = 7;
          parent = "b0";
          subject = title "0.8.0";
        };
      };
      expect = {
        action = "keep";
        report = [
          "artex: 0.7.2 here, 0.8.0 upstream"
          "Pull request #7 already holds this update on this base."
        ];
      };
    }
    {
      name = "the base moved under the open pull request";
      input = input {
        releases = map release [ "v0.8.0" ];
        open = {
          number = 7;
          parent = "b1";
          subject = title "0.8.0";
        };
      };
      expect = update "0.8.0";
    }
    {
      name = "a newer release than the open pull request's";
      input = input {
        releases = map release [ "v0.8.1" ];
        open = {
          number = 7;
          parent = "b0";
          subject = title "0.8.0";
        };
      };
      expect = update "0.8.1";
    }
    {
      name = "the base has every release: the open pull request closes";
      input = input {
        releases = map release [ "v0.7.2" ];
        open = {
          number = 7;
          parent = "b0";
          subject = title "0.8.0";
        };
      };
      expect = nothing // {
        action = "close";
      };
    }
    {
      name = "closed without merging: skipped";
      input = input {
        releases = map release [ "v0.8.0" ];
        closed = {
          title = title "0.8.0";
          merged = false;
          closedBy = "maintainer";
        };
      };
      expect = {
        action = "skip";
        notices = [ "A pull request for this update was closed without merging, so this run skips it." ];
      };
    }
    {
      name = "closed by the bot itself, on close: the release, back again, goes ahead";
      input = input {
        releases = map release [ "v0.8.0" ];
        closed = {
          title = title "0.8.0";
          merged = false;
          closedBy = "github-actions[bot]";
        };
      };
      expect = update "0.8.0";
    }
    {
      name = "closed by someone the API does not name: skipped";
      input = input {
        releases = map release [ "v0.8.0" ];
        closed = {
          title = title "0.8.0";
          merged = false;
          closedBy = "";
        };
      };
      expect.action = "skip";
    }
    {
      name = "merged: nothing skipped";
      input = input {
        releases = map release [ "v0.8.0" ];
        closed = {
          title = title "0.8.0";
          merged = true;
          closedBy = "maintainer";
        };
      };
      expect = update "0.8.0";
    }
    {
      name = "closed for an older release: the newer one goes ahead";
      input = input {
        releases = map release [ "v0.8.0" ];
        closed = {
          title = title "0.7.9";
          merged = false;
          closedBy = "maintainer";
        };
      };
      expect = update "0.8.0";
    }
    {
      name = "a newest release with code in its tag: warned, and only vX.Y.Z bumps";
      input = input {
        releases = map release [
          "v9.9.9\${builtins.getEnv \"GITHUB_TOKEN\"}"
          "v0.8.0"
        ];
      };
      expect = update "0.8.0" // {
        warnings = [
          "The newest release of BaaRai/ARTEX is tagged v9.9.9\${builtins.getEnv \"GITHUB_TOKEN\"}, not vX.Y.Z, so this run looks past it."
        ];
      };
    }
    {
      name = "an unflagged pre-release does not hold back the release before it";
      input = input {
        packages = [ (artex "0.7.3") ];
        releases = map release [
          "v0.8.0-rc1"
          "v0.7.4"
        ];
      };
      expect = update "0.7.4" // {
        warnings = [
          "The newest release of BaaRai/ARTEX is tagged v0.8.0-rc1, not vX.Y.Z, so this run looks past it."
        ];
      };
    }
    {
      name = "tags with a suffix, two or five parts, no v or a leading zero are not releases";
      input = input {
        releases = map release [
          "v0.8.0-rc.1"
          "v0.07.9"
          "v0.8"
          "v0.8.0.1.1"
          "v1.02.3"
          "v0.8.0.01"
          "0.9.0"
          "v0.7.3"
        ];
      };
      expect = update "0.7.3";
    }
    {
      name = "a release the base has, tagged as expected: no warning";
      input = input { releases = map release [ "v0.7.2" ]; };
      expect = nothing // {
        warnings = [ ];
      };
    }
    {
      name = "unfollowable packages are listed, and the others still bump";
      input = input {
        packages = kinds;
        releases = map release [ "v0.8.0" ];
      };
      expect = update "0.8.0" // {
        errors = [
          "at-a-rev: ${noGitHubSrc}"
          "calendar: version 2026.01.15 is not MAJOR.MINOR.PATCH, so no release can bump it"
          "codeberg: ${noGitHubSrc}"
          "local: ${noGitHubSrc}"
          "tarball: ${noGitHubSrc}"
        ];
      };
    }
    {
      name = "releases that could not be read: unfollowable, and the others still bump";
      input =
        input {
          packages = [
            (artex "0.7.2")
            {
              attr = "other";
              version = "1.0.0";
              repo = "example/other";
            }
          ];
        }
        // {
          releases = {
            "BaaRai/ARTEX" = map release [ "v0.8.0" ];
            "example/other" = null;
          };
        };
      expect = update "0.8.0" // {
        report = [ "artex: 0.7.2 here, 0.8.0 upstream" ];
        errors = [ "other: the releases of example/other could not be read" ];
      };
    }
    {
      name = "releases that could not be read: the open pull request stays open";
      input =
        input {
          open = {
            number = 7;
            parent = "b0";
            subject = title "0.8.0";
          };
        }
        // {
          releases."BaaRai/ARTEX" = null;
        };
      expect = nothing // {
        errors = [ "artex: the releases of BaaRai/ARTEX could not be read" ];
      };
    }
    {
      name = "the flake's packages: each one followed, or marked to be skipped";
      input =
        let
          packages = select perSystem.self;
        in
        input { inherit packages; }
        // {
          # Read, with no release: any unfollowable package here is the selection's.
          releases = builtins.listToAttrs (
            map (package: {
              name = package.repo;
              value = [ ];
            }) (builtins.filter (package: package ? repo) packages)
          );
        };
      expect.errors = [ ];
    }
  ];
in
pkgs.runCommand "update-plan"
  {
    nativeBuildInputs = with pkgs; [ jq ];
    cases = builtins.toJSON cases;
    passAsFile = [ "cases" ];
  }
  ''
    jq -c '.[]' "$casesPath" >cases.jsonl
    while read -r case; do
      name=$(jq -r .name <<<"$case")
      jq .input <<<"$case" >input.json
      jq -f ${planJq} input.json >output.json
      if ! jq -e --argjson case "$case" '. as $output | $case.expect | to_entries | all(.value == $output[.key])' output.json >/dev/null; then
        echo "plan.jq, '$name': expected $(jq -c .expect <<<"$case"), got $(jq -c . output.json)" >&2
        exit 1
      fi
    done <cases.jsonl
    echo "plan.jq: $(wc -l <cases.jsonl) cases"
    touch $out
  ''
