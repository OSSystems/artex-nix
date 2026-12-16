# The version of every package, and the packages that the daily update bumps
# to their latest GitHub release, for update.yml:
#   nix eval --json .#packages.x86_64-linux --apply "$(<.github/update/packages.nix)"
packages:
let
  select =
    name:
    let
      package = packages.${name};
      inherit (package) src;
      version = package.version or null;
    in
    # The formatter is nixpkgs' nixfmt as is, so it has no marker.
    if !(package ? src) || package.skipBulkUpdate or false || name == "formatter" then
      [ ]
    # fetchFromGitLab, fetchFromGitea and fetchFromCodeberg have tag, owner and repo too.
    else if
      version != null
      && src.tag or null == "v${version}"
      && src ? owner
      && src ? repo
      && src.gitRepoUrl or null == "https://github.com/${src.owner}/${src.repo}.git"
    then
      [
        {
          attr = name;
          inherit version;
          repo = "${src.owner}/${src.repo}";
        }
      ]
    else
      [
        {
          attr = name;
          error = "no GitHub src at tag v<version> to follow, and no passthru.skipBulkUpdate";
        }
      ];
in
{
  versions = builtins.mapAttrs (_: package: package.version or null) packages;
  selected = builtins.concatMap select (builtins.attrNames packages);
}
