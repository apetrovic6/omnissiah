# The restore-test image: the one static binary, nothing else. An init container
# copies it next to `psql` in the Postgres image.
#
# The output is an OCI layout, not a docker-archive: the layers are compressed
# here, so the manifest digest is known before the push, and
# `skopeo copy --preserve-digests` puts exactly these bytes on Zot.
{
  dockerTools,
  runCommand,
  skopeo,
  cnpg-restore-test,
}:
let
  archive = dockerTools.buildLayeredImage {
    name = "cnpg-restore-test";
    tag = cnpg-restore-test.version;
    contents = [ cnpg-restore-test ];
    config = {
      User = "65532:65532";
      Entrypoint = [ "/bin/cnpg-restore-test" ];
      Labels = {
        "org.opencontainers.image.title" = "cnpg-restore-test";
        "org.opencontainers.image.version" = cnpg-restore-test.version;
      };
    };
  };
in
runCommand "cnpg-restore-test-oci-${cnpg-restore-test.version}" { nativeBuildInputs = [ skopeo ]; }
  ''
    skopeo --insecure-policy --tmpdir "$TMPDIR" copy docker-archive:${archive} \
      oci:"$out":${cnpg-restore-test.version}
  ''
