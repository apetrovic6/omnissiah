# Which CNPG clusters are restored and checked every week (HOM-174). Read by the
# app (./default.nix) and by its alerts (augur/victoria-metrics/_custom-rules.nix).
#
# One entry in `tests` is all a database needs: the ObjectStore, the read-only
# key, the RBAC names, the CronJob and the alert follow from it. Every CNPG
# Cluster in the repository must be in `tests` or in `exempt`; the render fails
# otherwise.
#
# volumeGiB is the size of each of the two volumes (data and WAL). local-path
# doesn't enforce it, so minFreeGiB must be twice both volumes plus a reserve; the
# render checks it.
let
  hours = 1;
  days = 24 * hours;
  waiting = "waits for the first proven runs (HOM-174)";
in
{
  tests = {
    # The canary, no real data. SeaORM records its migrations, so an empty
    # database fails; the counters may well be zero.
    pilot = {
      application = "pilot";
      cluster = "pg-pilot";
      schedule = "15 5 * * 1";
      suspend = false;
      volumeGiB = 5;
      minFreeGiB = 35;
      minRows = {
        "public.seaql_migrations" = 1;
        "public.counters" = 0;
      };
      newest = [ ];
    };

    # 348 rows in caldav_data at the move from cerberus (2026-12-08). They change
    # rarely, hence the wide limit.
    davical = {
      application = "davical";
      cluster = "pg-davical";
      schedule = "15 5 * * 2";
      suspend = false;
      volumeGiB = 5;
      minFreeGiB = 35;
      minRows = {
        "public.caldav_data" = 300;
        "public.collection" = 1;
        "public.usr" = 1;
      };
      newest = [
        {
          name = "caldav_data.modified";
          sql = "SELECT extract(epoch FROM max(modified))::bigint FROM public.caldav_data";
          maxLagHours = 180 * days;
        }
      ];
    };

    # The ticket board: ticket numbers reached HOM-354, RT-185 and AUS-56 by
    # 2026-12-30, so 400 leaves room for deleted ones. Must pass before pg-kaneo
    # goes to one instance (HOM-349). Table names from Kaneo 2.48.0's schema.
    kaneo = {
      application = "kaneo";
      cluster = "pg-kaneo";
      schedule = "15 5 * * 3";
      suspend = false;
      volumeGiB = 5;
      minFreeGiB = 35;
      minRows = {
        "public.task" = 400;
        "public.project" = 4;
        "public.workspace" = 1;
        "public.user" = 1;
      };
      newest = [
        {
          name = "task.updated_at";
          sql = "SELECT extract(epoch FROM max(updated_at))::bigint FROM public.task";
          maxLagHours = 30 * days;
        }
      ];
    };

    # Two accounts and no trips on 2026-12-31. The world map's tables (250
    # countries, 152295 cities) show that PostGIS and the data came back; add a
    # count of the trips once there are some.
    adventurelog = {
      application = "adventurelog";
      cluster = "pg-adventurelog";
      schedule = "15 5 * * 4";
      suspend = false;
      volumeGiB = 5;
      minFreeGiB = 35;
      minRows = {
        "public.worldtravel_country" = 200;
        "public.worldtravel_city" = 100000;
        "public.users_customuser" = 2;
      };
      newest = [ ];
    };
  };

  # "<namespace>/<cluster>" = why it has no test.
  exempt = {
    "anchor/pg-anchor" = "new, nothing in it to check yet";
    "forgejo/pg-forgejo" = waiting;
    "kitchenowl/pg-kitchenowl" = "new, nothing in it to check yet (HOM-317)";
    "memos/pg-memos" = waiting;
    "ncps/pg-ncps-rev1" = waiting;
    "pocket-id/pg-pocket-id" = waiting;
    "yarr/pg-yarr-2" = waiting;
  };
}
