# Plan

Two parts, built in this order:

1. ARTEX in Nix: packages, images and the `services.artex` NixOS module.
2. `twin`: an isolated copy of NixOS hosts for ARTEX to attack.

## Both parts

- Downstream and opinionated. Not aimed at nixpkgs or the NUR.
- Opinionated on the Nix side only. Changes to how ARTEX behaves go upstream as pull requests; a local patch is temporary and links to its upstream pull request.
- Follows upstream release tags only. A daily workflow runs nix-update and opens a pull request.
- Built on nixpkgs unstable, because nixos-26.05 lags on what ARTEX needs:

  | Package | nixos-26.05 | ARTEX needs |
  |---|---|---|
  | go | 1.26.10 | 1.26.11 |
  | bbot | 2.8.6 | 3.1.0 |
  | dalfox | 2.13.0 | 3.2.4 |
  | playwright-driver | 1.59.1 | 1.65.1 |

  Hosts can stay on a stable release, since ARTEX runs in images built from this flake's nixpkgs. Do not make this flake's `nixpkgs` input follow yours.
- x86_64-linux only.
- No public binary cache yet.

## Part 1: ARTEX in Nix

### Packages and images

- The panel (Go, with the Next.js UI embedded) and the helper binaries from `cmd/`.
- Panel, runner, worker and egress-proxy images, built with `dockerTools`. They carry the tools of the upstream Dockerfiles at nixpkgs versions, except for hard pins: Go, Playwright and Chromium.
- The worker image takes extra packages through `worker.extraPackages`.

### `services.artex`

- One NixOS host runs the stack in Docker with the upstream compose topology: the panel; the runner, the only container with the Docker socket; and the per-task worker and egress-proxy containers, on the `runner-net`, `capture-net` and `egress-net` networks.
- The module sets the Docker address pools.
- PostgreSQL runs locally by default.
- Secrets are file paths and never enter the Nix store.

### Optional components

- Shared browser.
- Chat bot and notifications.
- Egress guard in native nftables, in place of the upstream container (dnsmasq, ipset and `DOCKER-USER`).

### Done when

- A smoke test passes: the module boots and the panel answers.
- A runner sandbox test passes: a command runs in a worker through the runner API, and the egress proxy enforces its scope. No LLM takes part.

## Part 2: `twin`

An isolated copy of selected NixOS hosts, for ARTEX to attack instead of production.

### How it works

- Each member is one of your NixOS configurations, run as a microVM (microvm.nix) on one KVM host.
- Members keep their production addresses and names, inside isolated network segments.
- Each member's revision is an input. `twin up` rebuilds the twin from those revisions on demand.
- `twin up` recreates every member; only ARTEX data persists.
- A hook per member seeds its data. By default a member starts empty.

### Requirements

- Hosts defined as NixOS configurations in a flake.
- A Linux machine with KVM.

### Isolation

Members keep production names and addresses, so nothing in the twin may reach production. Four layers:

1. No network path from the twin to production. The twin host itself never reaches production either.
2. One way out: the ARTEX panel to its LLM API, through an allowlist proxy. The twin's DNS answers for the twin's zones and refuses everything else, and ARTEX resolves through it.
3. Fake secrets only. ACME is off, and the twin has its own CA.
4. ARTEX runs in its own VM.

The ARTEX UI is reachable only through an SSH tunnel.

### Done when

- A CI leak test passes: a fake production host outside the twin host receives nothing from the twin, ARP and DNS included.
- `twin up` runs the same probes and keeps ARTEX from starting if any of them fails.
