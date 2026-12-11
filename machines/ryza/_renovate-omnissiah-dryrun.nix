# omnissiah Renovate dry run (README "Omnissiah dry run", 2026-12-11): enable the
# pilot and park the weekly timer, so no real run (template or omnissiah) starts
# while the RENOVATE_DRY_RUN=full drop-in is tested by hand. Remove this file
# (and its import) to go back; to go live, keep `enable` and drop the schedule
# override.
{ lib, ... }:
{
  services.imperium.renovateOmnissiah.enable = true;
  services.renovate.schedule = lib.mkForce null;
}
