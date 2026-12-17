{ pkgs, config, ... }:
let
  cacheDir = "${config.xdg.cacheHome}/go-build";
in
{
  # Go trims its build cache itself, but only entries unused for 5 days, and it never caps
  # the size. Agents running `go test -race` across many worktrees filled ~/.cache/go-build to
  # 59 GB within a day (2026-12-16/17, phalanx's / at 87 %). Go marks an entry used by bumping
  # its mtime (at most hourly), so deleting `-a`/`-d` entries untouched for 24 hours is the same
  # trim with a shorter window: an entry still in use is never more than an hour stale, and a
  # removed one is an ordinary cache miss. Every 6 hours keeps the cache near a day of churn.
  # `go clean -cache` would drop everything instead.
  systemd.user.services.go-cache-trim = {
    Unit.Description = "Trim Go build cache entries unused for a day";
    Service = {
      Type = "oneshot";
      Nice = 19;
      IOSchedulingClass = "idle";
      ExecStart = toString [
        "${pkgs.findutils}/bin/find"
        cacheDir
        "-mindepth 2 -maxdepth 2 -type f ( -name *-a -o -name *-d ) -mmin +1440 -delete"
      ];
    };
  };

  systemd.user.timers.go-cache-trim = {
    Unit.Description = "Trim the Go build cache every 6 hours";
    Timer = {
      OnCalendar = "00/6:00";
      Persistent = true;
      RandomizedDelaySec = "1h";
    };
    Install.WantedBy = [ "timers.target" ];
  };
}
