{
  forge-lib,
  lib,
  pkgs,
  config,
  ...
}:
let
  app = config.apps.tuwunel;
  inherit (app.services) reverseProxy;
  usageSnippets = forge-lib.snippets.usage app;

  inherit (app.parameters)
    port
    registration
    ;

  # An empty `serverName` parameter gives the public domain of the app.
  # In containers, in the NixOS VM and in tests, the public domain is `localhost`.
  orDomain = domain: if app.parameters.serverName == "" then domain else app.parameters.serverName;
  serverName = orDomain reverseProxy.publicDomain;
  localServerName = orDomain "localhost";

  # The default registration token (in containers, in the NixOS VM and in tests).
  registrationToken = app.services.components.tuwunel.secrets.registration-token.value;

  # Tuwunel is served by the reverse proxy.
  url = reverseProxy.localUrl;

  tuwunel = pkgs.pkgsOriginal.matrix-tuwunel;

  stateDir = "/var/lib/tuwunel";

  # Tuwunel has its own limit for the upload size (`max_request_size`).
  # Send uploads to Tuwunel directly, without a copy in the proxy.
  proxyConfig =
    { config, ... }:
    {
      services.nginx.virtualHosts.${config.forge.apps.tuwunel.reverseProxy.domain}.extraConfig = ''
        client_max_body_size 0;
        proxy_request_buffering off;
      '';
    };

  # Configuration file. It is equivalent to the configuration of the NixOS module `services.matrix-tuwunel`.
  # Environment variables with the `TUWUNEL_` prefix replace the values of this file.
  configFile = (pkgs.formats.toml { }).generate "tuwunel.toml" {
    global = {
      server_name = serverName;
      database_path = stateDir;
      http.listen = {
        address = [ "0.0.0.0" ];
        port = [ port ];
      };
      # Address of the client from the reverse proxy.
      http.ip_source = "rightmost_x_forwarded_for";
      # Clients and other servers find the public address in the `/.well-known/matrix/` files.
      well_known = {
        client = reverseProxy.publicUrl;
        server = "${reverseProxy.publicDomain}:443";
      };
      # The token is in the `TUWUNEL_REGISTRATION__TOKEN` environment variable (secret `registration-token`).
      registration.enable = registration;
    };
  };
