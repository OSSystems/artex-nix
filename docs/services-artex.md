# Running ARTEX with `services.artex`

The `services.artex` module runs ARTEX on one NixOS host, as upstream's `docker-compose.yml` does: the panel and the runner in Docker, and per task a worker and an egress proxy, which the runner starts. The images are built by this flake; nothing is pulled. PostgreSQL runs on the host, with your `services.postgresql.settings`: the checkpoint and WAL settings of upstream's compose file are not applied, as other databases may share it.

The host must be x86_64-linux, with at least 2 CPUs: the runner gives each worker two. With `networking.nftables.enable`, set `networking.nftables.flushRuleset = false`: a flush would delete the module's firewall rule and Docker's.

## Set it up

Add this flake as an input, here named `artex-nix`, and import the module:

```nix
{ inputs, ... }:
{
  imports = [ inputs.artex-nix.nixosModules.artex ];

  services.artex = {
    enable = true;
    # ANTHROPIC_API_KEY=... or OPENAI_API_KEY=..., one per line, without quotes.
    environmentFiles = [ "/run/secrets/artex.env" ];
  };
}
```

The first start loads the images into Docker. The panel image is 4.2 GiB, and Docker keeps about 10 GB for the four images, so the first start takes a few minutes.

The panel listens on `127.0.0.1:8787`. Reach it through an SSH tunnel, or set `bindAddress`. On its first start, the panel prints a token for its `/setup` page:

```sh
journalctl -u artex-panel | grep 'Setup token'
```

## Secrets

Secrets are files outside the Nix store; the module refuses store paths.

- `environmentFiles`: the panel's secret settings, such as the LLM keys and `ARTEX_SECRET_KEY`.
- `runnerTokenFile`: the token the panel and the runner share. Generated on the first start in `/var/lib/artex/secrets` when not set.
- `database.passwordFile`: the password of the local database role. Also generated when not set.
- `database.dsnFile`: the DSN of an external database, with `database.createLocally = false`.

`settings` and `runner.settings` are for settings that are not secret: they go into the Nix store. See upstream's `.env.example` for the names.

## Options

- `bindAddress`: where port 8787 is published, `127.0.0.1` by default. Docker publishes past the NixOS firewall. On an address that is not loopback, a task whose scope covers that address reaches the panel through its egress proxy: the module warns about it, and does not block it. Port 8788, the recording proxy, is on `127.0.0.1` only.
- `settings`: the panel's environment. The defaults are compose's, and `ARTEX_UPDATE_CHECK = "0"`, since updates come through this flake. A reverse proxy on this host reaches the panel from `172.31.250.1`, the gateway of the panel's network: that is the address for `ARTEX_TRUSTED_PROXIES`.
- `runner.settings`: the runner's environment, such as `ARTEX_TASK_DNS`, the egress proxies' resolvers, or `ARTEX_WORKER_MEMORY_MIB`. `ARTEX_LANDLOCK` is `enforce`, as in compose: the kernel confines each command of a worker to the directories that upstream's `LANDLOCK.md` lists, and the command runs with a warning where the kernel cannot. `required` refuses it there. A resolver may not be an address in the address pools, which are the task networks'. The proxies query it from their own network namespace, so a loopback address is a proxy's own; a resolver on another of this host's addresses must accept queries from `egress-net`, `172.31.252.0/24`, which the NixOS firewall does not by default.
- `egressGuard.*`, from the flake's `egress-guard` module: an allowlist for the panel's outbound traffic. With it on, the panel asks the guard's resolver for names, as with upstream's `docker-compose.egress.yml`, so the panel resolves no outside name while the guard is stopped. Set `egressGuard.interface` to `network.bridgeName`.
- `worker.extraPackages`: programs to add to the worker image, in `/usr/bin`. `/usr/local/bin` comes first: its `nmap` is upstream's `artex-nmap`. A task reaches the network only through its egress proxy, which `http_proxy`, `https_proxy` and `all_proxy` name, so a program added must use them.
- `network.bridgeName`: the bridge of the panel's network, `172.31.250.0/24`. `br-artex` by default.
- `dockerAddressPools`: Docker's address pools, IPv4, `172.24.0.0/14` in /24s by default. The runner creates one network per task, more than Docker's own pools hold. Every Docker network on the host without a subnet of its own takes from them, so the pools must not overlap the stack's networks or docker0's. Keep them clear of this host's own networks too: on a bridge of this host named `br-…`, addresses in the pools lose new connections to the host, as the task networks do.
- `images.*`: the four images, each a `dockerTools.streamLayeredImage`, to replace one with your own build. Its tag may stay the same: the image is loaded again whenever the build changes. The panel image's `passthru.skills` are the skills that `artex-setup` keeps in `skills`.

## What tasks reach on this host

