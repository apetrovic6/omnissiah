# The agent vault daemons (obsidian-vaults) against a CouchDB configured like the
# cluster's chart, with E2EE, path obfuscation and an ID key on, as on the
# devices. A second livesync-cli in the VM plays the devices, set up from Setup
# URIs made by PR 1's own generator (livesync-setup-uri's patched
# generate_setup_uri.ts, on the Commonlib it resolves, 0.2.0), so the daemons
# are compared with what the real devices got, not with themselves.
#
#   projects   docs/manual.md's first device: the admin login rebuilds the remote
#              from the device's notes, then the Job re-applies _security.
#              Later the device rebuilds again under the running daemon, and
#              the runbook (Job, livesync-refetch) is followed.
#   work       A plain vault member runs `fetch` against the Job's empty
#              database (PR 1's open question: does that initialise the remote
#              without the admin? It does), then syncs notes through it. Later
#              its database is emptied under the running daemon.
{
  self,
  pkgs,
  lib,
}:
let
  base = "http://127.0.0.1:5984";
  adminPass = "0123456789abcdef0123456789abcdef";
  secret = name: builtins.hashString "sha256" "obsidian-vaults-test-${name}";
  vaults = lib.genAttrs [ "projects" "work" ] (name: {
    agent = if name == "projects" then "agent-p" else "agent-w";
    password = builtins.substring 0 32 (secret "${name}-password");
    passphrase = secret "${name}-passphrase";
    idKey = "sls-id-v1:${secret "${name}-id"}";
  });
  secrets = lib.concatMap (v: [
    v.password
    v.passphrase
    (lib.removePrefix "sls-id-v1:" v.idKey)
  ]) (builtins.attrValues vaults);
  secretFile = name: file: "/etc/obsidian-test/${name}/${file}";

  # The compatibility values a milestone compares between nodes (its
  # tweak_values), plus the ones the setup URIs set.
  compatKeys = [
    "chunkSplitterVersion"
    "E2EEAlgorithm"
    "hashAlg"
    "customChunkSize"
    "encrypt"
    "usePathObfuscation"
    "handleFilenameCaseSensitive"
    "enableCompression"
    "useEden"
    "maxChunksInEden"
    "maxTotalLengthInEden"
    "maxAgeInEden"
    "minimumChunkSize"
    "longLineThreshold"
    "doNotUseFixedRevisionForChunks"
    "useDynamicIterationCount"
    "idDerivationVersion"
    "pathNormalizationVersion"
    "sendChunksBulkMaxSize"
    "syncMaxSizeInMB"
    "concurrencyOfReadChunksOnline"
    "minimumIntervalOfReadChunksOnline"
  ];

  # PR 1's generator, run by Node instead of Deno: the same .ts file, with its
  # `npm:` imports pointed at a locked install of the same Commonlib.
  generator = self.legacyPackages.${pkgs.stdenv.hostPlatform.system}.livesync-setup-uri-generator;
  generatorDeps = pkgs.buildNpmPackage {
    pname = "livesync-setup-uri-generator-deps";
    version = "0.2.0";
    src = ./_generator;
    npmDepsHash = "sha256-mqphj3yIEEAi5Ek65drhcrIEUCWU/mAk/xl7s/VWnb8=";
    npmFlags = [ "--ignore-scripts" ];
    dontNpmBuild = true;
    installPhase = ''
      runHook preInstall
      mkdir $out
      cp -r node_modules $out/
      runHook postInstall
    '';
  };
  deviceGenerator = pkgs.runCommand "livesync-device-setup-uri" { } ''
    mkdir -p $out/setup
    cp ${generator}/setup/generate_setup_uri.ts $out/setup/
    sed 's|npm:@vrtmrz/livesync-commonlib@0.2.0|@vrtmrz/livesync-commonlib|' \
      ${generator}/setup/livesync-commonlib.ts > $out/setup/livesync-commonlib.ts
    if grep -q 'npm:' $out/setup/livesync-commonlib.ts; then
      echo "the generator no longer imports Commonlib 0.2.0: update _generator/package.json" >&2
      exit 1
    fi
    grep -q 'syncMaxSizeInMB: 20' $out/setup/generate_setup_uri.ts
    ln -s ${generatorDeps}/node_modules $out/node_modules
    echo '{"type":"module"}' > $out/package.json
    cat > $out/run.mjs <<'EOF'
    import { generateSetupURI } from "./setup/generate_setup_uri.ts";
    const g = await generateSetupURI({ ...process.env, uri_mode: "persistent" });
    process.stdout.write(`''${g.setupPassphrase}\n''${g.setupURI}\n`);
    EOF
  '';

  # What the cluster's couchdb-bootstrap Job does, per vault: the database, the
  # user and _security (members = the vault user). Rerunning it is "sync the
  # app".
  bootstrap = pkgs.writeShellScript "bootstrap" (
    ''
      set -eu
      admin=admin:${adminPass}
    ''
    + lib.concatStrings (
      lib.mapAttrsToList (name: vault: ''
        curl -s -o /dev/null -u "$admin" -X PUT ${base}/vault-${name}
        rev=$(curl -s -u "$admin" ${base}/_users/org.couchdb.user:livesync-${name} | sed -n 's/.*"_rev":"\([^"]*\)".*/\1/p')
        curl -sf -o /dev/null -u "$admin" -X PUT -H 'Content-Type: application/json' \
          ${base}/_users/org.couchdb.user:livesync-${name} \
          -d "{\"name\":\"livesync-${name}\",\"password\":\"${vault.password}\",\"roles\":[],\"type\":\"user\"''${rev:+,\"_rev\":\"$rev\"}}"
        curl -sf -o /dev/null -u "$admin" -X PUT -H 'Content-Type: application/json' ${base}/vault-${name}/_security \
          -d '{"admins":{"names":[],"roles":[]},"members":{"names":["livesync-${name}"],"roles":[]}}'
      '') vaults
    )
  );

  # A device, `device <vault> <user> <password-file>`: a Setup URI from PR 1's
  # generator, applied with `livesync-cli setup`.
  device = pkgs.writeShellScript "device" ''
    set -eu
    v=$1
    d=/root/dev-$v
    mkdir -p $d /root/dev-$v-vault
    generated=$(LIVESYNC_HOST=${base} LIVESYNC_USER=$2 LIVESYNC_PASS=$(cat $3) LIVESYNC_DB=vault-$v \
      LIVESYNC_PASSPHRASE=$(cat /etc/obsidian-test/$v/passphrase) \
      id_recovery_code=$(cat /etc/obsidian-test/$v/id-key) \
      ${lib.getExe pkgs.nodejs_22} ${deviceGenerator}/run.mjs)
    { read -r passphrase; read -r uri; } <<< "$generated"
    printf '%s\n' "$passphrase" | livesync-cli $d --settings $d/settings.json setup "$uri" > /dev/null
  '';
