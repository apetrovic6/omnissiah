# The pruner image: the one static binary, nothing else (no shell, no distro
# base). Pushed to Zot as homelab/cnpg-backup-pruner, which is anonymous-read.
{ dockerTools, cnpg-backup-pruner }:
dockerTools.buildLayeredImage {
  name = "cnpg-backup-pruner";
  tag = cnpg-backup-pruner.version;
  contents = [ cnpg-backup-pruner ];
  config = {
    User = "65532:65532";
    Entrypoint = [ "/bin/cnpg-backup-pruner" ];
    Labels = {
      "org.opencontainers.image.title" = "cnpg-backup-pruner";
      "org.opencontainers.image.version" = cnpg-backup-pruner.version;
    };
  };
}