Nothing, from their own networks. The runner makes each one an isolated bridge, on which this host has no address, which needs Docker 28 or later. As a second barrier, `artex-tasks-firewall` drops new connections to this host that come in on Docker's bridges, `br-*`, from Docker's address pools, before the NixOS firewall sees them. It also drops them from the task networks that earlier pools gave, which stay until their task is deleted. It reads those from Docker, as the networks that the runner labels as a task's, when it starts and before each start of the runner, which follows Docker's at boot, at a switch and at a restart of Docker. A switch that changes the pools, or Docker's package, reloads it while Docker is stopped: it then keeps the networks it had. Its stop first stops the containers that the runner labels as a task's, then removes the table, even when Docker does not answer. Only the task networks take addresses from the pools: the stack's networks have fixed subnets outside them, from `artex_default`, `172.31.250.0/24`, to `capture-net`, `172.31.253.0/24`, and docker0 keeps `172.17.0.1/16`. Another Docker network on this host whose containers must reach it needs a subnet of its own.

The NixOS firewall's reverse-path filter would drop what a worker and its egress proxy send each other, since this host has no route to an isolated bridge. The module exempts Docker's address pools on `br-*` from it. The task networks of earlier pools are not exempt: on a host where that filter is strict, or that has no default route, delete those tasks after a change of the pools.

The rule of `artex-tasks-firewall` covers IPv4 only, so the module keeps the task networks on IPv4: it refuses address pools that are not IPv4, and a `default-network-opts` that turns IPv6 on for new bridge networks. Docker's `ipv6` setting is accepted, as it gives IPv6 to docker0 alone.

Through its egress proxy, a task reaches what its scope covers, as upstream's `SANDBOX.md` says: the proxy refuses the bridges' gateways, but this host's other addresses, LAN or public, are reachable when a scope covers them.

## What runs

- `artex-setup`: creates the state directories, the secrets, the Docker networks and the database role, binds `data/tasks` and `data/egress-audit` for the runner, updates the skills, and loads the images. It stops at a link where a state directory goes, rather than act on the link's target. It sets the role's password, so its start starts PostgreSQL, as `nixos-rebuild switch` does anyway.
- `artex-tasks-firewall`: the nftables table `artex-tasks`, which keeps the task networks off this host. The runner needs it.
- `artex-images`: loads each image that Docker lacks or that changed, and removes the earlier builds that no container uses. Tags this module did not make, such as compose's `:local`, are left alone. It runs within `artex-setup` and after each `docker-prune`: a prune with `--all` removes the worker and egress-proxy images while no task runs, and the runner never pulls. After a prune by hand, run `systemctl start artex-images`.
- `artex-runner` and `artex-panel`: the containers `artex-runner` and `artex`.
- `artex-postgresql`: the socket that the panel reaches PostgreSQL through. A connection to it never starts PostgreSQL: while PostgreSQL is stopped, for a backup or a restore say, the proxy closes each connection, and the first one after PostgreSQL's start goes through.

State is in `/var/lib/artex`: `data`, `keys`, `skills`, `skills-upstream`, `images` (what `artex-images` loaded last), `runner` and `secrets`. The panel has `data` read-write, but for `data/egress-audit`, which it only reads. The runner has `data/tasks` and `data/egress-audit` through `runner/tasks` and `runner/egress-audit`, binds that `artex-setup` makes at each start, which the panel cannot reach. A bind keeps its directory: should `data/tasks` be renamed, the runner keeps the directory under its new name until `artex-setup`'s next start, which binds the one then at `data/tasks`. Should a link be there instead, `artex-setup` stops: remove the link, and put back the directory it replaced before the next start.

The panel reads its skills from `skills`. At each start, a skill there follows the panel image's until you edit or delete it; `skills-upstream` keeps the version each one came from.

- An edited skill is kept, and `artex-setup`'s journal says when the image's changes.
- A deleted skill stays deleted.
- A skill that the image drops is removed, unless you edited it.
- Skills of your own are left alone.

The runner mounts the same directory read-only in each worker, so an edit also changes what tasks run.

## Upgrading from ARTEX before v0.7.3

The runner refuses the task networks that earlier versions made, while their containers are there. So at its start, `artex-runner` removes each of those networks and its task's containers, which ends the commands that still run in them. The task's next command makes new ones. The workspaces in `data/tasks` stay.

The panel migrates the database at its first start, and an earlier version does not start on a migrated one. Back up the database and `/var/lib/artex/keys` first.

## Turning it off

With `enable = false`, or with the module gone, a switch stops its units, as a shutdown does. The stop of `artex-tasks-firewall` stops the tasks' workers and egress proxies before it removes the table. A stop or a restart of it by hand does the same, and the runner then starts a task's worker again at the task's next command. The database and `/var/lib/artex` stay, and the runner's binds until a reboot.

## Versions

The images carry the tools of upstream's Dockerfiles at the versions in this flake's nixpkgs, so some differ from upstream's pins. Python is 3.14 here, in the panel and the worker; upstream's panel has 3.12, and its worker Debian's 3.11. The panel's nuclei templates are 10.5.4 here and 10.5.1 upstream; they follow nixpkgs, not ARTEX releases.
