# artex-nix

Nix packages and NixOS modules for [ARTEX](https://github.com/BaaRai/ARTEX), the self-hosted pentest platform driven by an LLM, and `twin`: an isolated copy of your NixOS hosts for ARTEX to attack instead of production.

Work in progress: the packages, the images and `services.artex` work, and `twin` does not exist yet. [docs/plan.md](docs/plan.md) lists what is coming and in what order.

## Scope

- **Packages and images.** The ARTEX panel, its helper binaries, and the panel, runner, worker and egress-proxy images, built from upstream release tags.
- **`services.artex`.** A NixOS host that runs the stack in Docker, isolated the way the upstream compose files isolate it.
- **`twin`.** Your NixOS hosts as microVMs on one KVM host, cut off from production.

To run ARTEX with `services.artex`, see [docs/services-artex.md](docs/services-artex.md).

## Upstream

This repository packages ARTEX and follows its release tags. Changes to how ARTEX behaves go upstream as pull requests. A patch carried here is temporary and links to its upstream pull request.

## Requirements

- x86_64-linux.
- For `twin`, your hosts as NixOS configurations in a flake, and a Linux machine with KVM.

## Credits

The ARTEX package in `nix/packages/artex/` is adapted from the one in [mio-aotearoa/nurpkgs](https://github.com/mio-aotearoa/nurpkgs) (MIT).

## License

The Nix code here is MIT; see [LICENSE](LICENSE). ARTEX itself is AGPL-3.0, and so are the packages and images built from it.
