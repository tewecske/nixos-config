# calbooker — calendar booking (calbooker.200iq.link), one container on the host network,
# loopback only. It signs people in only through goweb's Hydra (modules/goweb.nix), so issuer,
# provider and mail sender default from services.goweb.
#
# The container and its database role come from the app's own module (services.calbooker).
# This file is the host's half: address, image and secrets.
#
# Reached from outside through the Cloudflare tunnel in modules/cloudflared.nix, whose routes
# live in the Cloudflare dashboard (so services.calbooker.cloudflared stays off):
#   calbooker.200iq.link -> http://127.0.0.1:28090
#
# The Hydra client was registered with calbooker's deploy/register-client.sh; re-running it
# rotates the secret, which then has to replace calbooker/sso_client_secret here.
{
  config,
  inputs,
  ...
}:
let
  inherit (config.sops) placeholder templates;
in
{
  imports = [ inputs.calbooker.nixosModules.default ];

  sops.secrets = {
    "calbooker/db_password".restartUnits = [ "calbooker-db-init.service" ];
    "calbooker/session_secret" = { };
    "calbooker/sso_client_id" = { };
    "calbooker/sso_client_secret" = { };
    # resend_api_key is declared in modules/goweb.nix.
  };

  # Docker env file: no quoting, one NAME=value per line.
  sops.templates."calbooker.env" = {
    restartUnits = [ "docker-calbooker.service" ];
    content = ''
      CALBOOKER_DATABASE_URL=postgres://calbooker:${
        placeholder."calbooker/db_password"
      }@127.0.0.1:5432/calbooker?sslmode=disable
      CALBOOKER_SESSION_SECRET=${placeholder."calbooker/session_secret"}
      CALBOOKER_RESEND_API_KEY=${placeholder.resend_api_key}
      CALBOOKER_SSO_CLIENT_ID=${placeholder."calbooker/sso_client_id"}
      CALBOOKER_SSO_CLIENT_SECRET=${placeholder."calbooker/sso_client_secret"}
    '';
  };

  services.calbooker = {
    enable = true;
    # Built by GitHub Actions on every push to calbooker's master; tags are sha-<commit>.
    image = "ghcr.io/tewecske/calbooker:sha-cef4d1930b70f60a2490d4428966426616b7151e";
    publicUrl = "https://calbooker.200iq.link";
    environmentFile = templates."calbooker.env".path;
    database = {
      manage = true;
      passwordFile = config.sops.secrets."calbooker/db_password".path;
    };
  };
}
