{ lib, buildNpmPackage, fetchurl }:
buildNpmPackage rec {
  pname = "opencode-usage-lens";
  version = "0.1.0";
  # Upstream ships its compiled dist/ inside the tarball and needs no build of
  # its own; this is the runtime payload.
  src = fetchurl {
    url = "https://registry.npmjs.org/opencode-usage-lens/-/opencode-usage-lens-${version}.tgz";
    hash = "sha256-lpcMvPiSirTGA8kA/ZlODRNSpsVozV3+PK4OXPvWWjY=";
  };
  # The upstream manifest lists every module as a devDependency, and the npm
  # install hook prunes devDependencies: the runtime modules the TUI half
  # imports would be dropped, and its `prepare` hook would try to rebuild a
  # tarball that carries no sources. Install from a manifest that declares
  # exactly the runtime modules, at the versions the plugin builds against.
  npmDepsHash = "sha256-9KryxufQrFhE2bjkwAIfIsYFRzGXng0GNz5OAdQmzcQ=";
  postPatch = ''
    # Keep the published manifest for the plugin directory (its `exports` map is
    # what OpenCode reads to find the server and TUI entrypoints), and install
    # the dependencies from a manifest that declares exactly the runtime
    # modules.
    cp package.json upstream-package.json
    cp ${./opencode-usage-lens-package.json} package.json
    cp ${./opencode-usage-lens-package-lock.json} package-lock.json
  '';
  dontNpmBuild = true;
  postInstall = ''
    plugin="$out/lib/node_modules/opencode-usage-lens"
    runtime="$out/share/opencode-usage-lens"
    mkdir -p "$runtime"
    # The published manifest, so `exports["."]` and `exports["./tui"]` resolve.
    cp upstream-package.json "$runtime/package.json"
    for f in LICENSE README.md; do
      if [ -f "$plugin/$f" ]; then cp "$plugin/$f" "$runtime/"; fi
    done
    cp -r "$plugin/dist" "$runtime/"
    ln -s ../../lib/node_modules/opencode-usage-lens/node_modules "$runtime/node_modules"
    # OpenCode discovers a plugin directory by an index entry beside the
    # package; the server half and the TUI half are separate entries.
    printf 'export { default } from "./dist/server.js"\n' > "$runtime/index.js"
    printf 'export { default } from "./dist/tui.js"\n' > "$runtime/tui.js"
  '';
  meta = {
    description = "/usage-lens token-use page for OpenCode (server RPC + TUI)";
    homepage = "https://github.com/juanmicl/usage-lens";
    license = lib.licenses.mit;
    platforms = [ "x86_64-linux" ];
  };
}