in
pkgs.testers.runNixOSTest {
  name = "obsidian-vaults";
  nodes.machine = {
    imports = [ self.nixosModules.obsidian-vaults ];
    virtualisation.memorySize = 3072;
    virtualisation.diskSize = 4096;

    services.couchdb = {
      enable = true;
      package = pkgs.couchdb3;
      adminUser = "admin";
      inherit adminPass;
      # The chart's couchdbConfig (apps/cogitator/obsidian).
      extraConfig = {
        couchdb = {
          single_node = true;
          max_document_size = 50000000;
        };
        chttpd = {
          require_valid_user = true;
          max_http_request_size = 268435456;
          enable_cors = true;
        };
        chttpd_auth.require_valid_user = true;
        httpd = {
          "WWW-Authenticate" = ''Basic realm="couchdb"'';
          enable_cors = true;
        };
      };
    };

    users.users = {
      agent-p.isNormalUser = true;
      agent-w.isNormalUser = true;
      stranger.isNormalUser = true;
    };

    environment.etc = lib.mkMerge (
      lib.mapAttrsToList (name: vault: {
        "obsidian-test/${name}/password".text = vault.password;
        "obsidian-test/${name}/passphrase".text = vault.passphrase;
        "obsidian-test/${name}/id-key".text = vault.idKey;
      }) vaults
      ++ [ { "obsidian-test/admin-password".text = adminPass; } ]
    );
    environment.systemPackages = [
      pkgs.acl
      pkgs.curl
      pkgs.jq
    ];

    services.imperium.obsidianVaults = {
      couchdbUrl = base;
      interval = 5;
      # The size-limit skips are logged only at this level, and the journal
      # must stay free of secrets at it too.
      extraArgs = [ "--verbose" ];
      vaults = lib.mapAttrs (name: vault: {
        enable = true;
        members = [ vault.agent ];
        passwordFile = secretFile name "password";
        passphraseFile = secretFile name "passphrase";
        idKeyFile = secretFile name "id-key";
      }) vaults;
    };
  };

  testScript = ''
    import json
    import shlex
    import time

    B = "${base}"
    ADMIN = "admin:${adminPass}"
    V = "/srv/obsidian/vaults"
    H = "/srv/obsidian/history"
    PW = {"projects": "${vaults.projects.password}", "work": "${vaults.work.password}"}
    COMPAT = ${builtins.toJSON (builtins.toJSON compatKeys)}
    BIG = 22020096  # 21 MiB, over the 20 MB limit

    def code(args):
        return machine.succeed(f"curl -s -o /dev/null -w '%{{http_code}}' {args}").strip()

    def dev(vault, args):
        return machine.succeed(f"cd /root && livesync-cli /root/dev-{vault} --settings /root/dev-{vault}/settings.json {args} 2>&1")

    def as_user(user, cmd):
        return f"su -s /bin/sh {user} -c {shlex.quote(cmd)}"

    def wait_file(path, content, timeout=180):
        machine.wait_until_succeeds(f"test \"$(cat {path})\" = '{content}'", timeout=timeout)

    def device_has(vault, path, content, timeout=180):
        machine.wait_until_succeeds(
            f"cd /root && livesync-cli /root/dev-{vault} --settings /root/dev-{vault}/settings.json sync >/dev/null 2>&1"
            f" && test \"$(livesync-cli /root/dev-{vault} --settings /root/dev-{vault}/settings.json cat {path} 2>/dev/null)\" = '{content}'",
            timeout=timeout,
        )

    def device_lacks(vault, path):
        dev(vault, "sync")
        assert f"{path}\t" not in dev(vault, "ls"), f"{path} reached the {vault} device"

    def compat(path):
        return machine.succeed(f"jq -cS --argjson k '{COMPAT}' 'with_entries(select(.key as $x | $k | index($x)))' {path}").strip()

    def watchdog_ok(vault):
        machine.succeed(f"systemctl start livesync-watchdog-{vault}.service")

    def watchdog_fails(vault, message):
        machine.fail(f"systemctl start livesync-watchdog-{vault}.service")
        machine.succeed(f"journalctl -u livesync-watchdog-{vault} -n 20 -o cat | grep -q '{message}'")

    def milestone(vault):
        return json.loads(machine.succeed(f"curl -sf -u {ADMIN} {B}/vault-{vault}/_local/obsydian_livesync_milestone"))

    def this_run(vault, pattern):
        invocation = machine.succeed(f"systemctl show -p InvocationID --value livesync-{vault}").strip()
        return f"journalctl -u livesync-{vault} _SYSTEMD_INVOCATION_ID={invocation} -o cat | grep -c '{pattern}'"

    def running(vault):
        invocation = machine.succeed(f"systemctl show -p InvocationID --value livesync-{vault}").strip()
        machine.wait_until_succeeds(f"journalctl -u livesync-{vault} _SYSTEMD_INVOCATION_ID={invocation} -o cat | grep -q 'Polling mode'")

    machine.wait_for_unit("couchdb.service")
    machine.wait_until_succeeds(f"curl -sf -u {ADMIN} {B}/_up")
    machine.succeed("${bootstrap}")

    with subtest("the daemon never initialises a remote, retries every minute, and a deploy doesn't wait"):
        for v in ("projects", "work"):
            # The start job returns at once (Type=exec), whatever the guard says.
            machine.succeed(f"systemctl restart livesync-{v}.service")
            machine.wait_until_succeeds(f"journalctl -u livesync-{v} | grep -q 'remote not initialised'")
        machine.wait_until_succeeds("test $(journalctl -u livesync-projects -o cat | grep -c 'remote not initialised') -ge 2", timeout=150)
        for v in ("projects", "work"):
            machine.succeed(f"systemctl stop livesync-{v}.service")
            assert code(f"-u {ADMIN} {B}/vault-{v}/_local/obsydian_livesync_milestone") == "404"
            assert machine.succeed(f"ls -A {V}/{v}").strip() == "", "the folder must stay empty"
            machine.succeed(f"test \"$(stat -c %a /var/lib/livesync/{v})\" = 700")
            machine.succeed(f"test \"$(stat -c %a /var/lib/livesync/{v}/settings.json)\" = 600")

    with subtest("the daemon's settings equal a device's from PR 1's generator"):
        for v, user, pw in (("projects", "admin", "/etc/obsidian-test/admin-password"),
                            ("work", "livesync-work", "/etc/obsidian-test/work/password")):
            machine.succeed(f"${device} {v} {user} {pw}")
            d, s = compat(f"/root/dev-{v}/settings.json"), compat(f"/var/lib/livesync/{v}/settings.json")
            print(v, s)
            assert d == s, f"{v}: device {d} != daemon {s}"
            assert json.loads(s)["syncMaxSizeInMB"] == 20
            # The devices here push 21 MB files, to test the daemon's own limit.
            machine.succeed(f"jq '.syncMaxSizeInMB = 50' /root/dev-{v}/settings.json > /root/s.new && mv /root/s.new /root/dev-{v}/settings.json")

    with subtest("projects: first device rebuilds the remote with the admin login"):
        machine.succeed("mkdir -p /root/dev-projects-vault/sub")
        machine.succeed("printf 'hello from the device' > /root/dev-projects-vault/note.md")
        machine.succeed("printf deep > /root/dev-projects-vault/sub/deep.md")
        machine.succeed(f"head -c {BIG} /dev/urandom > /root/dev-projects-vault/big.bin")
        print(dev("projects", "--vault /root/dev-projects-vault rebuild --force --write-settings"))
        assert code(f"-u livesync-projects:{PW['projects']} {B}/vault-projects") in ("401", "403")
        machine.succeed("${bootstrap}")
        assert code(f"-u livesync-projects:{PW['projects']} {B}/vault-projects") == "200"
        assert "big.bin" in dev("projects", "ls"), "the device (50 MB limit) has the 21 MB file"
        print("milestone after rebuild:", {k: milestone("projects")[k] for k in ("locked", "accepted_nodes")})

    with subtest("projects: the daemon fetches, decrypted, without the 21 MB file"):
        machine.succeed("systemctl start livesync-projects.service")
        wait_file(f"{V}/projects/note.md", "hello from the device")
        wait_file(f"{V}/projects/sub/deep.md", "deep")
        running("projects")
        machine.succeed(f"test ! -e {V}/projects/big.bin")
        machine.succeed("journalctl -u livesync-projects -o cat | grep 'big.bin' | grep -q 'skipped due to file size'")
        m = milestone("projects")
        machine.succeed(f"test \"$(cat /var/lib/livesync/projects/milestone-created)\" = {m['created']}")
        print("milestone after the daemon's fetch:", m["locked"], m["accepted_nodes"], sorted(m["tweak_values"]))
        same = {json.dumps({k: x for k, x in t.items() if k not in ("tweakModified", "syncMaxSizeInMB")}, sort_keys=True) for t in m["tweak_values"].values()}
        assert len(same) == 1, m["tweak_values"]
        watchdog_ok("projects")

    with subtest("work: a vault member's fetch initialises the Job's empty database"):
        out = dev("work", "--vault /root/dev-work-vault fetch --force --write-settings")
        print(out)
        assert code(f"-u {ADMIN} {B}/vault-work/_local/obsydian_livesync_milestone") == "200", "fetch did not initialise the remote"
        machine.succeed("printf 'work note' > /root/dev-work-vault/w.md")
        dev("work", "mirror /root/dev-work-vault")
        dev("work", "sync")
        machine.succeed("systemctl start livesync-work.service")
        wait_file(f"{V}/work/w.md", "work note")
        running("work")
        watchdog_ok("work")

    with subtest("the remote holds only ciphertext and obfuscated paths"):
        docs = machine.succeed(f"curl -sf -u {ADMIN} '{B}/vault-work/_all_docs?include_docs=true'")
        assert "work note" not in docs and "w.md" not in docs, "plaintext on the remote"
        ids = [r["id"] for r in json.loads(docs)["rows"]]
        assert any(i.startswith("f:") for i in ids), ids

    with subtest("an agent's file reaches the device; 21 MB stays behind"):
        machine.succeed(as_user("agent-p", f"head -c {BIG} /dev/urandom > {V}/projects/big2.bin"))
        machine.succeed(as_user("agent-p", f"printf agent > {V}/projects/agent.md"))
        device_has("projects", "agent.md", "agent")
        machine.wait_until_succeeds("journalctl -u livesync-projects -o cat | grep 'big2.bin' | grep -qE 'exceeds the maximum size|skipped due to file size'")
        device_lacks("projects", "big2.bin")

    with subtest("a device edit overwrites a file the agent created"):
        machine.succeed(f"test \"$(stat -c %U {V}/projects/agent.md)\" = agent-p")
        machine.succeed("printf 'from the device' | livesync-cli /root/dev-projects --settings /root/dev-projects/settings.json put agent.md")
        dev("projects", "sync")
        wait_file(f"{V}/projects/agent.md", "from the device")
        machine.fail("journalctl -u livesync-projects | grep -qE 'EPERM|EACCES'")

    with subtest("files an agent copies, installs or moves in become the group's"):
        machine.succeed(as_user("agent-p", "printf src > ~/src.md && chmod 644 ~/src.md"))
        machine.succeed(as_user("agent-p", f"cp ~/src.md {V}/projects/copied.md"))
        machine.succeed(as_user("agent-p", f"install -m 600 ~/src.md {V}/projects/installed.md"))
        machine.succeed(as_user("agent-p", f"printf moved > ~/moved.md && chmod 600 ~/moved.md && mv ~/moved.md {V}/projects/moved.md"))
        # Unreadable, so the daemon skipped them. The history run repairs first
        # (obsidian-perms), which then restarts the daemon, whose start scan
        # pushes them; well before its daily restart.
        machine.succeed("systemctl start obsidian-history-projects.service")
        machine.succeed("journalctl -u obsidian-perms-projects -o cat | grep -q 'installed.md'")
        for f, content in (("copied.md", "src"), ("installed.md", "src"), ("moved.md", "moved")):
            device_has("projects", f, content, timeout=90)
        # A 0700 directory makes the daemon's watcher fail and the daemon exit;
        # its next start repairs the folder first.
        machine.succeed(as_user("agent-p", f"mkdir -m 700 {V}/projects/private && install -m 600 ~/src.md {V}/projects/private/p.md"))
        device_has("projects", "private/p.md", "src", timeout=180)
        machine.succeed("systemctl start obsidian-history-projects.service")
        for f in ("copied.md", "installed.md", "moved.md", "private/p.md"):
            machine.succeed(f"su -s /bin/sh livesync-projects -c 'test -r {V}/projects/{f} && test -w {V}/projects/{f}'")
            machine.succeed(f"test \"$(stat -c %G {V}/projects/{f})\" = obsidian-projects")
        machine.succeed(f"test \"$(stat -c %A {V}/projects/private | cut -c5-7)\" = rws")
        tracked = machine.succeed(f"git --git-dir={H}/projects.git ls-files")
        for f in ("copied.md", "installed.md", "moved.md", "private/p.md"):
            assert f in tracked, f"{f} is not in the history: {tracked}"
        machine.succeed("printf 'device edit' | livesync-cli /root/dev-projects --settings /root/dev-projects/settings.json put moved.md")
        dev("projects", "sync")
        wait_file(f"{V}/projects/moved.md", "device edit")

    with subtest("history commits on change only, without files over 20 MB"):
        machine.succeed("systemctl start obsidian-history-projects.service")
        n1 = machine.succeed(f"git --git-dir={H}/projects.git rev-list --count main").strip()
        machine.succeed("systemctl start obsidian-history-projects.service")
        assert machine.succeed(f"git --git-dir={H}/projects.git rev-list --count main").strip() == n1
        machine.succeed(as_user("agent-p", f"printf y > {V}/projects/y.md"))
        machine.succeed("systemctl start obsidian-history-projects.service")
        assert int(machine.succeed(f"git --git-dir={H}/projects.git rev-list --count main")) == int(n1) + 1
        assert "big2.bin" not in machine.succeed(f"git --git-dir={H}/projects.git ls-files")
        machine.succeed(as_user("agent-p", f"git --git-dir={H}/projects.git log --oneline -1"))

    with subtest("isolation"):
        machine.succeed("systemctl start obsidian-history-work.service")
        machine.fail(as_user("agent-p", f"ls {V}/work"))
        machine.fail(as_user("agent-p", f"cat {H}/work.git/HEAD"))
        machine.fail(as_user("agent-w", f"ls {V}/projects"))
        machine.fail(as_user("agent-p", f"touch {H}/projects.git/x"))
        machine.fail(as_user("agent-p", "ls /var/lib/livesync/projects"))
        machine.fail(as_user("stranger", "ls /srv/obsidian"))
        machine.fail(as_user("stranger", f"ls {V}/projects"))

    with subtest("a restart keeps the local database"):
        machine.succeed("systemctl restart livesync-projects.service")
        running("projects")
        invocation = machine.succeed("systemctl show -p InvocationID --value livesync-projects").strip()
        journal = machine.succeed(f"journalctl -u livesync-projects _SYSTEMD_INVOCATION_ID={invocation} -o cat")
        assert "fetching" not in journal and "settings written" not in journal, journal
        machine.succeed("printf 'after restart' | livesync-cli /root/dev-projects --settings /root/dev-projects/settings.json put r.md")
        dev("projects", "sync")
        wait_file(f"{V}/projects/r.md", "after restart")

    with subtest("watchdog: refused login, recovery, unfinished fetch, compatibility, stopped daemon"):
        watchdog_ok("projects")
        machine.succeed(f"curl -sf -o /dev/null -u {ADMIN} -X PUT -H 'Content-Type: application/json' {B}/vault-projects/_security -d '{{\"admins\":{{\"names\":[],\"roles\":[]}},\"members\":{{\"names\":[\"nobody\"],\"roles\":[]}}}}'")
        machine.wait_until_succeeds(f"test $({this_run('projects', 'Poll error')}) -ge 1")
        watchdog_fails("projects", "login is refused")
        machine.succeed("${bootstrap}")
        # Recovers without a restart, and a recovered error no longer alarms.
        machine.wait_until_succeeds(f"test $({this_run('projects', 'Replication recovered')}) -ge 1", timeout=360)
        watchdog_ok("projects")
        machine.succeed("touch /var/lib/livesync/projects/.livesync/reconstruction.json")
        watchdog_fails("projects", "a fetch is unfinished")
        machine.succeed("rm /var/lib/livesync/projects/.livesync/reconstruction.json")
        m = milestone("projects")
        original = json.dumps(m)
        m["tweak_values"]["odd-node"] = dict(next(iter(m["tweak_values"].values())), chunkSplitterVersion="v2")
        machine.succeed(f"curl -sf -o /dev/null -u {ADMIN} -X PUT -H 'Content-Type: application/json' {B}/vault-projects/_local/obsydian_livesync_milestone -d '{json.dumps(m)}'")
        watchdog_fails("projects", "compatibility values differ")
        restored = json.loads(original)
        restored["_rev"] = milestone("projects")["_rev"]
        machine.succeed(f"curl -sf -o /dev/null -u {ADMIN} -X PUT -H 'Content-Type: application/json' {B}/vault-projects/_local/obsydian_livesync_milestone -d '{json.dumps(restored)}'")
        watchdog_ok("projects")
        machine.succeed("systemctl stop livesync-projects.service")
        watchdog_fails("projects", "is inactive")
        machine.succeed("systemctl start livesync-projects.service")
        running("projects")

    with subtest("runbook: a device rebuilds the remote under the running daemon"):
        # In sync first: keep, both and gone on both sides.
        for f, c in (("keep.md", "keep"), ("both.md", "both v1"), ("gone.md", "gone")):
            machine.succeed(f"printf '{c}' > /root/dev-projects-vault/{f}")
        dev("projects", "mirror /root/dev-projects-vault")
        dev("projects", "sync")
        wait_file(f"{V}/projects/gone.md", "gone")
        wait_file(f"{V}/projects/both.md", "both v1")
        # The device deletes one and edits one, then rebuilds from its folder.
        machine.succeed("rm /root/dev-projects-vault/gone.md")
        machine.succeed("printf 'both device' > /root/dev-projects-vault/both.md")
        print(dev("projects", "--vault /root/dev-projects-vault rebuild --force --write-settings"))
        # While the remote is locked out, the agent writes.
        machine.succeed(as_user("agent-p", f"printf 'agent only' > {V}/projects/agent-only.md"))
        machine.succeed(as_user("agent-p", f"printf 'both agent' > {V}/projects/both.md"))
        machine.wait_until_succeeds(f"test $({this_run('projects', 'Poll error')}) -ge 2")
        watchdog_fails("projects", "login is refused")
        machine.succeed("${bootstrap}")
        watchdog_fails("projects", "re-initialised")
        out = machine.succeed("livesync-refetch projects")
        print(out)
        machine.wait_until_succeeds("test -e /var/lib/livesync/projects/fetched")
        running("projects")
        dev("projects", "sync")
        time.sleep(20)
        dev("projects", "sync")
        listing = dev("projects", "ls")
        observed = {
            "stygies both.md": machine.succeed(f"cat {V}/projects/both.md"),
            "stygies gone.md": machine.succeed(f"cat {V}/projects/gone.md 2>/dev/null || echo ABSENT").strip(),
            "stygies agent-only.md": machine.succeed(f"cat {V}/projects/agent-only.md"),
            "device both.md": machine.succeed("cd /root && livesync-cli /root/dev-projects --settings /root/dev-projects/settings.json cat both.md 2>/dev/null"),
            "device has agent-only.md": "agent-only.md\t" in listing,
            "device has gone.md": "gone.md\t" in listing,
            "device has agent.md": "agent.md\t" in listing,
            "device both.md info": dev("projects", "info both.md"),
        }
        for k, val in observed.items():
            print(f"OBSERVED {k}: {val!r}")
        # What docs/manual.md "Agent vaults on stygies" says about a refetch:
        # stygies' files go back to the remote (the agent's lockout writes,
        # and what the device deleted before rebuilding), and a file changed
        # on both sides keeps both revisions as a conflict.
        assert observed["stygies agent-only.md"] == "agent only"
        assert observed["stygies gone.md"] == "gone"
        assert observed["device has agent-only.md"] and observed["device has gone.md"] and observed["device has agent.md"]
        assert observed["stygies both.md"] == observed["device both.md"] == "both agent"
        assert '"conflicts": "1-' in observed["device both.md info"], "the device's revision was not kept as a conflict"
        device_has("projects", "agent-only.md", "agent only")
        watchdog_ok("projects")

    with subtest("a database emptied under the running daemon is re-initialised by it, and reported"):
        machine.succeed(f"curl -sf -o /dev/null -u {ADMIN} -X DELETE {B}/vault-work")
        machine.succeed("${bootstrap}")
        # Within a few polls the daemon has written a new milestone and its copy.
        machine.wait_until_succeeds(f"curl -sf -u {ADMIN} {B}/vault-work/_local/obsydian_livesync_milestone")
        machine.wait_until_succeeds(f"test $(curl -sf -u {ADMIN} {B}/vault-work | jq .doc_count) -gt 1")
        watchdog_fails("work", "re-initialised")
        machine.succeed("livesync-refetch work")
        machine.wait_until_succeeds("test -e /var/lib/livesync/work/fetched")
        running("work")
        wait_file(f"{V}/work/w.md", "work note")
        watchdog_ok("work")

    with subtest("no secret in the journal"):
        journal = machine.succeed("journalctl -o cat")
        for s in ${builtins.toJSON secrets}:
            assert s not in journal, "a vault secret is in the journal"
  '';
}
