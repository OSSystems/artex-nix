# services.artex behind the egress guard, on a host whose own resolver is on loopback.
{
  pkgs,
  flake,
  perSystem,
  ...
}:
let
  inherit (pkgs) lib;

  site = {
    allowed = "203.0.113.10";
    other = "203.0.113.20";
  };

  # The guard sees only the panel's network, so what runs in the panel does not matter.
  panelStandIn = pkgs.dockerTools.streamLayeredImage {
    name = "artex-panel-stand-in";
    contents = with pkgs; [
      busybox
      curlMinimal
    ];
    config = {
      Entrypoint = [
        "sh"
        "-c"
        "trap 'exit 0' TERM; sleep infinity & wait"
      ];
      Env = [ "PATH=/bin" ];
    };
    passthru.skills = "${perSystem.self.artex.src}/skills";
  };
in
pkgs.testers.runNixOSTest {
  name = "artex-egress-guard";

  nodes.internet = {
    networking.interfaces.eth1.ipv4.addresses = map (address: {
      inherit address;
      prefixLength = 24;
    }) (lib.attrValues site);
    networking.firewall.allowedTCPPorts = [ 80 ];
    networking.firewall.allowedUDPPorts = [ 53 ];
    services.dnsmasq = {
      enable = true;
      resolveLocalQueries = false;
      settings = {
        no-resolv = true;
        local = "/test/";
        host-record = lib.mapAttrsToList (name: address: "${name}.test,${address}") site;
      };
    };
    services.nginx = {
      enable = true;
      virtualHosts.default = {
        default = true;
        locations."/".return = "200 'ok $server_addr'";
      };
    };
  };

  nodes.machine =
    { nodes, ... }:
    {
      imports = with flake.nixosModules; [
        artex
        egress-guard
      ];

      virtualisation = {
        memorySize = 2048;
        diskSize = 4096;
      };
      networking.interfaces.eth1.ipv4.addresses = [
        {
          address = "203.0.113.2";
          prefixLength = 24;
        }
      ];
      networking.dhcpcd.enable = false;

      # Docker asks a loopback resolver from the host's network, which the guard does not see.
      services.dnsmasq = {
        enable = true;
        settings = {
          no-resolv = true;
          listen-address = "127.0.0.1";
          bind-interfaces = true;
          server = [ nodes.internet.networking.primaryIPAddress ];
        };
      };

      services.artex = {
        enable = true;
        images.panel = panelStandIn;
        egressGuard = {
          enable = true;
          mode = "enforce";
          interface = "br-artex";
          baseDomains = [ "allowed.test" ];
          # dnsmasq counts the sites' addresses, in TEST-NET-3, as private.
          rebindDomains = [ "test" ];
          upstreamServers = [ nodes.internet.networking.primaryIPAddress ];
        };
      };
    };

  testScript = ''
    def check():
        machine.wait_for_unit("artex-panel.service")
        machine.wait_for_unit("artex-egress-guard.service")
        machine.wait_until_succeeds("docker exec artex true", timeout=60)
        # By its name, which only Docker's resolver has.
        machine.succeed("docker exec artex curl -sS --max-time 10 -o /dev/null http://artex-runner:8789/")
        out = machine.succeed("docker exec artex curl -sS --max-time 10 http://allowed.test/")
        assert out == "ok ${site.allowed}", out
        # 7: the name resolves, and the guard refuses the connection.
        status, out = machine.execute("docker exec artex curl -sS --max-time 10 http://other.test/ 2>&1")
        assert status == 7, f"exit {status}: {out}"


    internet.wait_for_unit("nginx.service")
    internet.wait_for_unit("dnsmasq.service")
    with subtest("the panel reaches the allowed names, and no other"):
        check()

    with subtest("after a reboot too"):
        machine.shutdown()
        machine.start()
        check()
  '';
}
