# goweb — single sign-on for my apps: Ory Hydra (sso.200iq.link) and the sign-in provider
# (auth.200iq.link), as containers on the host network, loopback only.
#
# The containers, database roles and Hydra migrations come from the app's own module
# (services.goweb). This file is the host's half: addresses, image and secrets.
#
# Reached from outside through the Cloudflare tunnel in modules/cloudflared.nix, whose routes
# live in the Cloudflare dashboard (so services.goweb.cloudflared stays off):
#   sso.200iq.link  -> http://127.0.0.1:24444
#   auth.200iq.link -> http://127.0.0.1:28080
# Never route 24445: Hydra's admin API can sign anyone in.
{
  config,
  inputs,
  ...
}:
let
  inherit (config.sops) placeholder templates;
  secret = name: config.sops.secrets.${name}.path;
in
{
  imports = [ inputs.goweb.nixosModules.default ];

  sops.secrets = {
    "goweb/hydra_db_password".restartUnits = [ "goweb-db-init.service" ];
    "goweb/hydra_secrets_system" = { };
    "goweb/hydra_secrets_cookie" = { };
    "goweb/provider_db_password".restartUnits = [ "goweb-db-init.service" ];
    "goweb/provider_session_secret" = { };
    # Shared by every app that sends from 200iq.link.
    resend_api_key = { };
  };

  # Docker env files: no quoting, one NAME=value per line.
  sops.templates."goweb-hydra.env" = {
    restartUnits = [ "docker-goweb-hydra.service" ];
    content = ''
      DSN=postgres://hydra:${placeholder."goweb/hydra_db_password"}@127.0.0.1:5432/hydra?sslmode=disable
      SECRETS_SYSTEM=${placeholder."goweb/hydra_secrets_system"}
      SECRETS_COOKIE=${placeholder."goweb/hydra_secrets_cookie"}
    '';
  };
  sops.templates."goweb-provider.env" = {
    restartUnits = [ "docker-goweb-provider.service" ];
    content = ''
      GOWEB_DATABASE_URL=postgres://goweb_provider:${
        placeholder."goweb/provider_db_password"
      }@127.0.0.1:5432/goweb_provider?sslmode=disable
      GOWEB_SESSION_SECRET=${placeholder."goweb/provider_session_secret"}
      GOWEB_RESEND_API_KEY=${placeholder.resend_api_key}
    '';
  };

  services.goweb = {
    # Built by GitHub Actions on every push to goweb's master; tags are sha-<commit>.
    image = "ghcr.io/tewecske/goweb:sha-682743f50a00649309691b5883ca727ac81d2b9a";
    # The OpenID Connect issuer. Changing it invalidates every account mapping in the apps.
    issuerUrl = "https://sso.200iq.link";
    providerUrl = "https://auth.200iq.link";
    mailFrom = "no-reply@200iq.link";

    database.manage = true;
    hydra = {
      enable = true;
      environmentFile = templates."goweb-hydra.env".path;
      databasePasswordFile = secret "goweb/hydra_db_password";
    };
    provider = {
      enable = true;
      environmentFile = templates."goweb-provider.env".path;
      databasePasswordFile = secret "goweb/provider_db_password";
    };
  };
}
