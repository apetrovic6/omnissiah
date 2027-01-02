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
        repos.demo = "file:///srv/demo.git";
        bots.Coder = {
          agent = "claude";
          soul = ./_openrig/orca-bots/coder.md;
          tools.kaneo = "https://kaneo.test/api/mcp";
        };
        workers = ./_openrig/orca-bots/workers.md;
        bots.Later = {
          agent = "codex";
          soul = ./_openrig/orca-bots/reviewer.md;
        };
      };
    };
    # The project to clone.
    systemd.services.demo-repo = {
      wantedBy = [ "multi-user.target" ];
      before = [ "orca-apply.service" ];
      path = [ pkgs.git ];
      serviceConfig.Type = "oneshot";
      script = ''
        git init -q -b master /srv/demo
        git -C /srv/demo -c user.name=t -c user.email=t@t commit -q --allow-empty -m one
        git clone -q --bare /srv/demo /srv/demo.git
        chown -R orca:users /srv
      '';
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
    sealed = "journalctl -u orca-server | grep -c 'selected --password-store=gnome-libsecret'"
    machine.fail("journalctl -u orca-server | grep -q 'stored unencrypted'")
    assert machine.succeed(sealed).strip() == "1"

    pid = machine.succeed("systemctl show orca-server -p MainPID --value").strip()
    env = machine.succeed(f"tr '\\0' '\\n' < /proc/{pid}/environ")
    assert "CLAUDE_CODE_OAUTH_TOKEN=test-token" in env and "DO_NOT_TRACK=1" in env, env
    machine.succeed("grep -q 0000 /home/orca/.local/share/forgejo-cli/keys.json")
    machine.succeed("su - orca -c 'grep -q \"never use `gh`\" ~/.claude/CLAUDE.md ~/.codex/AGENTS.md'")
    machine.fail("grep -q '## Seats' /home/orca/.claude/CLAUDE.md")
    machine.succeed("su - orca -c 'command -v claude codex omp agy git fj rig-pr-open'")
    machine.succeed("su - orca -c 'test -w ~/.omp/agent/config.yml'")

    # The declared project is cloned and added; a bot nobody created is only reported.
    def applied(result, state):
        for name, value in [("ActiveState", state), ("Result", result)]:
            machine.wait_until_succeeds(f"systemctl show orca-apply -p {name} --value | grep -qx {value}", timeout=60)
    machine.wait_until_succeeds("journalctl -u orca-apply | grep -q 'MISSING: create the bot Later'", timeout=300)
    applied("success", "inactive")
    machine.succeed(orca.format("repo list") + " | grep -q /home/orca/demo")

    # A bot's folder appears, as when the app creates it: its text is replaced and the
    # old one kept. Orca doesn't know this one, so setting its agent must fail loudly.
    machine.succeed(
        "su - orca -c 'cd ~/.orca/bots && mkdir .new && echo {\\\"name\\\":\\\"Coder\\\"} > .new/bot.json"
        " && echo old > .new/SOUL.md && mv .new codcoder'"
    )
    machine.wait_until_succeeds("grep -q 'You turn one ticket' /home/orca/.orca/bots/codcoder/SOUL.md", timeout=120)
    machine.succeed("grep -q alibaba-token-plan/qwen4-max /home/orca/.orca/bots/codcoder/SOUL.md")
    machine.succeed("grep -qx old /home/orca/.orca/bots/codcoder/SOUL.md.before")
    machine.wait_until_succeeds("journalctl -u orca-apply | grep -q \"FAILED: set Coder's agent\"", timeout=120)
    applied("exit-code", "failed")
    # Nothing changed, so nothing is replaced and the old text stays.
    machine.fail("systemctl restart orca-apply")
    machine.succeed("grep -qx old /home/orca/.orca/bots/codcoder/SOUL.md.before")
    machine.fail("journalctl -u orca-apply | grep -q 'command not found'")
    assert machine.succeed("journalctl -u orca-apply | grep -c 'added project demo'").strip() == "1"

    for path in ["/run/rig/claude.env", "/run/rig/forgejo-token", "/home/rig/.ssh/forgejo_ed25519"]:
        machine.fail(f"su - orca -c 'cat {path}'")
    machine.fail("su - rig -c 'ls /home/orca'")
    machine.fail("su - rig -c 'cat /run/orca/claude.env'")
    # Orca's hooks land in its own home, not in rig's.
    machine.fail("grep -rqi orca /home/rig/.claude /home/rig/.codex")

    machine.succeed("systemctl restart orca-server")
    machine.wait_for_open_port(6768, timeout=120)
    # The keyring opens again with the same key.
    machine.wait_until_succeeds(sealed + " | grep -qx 2", timeout=60)
    machine.fail("journalctl -u orca-server | grep -q 'stored unencrypted'")
  '';
}
