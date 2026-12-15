{
  description = "Nix packages and NixOS modules for ARTEX, and an isolated twin of your hosts for it to attack";

  inputs = {
    # Unstable rather than nixos-26.05, which lags on Go, bbot, dalfox and
    # Playwright; see docs/plan.md.
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";
    blueprint = {
      url = "github:numtide/blueprint";
      inputs.nixpkgs.follows = "nixpkgs";
    };
  };

  outputs =
    inputs:
    inputs.blueprint {
      inherit inputs;
      prefix = "nix/";
      systems = [ "x86_64-linux" ];
    };
}
