# The vmalert-tool unit test of the end-of-life rules (HOM-191), for
# checks.victoria-metrics-shadow: fixture products dated around vmalert-tool's
# fixed 2000-01-01T00:00:00Z clock, run through the production generator
# (victoria-metrics/_end-of-life.nix). The production render itself is only
# validated (vmalert -dryRun): its dates are years away from that clock.
#
#   day 0 = 2000-01-01; dates fetched 1999-12-01, so stale from day 29.
#   p100    EOL day 100: nothing at 1h; Approaching at day 50
#   p60     EOL day 60:  Approaching at 1h; Imminent at day 50
#   p20     EOL day 20:  Imminent
#   ppast   EOL 1999-12-01: Imminent
#   pended  no date, isEol: Imminent
#   pnull   no date announced: never
#   pmissing / pcycle  product / cycle not in the dates: DateMissing
{ lib }:
let
  endOfLife = import ../taghmata/nixidy/apps/augur/victoria-metrics/_end-of-life.nix { inherit lib; };
  names = [
    "p100"
    "p60"
    "p20"
    "ppast"
    "pended"
    "pnull"
    "pmissing"
    "pcycle"
  ];
  eol = {
    runbook = "RUNBOOK";
    staleAfterDays = 60;
    products = lib.genAttrs names (p: {
      name = "Product ${p}";
      cycle = "minor";
      todo = "do ${p}";
    });
  };
  release = date: isEol: {
    eol = date;
    inherit isEol;
    lts = false;
    latest = "1.0.3";
    released = null;
  };
  dates = {
    fetched = "1999-12-01";
    products = {
      p100."1.0" = release "2000-04-10" false;
      p60."1.0" = release "2000-03-01" false;
      p20."1.0" = release "2000-01-21" false;
      ppast."1.0" = release "1999-12-01" true;
      pended."1.0" = release null true;
      pnull."1.0" = release null false;
      pcycle."2.0" = release "2030-01-01" false;
    };
  };
  entries = map (product: {
    inherit product;
    cycle = "1.0";
    where = [ "host-${product}" ];
  }) names;
  rule = endOfLife.vmRule {
    inherit eol dates entries;
    meta.name = "vm-end-of-life-fixture";
  };
  rules = (builtins.head rule.spec.groups).rules;

  # Labels by hand; annotations from the generated rule, except p60's, by hand.
  annotationsOf =
    alert: product:
    (builtins.head (
      builtins.filter (r: r.alert == alert && (r.labels.product or null) == product) rules
    )).annotations;
  exp = alert: severity: product: {
    exp_labels = {
      inherit severity product;
      cycle = "1.0";
    }
    // lib.optionalAttrs (severity == "warning") { notify = "phone"; };
    exp_annotations = annotationsOf alert product;
  };
  test = eval_time: alertname: exp_alerts: { inherit eval_time alertname exp_alerts; };
in
{
  rulesFile = builtins.toJSON { inherit (rule.spec) groups; };
  unittest = builtins.toJSON {
    evaluation_interval = "1h";
    rule_files = [ "eol-rules.yaml" ];
    tests = [
      {
        interval = "1h";
        input_series = [
          {
            series = "eol_fixture_clock";
            values = "1+0x1300";
          }
        ];
        alert_rule_test = [
          (test "1h" "EndOfLifeApproaching" [
            {
              exp_labels = {
                severity = "warning";
                notify = "phone";
                product = "p60";
                cycle = "1.0";
              };
              exp_annotations = {
                summary = "Product p60 1.0 reaches end of life on 2000-03-01, within 90 days";
                description = "Product p60 1.0 reaches end of life on 2000-03-01 (endoflife.date, fetched 1999-12-01), with no security fixes after that. It runs on: host-p60. The newest 1.0 release is 1.0.3. What to do: do p60; RUNBOOK.";
              };
            }
          ])
          (test "1h" "EndOfLifeImminent" (
            map (exp "EndOfLifeImminent" "critical") [
              "p20"
              "pended"
              "ppast"
            ]
          ))
          (test "1h" "EndOfLifeDateMissing" (
            map (exp "EndOfLifeDateMissing" "warning") [
              "pcycle"
              "pmissing"
            ]
          ))
          (test "1h" "EndOfLifeDatesStale" [ ])
          # Day 50 (2000-02-20).
          (test "1200h" "EndOfLifeApproaching" [ (exp "EndOfLifeApproaching" "warning" "p100") ])
          (test "1200h" "EndOfLifeImminent" (
            map (exp "EndOfLifeImminent" "critical") [
              "p20"
              "p60"
              "pended"
              "ppast"
            ]
          ))
          (test "1200h" "EndOfLifeDatesStale" [
            {
              exp_labels = {
                severity = "warning";
                notify = "phone";
              };
              exp_annotations =
                (builtins.head (builtins.filter (r: r.alert == "EndOfLifeDatesStale") rules)).annotations;
            }
          ])
        ];
      }
    ];
  };
}
