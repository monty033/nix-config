{
  lib,
  writeShellApplication,
  python3,
  cacert,
}:

# Shared drift notifier for the Tesla P4 / Starlord checks (S113).
# The two legs are independent: each uses only its own secret file and one
# failing leg must not stop the other from being attempted.  The gotify token
# and webhook secret are read by the Python process from /run/secrets; neither
# is ever placed on a command line or logged.
writeShellApplication {
  name = "hw-drift-notify";
  runtimeInputs = [ python3 ];
  text = ''
    export SSL_CERT_FILE="${cacert}/etc/ssl/certs/ca-bundle.crt"
    exec python3 ${./hw-drift-notify.py} "$@"
  '';
  meta = {
    description = "Post hardware-drift notifications via Gotify and signed Hermes webhook";
    mainProgram = "hw-drift-notify";
    platforms = lib.platforms.linux;
  };
}