in
{
  pkgs.tuwunel = {
    build.builders.identity = {
      enable = true;
      derivation = tuwunel;
    };
  };

  apps.tuwunel = {
    displayName = "Tuwunel";
    description = "Matrix homeserver written in Rust, the successor of conduwuit.";
    longDescription = ''
      Tuwunel is a server for the Matrix protocol, a decentralized and end-to-end encrypted chat network.
      It is a single program with an embedded RocksDB database, thus it does not require other services.
      Tuwunel is the successor of conduwuit, which is a fork of Conduit.
    '';
    categories = with forge-lib.categories; [
      Network
      Chat
    ];
    usage = ''
      The Matrix client-server API is available on [${url}](${url}).
      Tuwunel does not have a web interface. Use a Matrix client, for example Element, and set the homeserver address to `${url}`.

      ${usageSnippets.self-signed-certificate}

      To make an account, register in the client with the registration token `${registrationToken}`.
      NixOS deployments generate a random registration token on first boot, see the `registration-token` secret of the `tuwunel` service component.
      The first account that registers gets administrator permissions.
      The user IDs have the server name `${localServerName}`, for example `@alice:${localServerName}`.

      In NixOS deployments, the server name is the domain of the reverse proxy. To use a different name, set the `serverName` parameter before the first start.
      Other servers find Tuwunel with the `/.well-known/matrix/server` path of the server name. If the server name is not the domain of the reverse proxy, serve this path on the server name too.
      The server cannot federate with other servers when it runs in a container or in the NixOS VM, because its domain is `localhost`.
      Refer to the [Tuwunel documentation](https://matrix-construct.github.io/tuwunel/deploying/generic.html).

      To disable registration, set the `registration` parameter to `false`.
    '';

    links = {
      website = "https://tuwunel.chat";
      source = "https://github.com/matrix-construct/tuwunel";
      docs = "https://matrix-construct.github.io/tuwunel";
    };

    parameters = {
      port = {
        value = 8008;
        description = "Internal port of the Matrix client-server and federation API, served by the reverse proxy.";
      };
      serverName = {
        value = "";
        description = "Server name of the homeserver. It is part of the user and room IDs, for example `@alice:example.org`. If empty, it is the domain of the reverse proxy. Do not change it after the first start.";
      };
      registration = {
        value = true;
        description = "Let new users register an account with the registration token.";
      };
    };

    services = {
      components.tuwunel = {
        process = {
          command = tuwunel;
          argv = [
            "--config"
            "$XDG_CONFIG_HOME/tuwunel.toml"
          ];
          configData."tuwunel.toml" = {
            source = configFile;
            path = "tuwunel.toml";
          };
          # Tuwunel does not start without a CA bundle. The container image does not include a system CA bundle.
          environment.SSL_CERT_FILE = "${pkgs.cacert}/etc/ssl/certs/ca-bundle.crt";
          user = "non-privileged";
          inherit stateDir;
        };
        secrets.registration-token = {
          value = "tuwunel-demo-token";
          description = "Token that new users must give to register an account.";
          # Tuwunel replaces `registration.token` of the configuration file with this variable.
          environment = "TUWUNEL_REGISTRATION__TOKEN";
        };
        healthcheck = {
          enable = true;
          test = [
            (lib.getExe pkgs.curl)
            "--fail"
            "--silent"
            "http://localhost:${toString port}/_matrix/client/versions"
          ];
          # The container image includes only these packages.
          packages = [ pkgs.curl ];
          interval = "5s";
          timeout = "5s";
          startPeriod = "10s";
          retries = 60;
        };
        endpoints.web = {
          inherit port;
          proxy.path = "/";
        };
      };

      runtimes = {
        container = {
          enable = true;
          resources.reverse-proxy.nixosConfig = proxyConfig;
        };
        nixos = {
          enable = true;
          nixosConfig = proxyConfig;
        };
      };
    };

    # Tuwunel refuses uploads if less than 1 GiB of disk space is free.
    test.services.nixosConfig.virtualisation.diskSize = 4096;
    test.services.script = ''
      # Through the reverse proxy, with a self-signed certificate
      curl="curl --insecure --retry 60 --retry-max-time 300 --retry-all-errors --fail --silent --show-error"
      jq=${lib.getExe pkgs.jq}
      url=https://localhost
      # In containers, the public address has the forwarded port.
      if command -v podman >/dev/null; then
        url=${app.services.reverseProxy.localUrl}
      fi
      base=$url/_matrix/client/v3

      $curl $url/_matrix/client/versions | grep '"versions"' >/dev/null

      # Clients and other servers find the public address.
      $curl $url/.well-known/matrix/client | $jq -e --arg url "$url" '."m.homeserver".base_url | rtrimstr("/") == $url' >/dev/null
      $curl $url/.well-known/matrix/server | $jq -e '."m.server" == "localhost:443"' >/dev/null

      # Register an account with the registration token.
      # The first request starts the interactive authentication and gives a session ID.
      account='"username": "alice", "password": "alice-test-password"'
      session=$(curl --insecure --silent $base/register -d "{$account}" | $jq -r .session)

      # Registration with an incorrect token fails.
      if curl --insecure --fail --silent $base/register -d "{$account, \"auth\": {\"type\": \"m.login.registration_token\", \"token\": \"incorrect-token\", \"session\": \"$session\"}}"; then
        exit 1
      fi

      $curl $base/register -d "{$account, \"auth\": {\"type\": \"m.login.registration_token\", \"token\": \"${registrationToken}\", \"session\": \"$session\"}}" \
        | $jq -e '.user_id == "@alice:${localServerName}"' >/dev/null

      # Log in, then send a message to a new room and read it back.
      token=$($curl $base/login -d '{"type": "m.login.password", "identifier": {"type": "m.id.user", "user": "alice"}, "password": "alice-test-password"}' \
        | $jq -r .access_token)
      auth="Authorization: Bearer $token"
      room=$($curl -H "$auth" $base/createRoom -d '{"name": "Test"}' | $jq -r .room_id)
      room=$($jq -rn --arg r "$room" '$r | @uri')
      $curl -H "$auth" -X PUT $base/rooms/$room/send/m.room.message/txn1 \
        -d '{"msgtype": "m.text", "body": "Hello from Forge"}' >/dev/null
      $curl -H "$auth" "$base/rooms/$room/messages?dir=b" \
        | $jq -e '[.chunk[] | select(.type == "m.room.message") | .content.body] | index("Hello from Forge") != null' >/dev/null

      # The proxy accepts an upload that is larger than the nginx default limit of 10 MB.
      head --bytes 15000000 /dev/zero >upload.bin
      $curl -H "$auth" -H "Content-Type: application/octet-stream" --data-binary @upload.bin \
        $url/_matrix/media/v3/upload | $jq -e '.content_uri | startswith("mxc://${localServerName}/")' >/dev/null
    '';
  };
}
