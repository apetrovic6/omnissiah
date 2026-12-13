# figcraft-server, packaged from upstream's release binary (no source build).
#
# Upstream publishes no server image (storytold/figcraft#2044), but it does
# publish a prebuilt `figcraft-server` for linux-x86_64 and aarch64. This
# derivation unpacks the linux-x86_64 tarball and patches the (dynamically
# linked) binary with autoPatchelfHook. The desktop app and the server must
# be upgraded together (the server data directory needs no migration, but the
# wire protocol tracks the app), so the version is pinned right here and in
# modules/taghmata/nixidy/apps/cogitator/figcraft/default.nix.
{
  lib,
  stdenv,
  fetchurl,
  autoPatchelfHook,
}:
stdenv.mkDerivation rec {
  pname = "figcraft-server";
  version = "0.20.0";

  src = fetchurl {
    url = "https://github.com/storytold/figcraft/releases/download/v${version}/figcraft-server-${version}-linux-x86_64.tar.gz";
    hash = "sha256-Sa5W89Znpnur/7UC68fEnDMi8TWhSRoiuzi5jOT1MA0=";
  };

  # The release binary is dynamically linked (glibc, libm, libgcc_s): patch the
  # interpreter and the rpath so it runs from the Nix store.
  nativeBuildInputs = [ autoPatchelfHook ];
  buildInputs = [ stdenv.cc.cc.lib ];

  sourceRoot = "figcraft-server-${version}-linux-x86_64";

  installPhase = ''
    runHook preInstall
    install -Dm755 figcraft-server "$out/bin/figcraft-server"
    install -Dm644 LICENSE-MIT "$out/share/licenses/figcraft-server/LICENSE-MIT"
    install -Dm644 LICENSE-APACHE "$out/share/licenses/figcraft-server/LICENSE-APACHE"
    install -Dm644 NOTICE "$out/share/licenses/figcraft-server/NOTICE"
    install -Dm644 server.md "$out/share/doc/figcraft-server/server.md"
    runHook postInstall
  '';

  meta = with lib; {
    description = "Team file store and live-collaboration server for FigCraft (Figma clone)";
    homepage = "https://github.com/storytold/figcraft";
    changelog = "https://github.com/storytold/figcraft/releases/tag/v${version}";
    license = with licenses; [
      mit
      asl20
    ];
    mainProgram = "figcraft-server";
    platforms = [ "x86_64-linux" ];
    maintainers = [ ];
  };
}
