{
  forge-lib,
  lib,
  pkgs,
  config,
  ...
}:
let
  app = config.apps.tuwunel;
  endpoint = app.services.components.tuwunel.endpoints.web;

  inherit (app.parameters)
    port
    serverName
    registration
    ;

  # The default registration token (in containers, in the NixOS VM and in tests).
  registrationToken = app.services.components.tuwunel.secrets.registration-token.value;

  url = "http://localhost:${toString endpoint.forwardedPort}";

  tuwunel = pkgs.pkgsOriginal.matrix-tuwunel;

  stateDir = "/var/lib/tuwunel";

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
      The Matrix client-server API is available on [${url}](${url}) (host port `${toString endpoint.forwardedPort}`).
      Tuwunel does not have a web interface. Use a Matrix client, for example Element, and set the homeserver address to `${url}`.

      To make an account, register in the client with the registration token `${registrationToken}`.
      NixOS deployments generate a random registration token on first boot, see the `registration-token` secret of the `tuwunel` service component.
      The first account that registers gets administrator permissions.
      The user IDs have the server name `${serverName}`, for example `@alice:${serverName}`.

      This configuration is for evaluation only. It uses plain HTTP, thus the server cannot federate with other servers.
      Before you use Tuwunel in production, change the `serverName` parameter before the first start, and put a reverse proxy with TLS in front of Tuwunel.
      Other servers find the server with the `/.well-known/matrix/server` path of the server name, or on port 8448.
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
        description = "Port of the Matrix client-server and federation API.";
      };
      serverName = {
        value = "localhost";
        description = "Server name of the homeserver. It is part of the user and room IDs, for example `@alice:localhost`. Do not change it after the first start.";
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
        endpoints.web.port = port;
      };

      runtimes = {
        container.enable = true;
        nixos.enable = true;
      };
    };

    test.services.script = ''
      curl="curl --retry 60 --retry-max-time 300 --retry-all-errors --fail --silent --show-error"
      jq=${lib.getExe pkgs.jq}
      base=http://localhost:${toString port}/_matrix/client/v3

      curl --retry 60 --retry-max-time 300 --retry-all-errors --fail \
        http://localhost:${toString port}/_matrix/client/versions | grep '"versions"' >/dev/null

      # Register an account with the registration token.
      # The first request starts the interactive authentication and gives a session ID.
      account='"username": "alice", "password": "alice-test-password"'
      session=$(curl --silent $base/register -d "{$account}" | $jq -r .session)

      # Registration with an incorrect token fails.
      if curl --fail --silent $base/register -d "{$account, \"auth\": {\"type\": \"m.login.registration_token\", \"token\": \"incorrect-token\", \"session\": \"$session\"}}"; then
        exit 1
      fi

      $curl $base/register -d "{$account, \"auth\": {\"type\": \"m.login.registration_token\", \"token\": \"${registrationToken}\", \"session\": \"$session\"}}" \
        | $jq -e '.user_id == "@alice:${serverName}"' >/dev/null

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
    '';
  };
}
