# Builds the web UI a second time and checks that both builds are the same,
# file for file.
{ pkgs, perSystem, ... }:
let
  inherit (perSystem.self.artex) webui;
  # An unused attribute gives a new derivation, so Nix builds the UI again.
  rebuilt = webui.overrideAttrs { reproducibilityCheck = true; };
in
pkgs.runCommand "artex-webui-reproducible" { } ''
  if ! diff -r --brief ${webui} ${rebuilt}; then
    echo "FAIL: two builds of the web UI differ"
    exit 1
  fi
  touch $out
''
