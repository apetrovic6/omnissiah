{ lib, ... }:
{
  perSystem =
    { pkgs, system, ... }:
    let
      cartographa = import ../cartographa/_cartographa.nix;
      allocations = {
        alfrost.prefix = "fd42:1234:5601:100";
        cypramundi.prefix = "fd42:1234:5602:200";
        servitor.suffix = "1234:5678:9abc:def0";
        third.prefix = "fd42:1234:5603:300";
      };
      vars.machine =
        host: _generator: file:
        builtins.toFile "test-${host}-${file}" (
          if file == "publickey" then "unused by the scrape renderer" else allocations.${host}.${file}
        );
      vmDir = ../taghmata/nixidy/apps/augur/victoria-metrics;
      fixture = offsiteHostsEnabled: offsiteScrapes: {
        inherit lib vars;
        namespace = "observability";
        partOfLabels."app.kubernetes.io/part-of" = "victoria-metrics";
        cartographa = cartographa // {
          inherit offsiteHostsEnabled offsiteScrapes;
        };
      };
      scrapes = config: (import (vmDir + "/_scrapes.nix") config).vmStaticScrapes;
      active = scrapes (fixture true true);
      dormant = scrapes (fixture false false);
      invalid = builtins.tryEval (builtins.attrNames (scrapes (fixture false true)));
      endpoint = name: builtins.head active.${name}.spec.targetEndpoints;
      lan = endpoint "servitor-node";
      alfrost = endpoint "alfrost-node";
      cypramundi = endpoint "cypramundi-node";
      fixtureTopology = import ../cartographa/_offsite-monitoring.nix {
        inherit lib vars;
        machines.third.tags = [ "offsite" ];
        hosts.third.ip = "203.0.113.42";
      };
      rules =
        lib.concatMap
          (
            group:
            builtins.filter (
              rule:
              builtins.elem rule.labels.host [
                "alfrost"
                "cypramundi"
                "servitor"
              ]
            ) group.rules
          )
          (import (vmDir + "/_custom-rules.nix") (fixture true true // { vlService = "vlsingle-test"; }))
          .vm-clan-nodes.spec.groups;
      groups = [
        {
          name = "offsite";
          inherit rules;
        }
      ];
      ruleFile = pkgs.writeText "offsite-rules.yaml" (builtins.toJSON { inherit groups; });
      down = "ClanNodeTargetDown";
      absent = "ClanNodeTargetAbsent";
      proxyDown = "ClanOffsiteScrapeProxyDown";
      check = eval_time: alertname: exp_alerts: { inherit eval_time alertname exp_alerts; };
      expected = alert: host: {
        exp_labels = {
          inherit host;
          job = "${host}-node";
          severity = "critical";
        }
        // lib.optionalAttrs (alert != absent) { instance = host; };
        exp_annotations =
          (lib.findFirst (r: r.alert == alert && r.labels.host == host) { } rules).annotations;
      };
      up = host: values: {
        series = ''up{job="${host}-node",host="${host}",instance="${host}"}'';
        inherit values;
      };
      proxy = values: {
        series = ''node_systemd_unit_state{job="servitor-node",instance="servitor",host="servitor",name="offsite-scrape-proxy.service",state="active"}'';
        inherit values;
      };
      healthyGateway = [
        (up "servitor" "1+0x6")
        (proxy "1+0x6")
      ];
      testFile = pkgs.writeText "offsite-rule-tests.yaml" (
        builtins.toJSON {
          rule_files = [ ruleFile ];
          evaluation_interval = "1m";
          tests = [
            {
              interval = "1m";
              input_series = [
                (up "alfrost" "0+0x7 1")
                (up "cypramundi" "1+0x8")
                (up "servitor" "1+0x5 0 1+0x1")
                (proxy "1+0x5 stale 1+0x1")
              ];
              alert_rule_test = [
                (check "4m" down [ ])
                (check "5m" down [ (expected down "alfrost") ])
                (check "5m" absent [ ])
                (check "6m" down [ (expected down "alfrost") ])
                (check "7m" down [ (expected down "alfrost") ])
                (check "8m" down [ ])
              ];
            }
            {
              interval = "1m";
              input_series = [
                (up "alfrost" "1+0x6")
                (up "cypramundi" "_ _ _ _ _ _ 1")
              ]
              ++ healthyGateway;
              alert_rule_test = [
                (check "4m" absent [ ])
                (check "5m" absent [ (expected absent "cypramundi") ])
                (check "5m" down [ ])
                (check "6m" absent [ ])
              ];
            }
            {
              interval = "1m";
              input_series = [
                (up "alfrost" "0+0x6")
                (up "cypramundi" "0+0x6")
                (up "servitor" "1+0x6")
                (proxy "0+0x5 1")
              ];
              alert_rule_test = [
                (check "4m" proxyDown [ ])
                (check "5m" proxyDown [ (expected proxyDown "servitor") ])
                (check "5m" down [ ])
                (check "6m" proxyDown [ ])
              ];
            }
            {
              interval = "1m";
              input_series = [
                (up "alfrost" "0+0x5")
                (up "cypramundi" "0+0x5")
                (up "servitor" "0+0x5")
              ];
              alert_rule_test = [
                (check "5m" proxyDown [ ])
                (check "5m" down [ (expected down "servitor") ])
              ];
            }
          ];
        }
      );
    in
    lib.mkIf (lib.hasSuffix "-linux" system) {
      checks.offsite-monitoring-rules =
        assert fixtureTopology.target "third" == "[fd42:1234:5603:300::1]:9100";
        assert !(dormant ? alfrost-node) && !(dormant ? cypramundi-node);
        assert !invalid.success;
        assert alfrost.labels.host == "alfrost" && alfrost.targets == [ "[fd42:1234:5601:100::1]:9100" ];
        assert
          cypramundi.labels.host == "cypramundi" && cypramundi.targets == [ "[fd42:1234:5602:200::1]:9100" ];
        assert alfrost.proxyURL == "http://192.168.1.13:9310" && cypramundi.proxyURL == alfrost.proxyURL;
        assert !(lan ? proxyURL) && lan.targets == [ "192.168.1.13:9100" ];
        pkgs.runCommand "offsite-monitoring-rules" { nativeBuildInputs = [ pkgs.prometheus.cli ]; } ''
          promtool check rules ${ruleFile}
          promtool test rules ${testFile}
          touch "$out"
        '';
    };
}
