# What the daily update does, decided from what update.yml fetched:
#   jq -f plan.jq <input.json>
# input: {base, packages: packages.nix's selected, releases: {<repo>: GitHub's releases, newest first; null if unread}, open, closed}

# MAJOR.MINOR.PATCH without leading zeros, as pins.jq reads ARTEX's pins, or with the fourth
# part of a hotfix, as ARTEX v0.7.3.1.
def release: test("^(0|[1-9][0-9]*)(\\.(0|[1-9][0-9]*)){2,3}$");
def parts: split(".") | map(tonumber);
# The version of a release's tag, v and the version; no output for any other tag.
def tagged: select(startswith("v") and (ltrimstr("v") | release)) | ltrimstr("v");
def unfollowable($releases):
  .attr as $attr
  | if has("error") then .error
    elif (.version | release | not) then "version \(.version) is not MAJOR.MINOR.PATCH, so no release can bump it"
    elif $releases[.repo] == null then "the releases of \(.repo) could not be read"
    else empty
    end
  | "\($attr): \(.)";

. as {$base, $releases, $open, $closed}
| [.packages[] | unfollowable($releases)] as $errors
| [
    .packages[]
    | select([unfollowable($releases)] == [])
    | . as {$attr, $version, $repo}
    | [$releases[$repo][] | select(.draft or .prerelease | not) | .tag_name] as $tags
    | {
        $attr,
        $version,
        $repo,
        newest: $tags[0],
        # The version ends up in Nix code, so only a vX.Y.Z tag gets that far.
        latest: ([$tags[] | tagged] | max_by(parts))
      }
  ] as $looked
| [$looked[] | select(.latest != null and (.latest | parts) > (.version | parts)) | {attr, version: .latest}] as $bumps
| (if $bumps == [] then null else "chore(deps): update \($bumps | map("\(.attr) to \(.version)") | join(", "))" end) as $title
| (
    if $bumps == [] then
      # The base already has every release, so an open pull request is stale;
      # but an unfollowable package may be the one it bumps.
      if $open and $errors == [] then "close" else "none" end
    elif $open then
      if $open.parent == $base and $open.subject == $title then "keep" else "update" end
    # The bot closes its own pull request on "close"; only another's close skips.
    elif $closed and ($closed.merged | not) and $closed.closedBy != "github-actions[bot]" and $closed.title == $title then
      "skip"
    else
      "update"
    end
  ) as $action
| {
    action: $action,
    title: $title,
    bumps: $bumps,
    artexTag: ([$bumps[] | select(.attr == "artex") | "v\(.version)"] | first),
    report: (
      [$looked[] | "\(.attr): \(.version) here, \(.latest // "no release") upstream"]
      + if $action == "keep" then ["Pull request #\($open.number) already holds this update on this base."] else [] end
    ),
    notices: (if $action == "skip" then ["A pull request for this update was closed without merging, so this run skips it."] else [] end),
    warnings: [
      $looked[]
      | (select(.newest != null and ([.newest | tagged] == []))
          | "The newest release of \(.repo) is tagged \(.newest), not vX.Y.Z, so this run looks past it."),
        (select(.latest == null) | "\(.repo) has no vX.Y.Z release, so this run cannot bump \(.attr).")
    ],
    errors: $errors
  }
