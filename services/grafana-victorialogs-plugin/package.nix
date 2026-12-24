# The VictoriaLogs datasource plugin for Grafana, as grafana.com serves it: the
# signed `any` package (every OS/arch backend). Nothing is removed from it, since
# Grafana checks every file against the signed MANIFEST.txt, so the copy still
# loads as a signed plugin.
#
# Bump: change `version` and `hash` to the `any` package's sha256 from
# https://grafana.com/api/plugins/victoriametrics-logs-datasource/versions/<version>,
# then rebuild and push the image (docs/manual.md "VictoriaLogs").
{
  lib,
  stdenvNoCC,
  fetchurl,
  unzip,
}:
stdenvNoCC.mkDerivation (finalAttrs: {
  pname = "grafana-victorialogs-plugin";
  version = "0.36.1";

  src = fetchurl {
    name = "victoriametrics-logs-datasource-${finalAttrs.version}.zip";
    url = "https://grafana.com/api/plugins/victoriametrics-logs-datasource/versions/${finalAttrs.version}/download";
    hash = "sha256:f2eb7cc22d034009448ea6a97e715391dabcbd54b146ebf110d3ba2322396bfa";
  };

  nativeBuildInputs = [ unzip ];

  unpackPhase = ''
    runHook preUnpack
    unzip -q "$src"
    runHook postUnpack
  '';

  # $out is the plugin directory itself (plugin.json, MANIFEST.txt, gpx_*).
  installPhase = ''
    runHook preInstall
    test -f victoriametrics-logs-datasource/MANIFEST.txt
    cp -R victoriametrics-logs-datasource "$out"
    runHook postInstall
  '';

  # Prebuilt upstream binaries, signed as shipped: leave them untouched.
  dontFixup = true;

  meta = {
    description = "VictoriaLogs datasource plugin for Grafana (signed grafana.com package)";
    homepage = "https://github.com/VictoriaMetrics/victorialogs-datasource";
    license = lib.licenses.asl20;
    sourceProvenance = [ lib.sourceTypes.binaryNativeCode ];
    platforms = lib.platforms.all;
  };
})
