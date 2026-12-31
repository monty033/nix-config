{ lib, runCommandLocal }:

# OpenCode failover plugin: a single dependency-free ESM module that registers
# a session "retry" hook (OpenCode v2 plugin API) and switches the session to
# the next model in the agent's chain when a model request fails for a
# retryable reason. The chains live in ./opencode-failover-plugin/index.js.
#
# The installed directory carries the package.json entry (main/exports ->
# ./index.js) and index.js beside it, which is what the other plugin entries
# in the OpenCode config look like.
runCommandLocal "opencode-failover-plugin-0.1.0" {
  meta = {
    description = "OpenCode model failover plugin";
    platforms = lib.platforms.linux;
  };
} ''
  dir="$out/share/opencode-failover-plugin"
  mkdir -p "$dir"
  cp ${./opencode-failover-plugin}/index.js ${./opencode-failover-plugin}/package.json "$dir/"
''
