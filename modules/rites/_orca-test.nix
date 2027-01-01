# checks.orca-guest: Orca's server in the OpenRig guest (_openrig/orca.nix). It
# answers on its port, gives out a pairing link, has the forge login and rules, and
# its user and rig can't read each other's files.
{ self, pkgs }:
pkgs.testers.runNixOSTest {
  name = "orca-guest";
  nodes.client = { };
  nodes.machine = {
    imports = [
      (import ./_openrig/guest.nix {
        inherit self;
        claudeEnv = "/run/rig/claude.env";
      })
    ];
    virtualisation.memorySize = 4096;
    virtualisation.diskSize = 4096;
    documentation.doc.enable = false;
    services.imperium.openrigGuest = {
      identity = {
        account = "rig-test";
        forgeHost = "forge.test";
        forgeSshPort = 2222;
      };
      orca = {
        enable = true;
        pairingAddress = "192.168.1.2";
      };
    };
    # What openrig.nix's units leave behind from the VM's credentials.
    systemd.services.rig-claude-token = {
      wantedBy = [ "multi-user.target" ];
      after = [ "rig-secrets.service" ];
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
      };
      script = ''
        echo CLAUDE_CODE_OAUTH_TOKEN=test-token > /run/rig/claude.env
        printf %040d 0 > /run/rig/forgejo-token
        install -d -m 0700 -o rig -g users /home/rig/.ssh
        echo key > /home/rig/.ssh/forgejo_ed25519
        chmod 600 /run/rig/* /home/rig/.ssh/forgejo_ed25519
        chown rig:users /run/rig/* /home/rig/.ssh/forgejo_ed25519
      '';
    };
  };
  testScript = ''
    machine.start()
    client.start()
    machine.wait_for_unit("orca-server.service")
    machine.wait_for_open_port(6768, timeout=120)
    client.wait_until_succeeds("timeout 3 bash -c '</dev/tcp/machine/6768'", timeout=30)

    orca = "su - orca -c 'DO_NOT_TRACK=1 orca-ide {}'"
    machine.wait_until_succeeds(orca.format("status") + " | grep -q 'runtimeReachable: true'", timeout=60)
    machine.succeed(orca.format("pair --address 192.168.1.2") + " | grep -q 'orca://pair'")
    machine.fail("journalctl -u orca-server | grep -q 'orca://pair'")

    pid = machine.succeed("systemctl show orca-server -p MainPID --value").strip()
    env = machine.succeed(f"tr '\\0' '\\n' < /proc/{pid}/environ")
    assert "CLAUDE_CODE_OAUTH_TOKEN=test-token" in env and "DO_NOT_TRACK=1" in env, env
    machine.succeed("grep -q 0000 /home/orca/.local/share/forgejo-cli/keys.json")
    machine.succeed("su - orca -c 'grep -q \"never use `gh`\" ~/.claude/CLAUDE.md ~/.codex/AGENTS.md'")
    machine.fail("grep -q '## Seats' /home/orca/.claude/CLAUDE.md")
    machine.succeed("su - orca -c 'command -v claude codex git fj rig-pr-open'")
    machine.succeed("test -s /etc/orca-bots/coder.md -a -s /etc/orca-bots/reviewer.md")

    for path in ["/run/rig/claude.env", "/run/rig/forgejo-token", "/home/rig/.ssh/forgejo_ed25519"]:
        machine.fail(f"su - orca -c 'cat {path}'")
    machine.fail("su - rig -c 'ls /home/orca'")
    machine.fail("su - rig -c 'cat /run/orca/claude.env'")
    # Orca's hooks land in its own home, not in rig's.
    machine.fail("grep -rqi orca /home/rig/.claude /home/rig/.codex")

    machine.succeed("systemctl restart orca-server")
    machine.wait_for_open_port(6768, timeout=120)
  '';
}
