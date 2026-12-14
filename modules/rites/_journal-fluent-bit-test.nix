{ self, pkgs }:
let
  fixture = pkgs.writeText "journal-fluent-bit-fixture.py" ''
    import base64
    import datetime
    import http.server
    import json
    import secrets
    import socket
    import sys
    from pathlib import Path

    run = Path('/run/journal-fixture')
    big = '0123456789' * 10240
    marker = 'hom71-fixture'

    if sys.argv[1] == 'seed':
        run.mkdir(mode=0o700)
        token = base64.b64encode(f'journal:{secrets.token_hex(32)}'.encode()).decode()
        (run / 'credential').write_text(f'[Upload]\nHeader=Authorization: Basic {token}\n')
        (run / 'credential').chmod(0o400)
        with socket.socket(socket.AF_UNIX, socket.SOCK_DGRAM) as sock:
            sock.connect('/run/systemd/journal/socket')
            sock.sendall(f'MESSAGE=large\nSYSLOG_IDENTIFIER={marker}\nCOREDUMP_PROC_MAPS={big}\n'.encode())
            sock.sendall(f'MESSAGE=backfill\nSYSLOG_IDENTIFIER={marker}\n'.encode())
        sys.exit()

    auth = (run / 'credential').read_text().split('Authorization: ', 1)[1].strip()

    class Ingest(http.server.BaseHTTPRequestHandler):
        def do_POST(self):
            try:
                assert self.path == '/insert/jsonline', 'ingest path'
                for name, value in {
                    'Authorization': auth,
                    'VL-Msg-Field': 'MESSAGE',
                    'VL-Time-Field': 'date',
                    'VL-Stream-Fields': '_HOSTNAME,_SYSTEMD_UNIT',
                }.items():
                    assert self.headers.get_all(name) == [value], name
                body = self.rfile.read(int(self.headers['Content-Length']))
                records = [json.loads(line) for line in body.splitlines()]
                status = 200 if (run / 'ready').exists() else 503 if (run / 'outage').exists() else 401
                for record in records:
                    if record.get('SYSLOG_IDENTIFIER') != marker:
                        continue
                    message = record['MESSAGE']
                    assert message in {'large', 'backfill', 'live'}, 'user journal leaked'
                    assert record['_HOSTNAME'] == 'journal', 'journal hostname'
                    assert datetime.datetime.fromisoformat(record['date']).tzinfo, 'journal timestamp'
                    if message == 'large':
                        assert record['_SYSTEMD_UNIT'] == 'write-fixture.service', 'journal unit'
                        assert record['COREDUMP_PROC_MAPS'] == big, 'large journal field truncated'
                    with (run / f'received-{status}').open('a') as log:
                        log.write(message + '\n')
                self.send_response(status)
            except (AssertionError, KeyError, ValueError) as error:
                (run / 'failure').write_text(type(error).__name__ + ': ' + str(error))
                self.send_response(400)
            self.end_headers()

    class IngestServer(http.server.HTTPServer):
        address_family = socket.AF_INET6

    IngestServer(('::1', 9429), Ingest).serve_forever()
  '';
  python = "${pkgs.lib.getExe pkgs.python3} ${fixture}";
in
pkgs.testers.runNixOSTest {
  name = "journal-fluent-bit";
  nodes.journal =
    { config, lib, ... }:
    let
      settings = config.services.fluent-bit.settings;
      yaml = pkgs.formats.yaml { };
    in
    {
      imports = [ self.nixosModules.log-shipping ];
      # Supply only the delivery path for the synthetic credential; do not use Clan's store.
      options.clan.core.vars.generators = lib.mkOption {
        type = lib.types.attrsOf (
          lib.types.submodule { freeformType = lib.types.attrsOf lib.types.anything; }
        );
      };
      config = {
        clan.core.vars.generators.victoria-logs-journal.files."journal-auth.conf".path =
          "/run/journal-fixture/credential";
        services.imperium.logShipping.enable = true;
        services.journald.settings.Journal.Storage = "persistent";
        services.fluent-bit.configurationFile = yaml.generate "fluent-bit-fixture.yaml" (
          settings
          // {
            service = settings.service // {
              "scheduler.base" = 1;
              "scheduler.cap" = 2;
            };
            pipeline = settings.pipeline // {
              outputs = map (
                output:
                output
                // {
                  host = "::1";
                  port = 9429;
                  tls = false;
                }
              ) settings.pipeline.outputs;
            };
          }
        );
        systemd.services.fluent-bit.wantedBy = lib.mkForce [ ];
        systemd.services.fixture-ingest.serviceConfig.ExecStart = "${python} serve";
      };
    };
  testScript = { nodes, ... }: ''
    journal.start()
    journal.wait_for_unit("systemd-journal-flush.service")
    journal.succeed("systemd-run --unit=write-fixture --wait ${python} seed")
    run = "/run/journal-fixture"
    user_file = journal.succeed("echo /var/log/journal/$(cat /etc/machine-id)/user-1000.journal").strip()
    journal.succeed(
        "journalctl --sync",
        "journalctl --system -o export SYSLOG_IDENTIFIER=hom71-fixture MESSAGE=backfill | "
        "sed 's/^MESSAGE=backfill$/MESSAGE=private/' | "
        f"${nodes.journal.systemd.package}/lib/systemd/systemd-journal-remote --output={user_file} -",
        f"chgrp systemd-journal {user_file} && chmod 0640 {user_file}",
        f"journalctl --file={user_file} -o cat | grep -Fx private",
        "systemctl start fixture-ingest",
        "systemctl start fluent-bit",
    )
    journal.wait_until_succeeds(f"grep -Fx large {run}/received-401", timeout=30)
    journal.succeed(f"touch {run}/outage")
    journal.wait_until_succeeds(f"grep -Fx large {run}/received-503", timeout=30)
    journal.succeed(
        "systemctl stop fluent-bit",
        "test -s /var/lib/fluent-bit/journal.db",
        "find /var/lib/fluent-bit/chunks -name '*.flb' | grep -q .",
        f"touch {run}/ready",
        "systemctl start fluent-bit",
    )
    journal.wait_until_succeeds(
        f"grep -Fx large {run}/received-200 && grep -Fx backfill {run}/received-200", timeout=30
    )
    journal.succeed("echo live | systemd-cat -t hom71-fixture")
    journal.wait_until_succeeds(f"grep -Fx live {run}/received-200", timeout=30)
    journal.succeed(f"test ! -e {run}/failure && test $(grep -cFx large {run}/received-200) -eq 1")
  '';
}
