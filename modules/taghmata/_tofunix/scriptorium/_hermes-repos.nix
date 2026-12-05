# The repositories Hermes works on, per forge, as plain data (literal owners,
# no OpenTofu references), so code outside tofunix can read it too:
# - tofunix grants Hermes read on them and forks them (./forge-cerberus.nix
#   `repos`, ./forge-noosphere.nix `hermesRepos`); both assert they agree with
#   this list, so a repo is added here and there together;
# - the Glance Homelab Hermes card lists Hermes's pull requests in them
#   (nixidy apps/augur/glances), one request per repository.
{
  cerberus = [
    {
      owner = "manjo";
      repo = "rust-app-template";
    }
    {
      owner = "manjo";
      repo = "pilot";
    }
  ];

  noosphere = [
    {
      owner = "manjo";
      repo = "auspex";
    }
    {
      owner = "monolith-softworks";
      repo = "inanna";
    }
    {
      owner = "manjo";
      repo = "mushroom-farmer";
    }
    {
      owner = "monolith-softworks";
      repo = "tally";
    }
    {
      owner = "manjo";
      repo = "haskell-course";
    }
    {
      owner = "manjo";
      repo = "lustrum";
    }
    {
      owner = "manjo";
      repo = "logios";
    }
  ];
}
