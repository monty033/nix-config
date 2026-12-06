{ lib
, appimageTools
, fetchurl
}:

let
  pname = "logseq-db";
  version = "2.0.2";

  # Logseq 2.x is the database-backed rewrite; nixpkgs still packages 0.10.x,
  # which is the file/Markdown version. Upstream publishes the DB beta as an
  # AppImage, so consume that rather than carrying a second source build.
  #
  # On first launch 2.x also writes an unmanaged launcher at
  # ~/.local/bin/logseq that execs this store path, so it goes stale after a
  # version bump or a GC. That is upstream behaviour, not something the
  # wrapper can prevent.
  src = fetchurl {
    url = "https://github.com/logseq/logseq/releases/download/${version}/Logseq-linux-x86_64-${version}.AppImage";
    hash = "sha256-EzVyVib2y/vzsAt3Q6YDVtLX2tEjzwC7+XSpvu9VaHA=";
  };

  appimageContents = appimageTools.extractType2 {
    inherit pname version src;
  };
in
appimageTools.wrapType2 {
  inherit pname version src;

  extraInstallCommands = ''
    install -m 444 -D ${appimageContents}/logseq.desktop $out/share/applications/logseq-db.desktop
    substituteInPlace $out/share/applications/logseq-db.desktop \
      --replace-fail 'Exec=AppRun' 'Exec=logseq-db' \
      --replace-fail 'Icon=logseq' 'Icon=logseq-db'

    install -m 444 -D ${appimageContents}/logseq.png \
      $out/share/icons/hicolor/512x512/apps/logseq-db.png
  '';

  meta = {
    description = "Privacy-first, open-source knowledge base (database version)";
    homepage = "https://logseq.com";
    license = lib.licenses.agpl3Only;
    platforms = [ "x86_64-linux" ];
    sourceProvenance = [ lib.sourceTypes.binaryNativeCode ];
    mainProgram = "logseq-db";
  };
}
