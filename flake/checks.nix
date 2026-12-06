{
  lib,
  self,
  ...
}:

{
  perSystem =
    {
      config,
      pkgs,
      ...
    }:
    let
      # Removing nested derivations so that `nix-eval-jobs --force-recurse`
      # run by `buildbot-nix` does not re-evaluate them as nested derivations.
      # Explanation: https://github.com/ngi-nix/infra/issues/50#issuecomment-6114094518
      subDrvs = [
        # All packages passthru attributes
        "env"
        "test"
        # All apps passthru attributes
        "container"
        "program"
        "services"
        "nixos"
        "nixosModules"
        "test-programs"
        "test-services-container"
        "test-services-nixos"
        "vm"
      ];

      isRunnable = t: (t.script or "") != "" && !(t.broken or false);

      enabledApps = lib.filterAttrs (_: app: !app.broken && app.enable) config.forge.apps;

      hasAppTests =
        app:
        (
          isRunnable app.test.services
          && (app.services.runtimes.container.enable || app.services.runtimes.nixos.enable)
        )
        || isRunnable app.test.programs;
    in
    {
      checks =
        # Real derivations in config.packages (e.g. apps.${name}, apps.${name}.{program,container,vm}, pkgs.${name}, _forge.*).
        # Top-level sets like `apps` and `pkgs` do not have a `drvPath` attribute, hence filtered out.
        lib.concatMapAttrs (
          packageName: package:
          lib.optionalAttrs (lib.isDerivation package && package ? drvPath) {
            ${packageName} = lib.removeAttrs package subDrvs;
          }
        ) config.packages
        # Package tests
        // lib.concatMapAttrs (
          pkgName: pkg:
          let
            package = config.packages."pkgs.${pkgName}" or null;
          in
          lib.optionalAttrs (package != null && package ? test && lib.isDerivation package.test) {
            "pkgs.${pkgName}.test" = lib.removeAttrs package.test subDrvs;
          }
        ) (lib.filterAttrs (_: pkg: !pkg.broken && pkg.enable && !pkg.test.broken) config.forge.pkgs)
        # App tests (aggregate test linkFarm, only if runnable tests exist)
        // lib.concatMapAttrs (
          appName: app:
          let
            package = config.packages."apps.${appName}" or null;
          in
          lib.optionalAttrs
            (package != null && hasAppTests app && package ? test && lib.isDerivation package.test)
            {
              "apps.${appName}.test" = lib.removeAttrs package.test subDrvs;
            }
        ) (lib.filterAttrs (_: app: !app.broken && app.enable) config.forge.apps)
        # Dev shells
        // lib.concatMapAttrs (
          shellName: shell:
          lib.optionalAttrs (lib.isDerivation shell && shell ? drvPath) {
            "shells.${shellName}" = lib.removeAttrs shell subDrvs;
          }
        ) config.devShells
        # Each `<program>.usage.json` file of a recipe is the JSON of the
        # `<program>.usage.kdl` file next to it.
        // {
          usage-specs =
            let
              specs = lib.filter (file: lib.hasSuffix ".usage.kdl" (toString file)) (
                lib.filesystem.listFilesRecursive ../recipes
              );
            in
            pkgs.runCommand "usage-specs"
              {
                nativeBuildInputs = [
                  pkgs.usage
                  pkgs.jq
                ];
              }
              ''
                ${lib.concatMapStrings (
                  kdl:
                  let
                    json = dirOf kdl + "/${lib.removeSuffix ".kdl" (baseNameOf kdl)}.json";
                  in
                  ''
                    usage generate json --file ${kdl} | jq --sort-keys . > generated.json
                    jq --sort-keys . ${json} > expected.json
                    if ! diff -u expected.json generated.json; then
                      echo "${json} is not the JSON of ${kdl}. Run \`usage generate json --file\` to make it again." >&2
                      exit 1
                    fi
                  ''
                ) specs}
                touch $out
              '';

          # Each `<name>.env.json` file of a recipe is the JSON of the
          # `<name>.env.schema` file next to it.
          env-specs =
            let
              schemas = lib.filter (file: lib.hasSuffix ".env.schema" (toString file)) (
                lib.filesystem.listFilesRecursive ../recipes
              );
            in
            pkgs.runCommand "env-specs"
              {
                nativeBuildInputs = [
                  (pkgs.callPackage ./develop/commands/maintenance/env-spec { })
                  pkgs.jq
                ];
              }
              ''
                ${lib.concatMapStrings (
                  schema:
                  let
                    json = dirOf schema + "/${lib.removeSuffix ".schema" (baseNameOf schema)}.json";
                  in
                  ''
                    install -m 644 ${schema} generated.env.schema
                    env-spec generated.env.schema
                    jq --sort-keys . generated.env.json > generated.json
                    jq --sort-keys . ${json} > expected.json
                    if ! diff -u expected.json generated.json; then
                      echo "${json} is not the JSON of ${schema}. Run \`env-spec\` to make it again." >&2
                      exit 1
                    fi
                  ''
                ) schemas}
                touch $out
              '';

          # Each usage spec and JSON Schema of a recipe records the version of
          # the package that it comes from: a `// ... from the source of
          # <package> <version>.` comment in the KDL file, or the `$comment` of
          # the JSON Schema. The check fails when the package has a different
          # version, because the command line or the configuration file can
          # be different.
          spec-versions =
            let
              files = lib.filter (
                file: lib.hasSuffix ".usage.kdl" (toString file) || lib.hasSuffix ".schema.json" (toString file)
              ) (lib.filesystem.listFilesRecursive ../recipes);

              record =
                file:
                if lib.hasSuffix ".schema.json" (toString file) then
                  (lib.importJSON file)."$comment" or ""
                else
                  lib.findFirst (lib.hasPrefix "//") "" (
                    lib.filter (line: builtins.match ".*from the source of .*" line != null) (
                      lib.splitString "\n" (builtins.readFile file)
                    )
                  );

              problem =
                file:
                let
                  name = lib.removePrefix (toString ../. + "/") (toString file);
                  text = record file;
                  source = builtins.match ".*from the source of ([^ ]+) ([^ ]+)\\." text;
                  command = builtins.match ".*Made by `(.*)` from the source of.*" text;
                  package = lib.elemAt source 0;
                  recorded = lib.elemAt source 1;
                  current = config.packages."pkgs.${package}".version or null;
                  remedy =
                    if command != null then
                      "Run `${lib.head command}` in `${dirOf name}`."
                    else
                      "Compare the file with the source of ${package} ${current}, and change the version in the file.";
                in
                if source == null then
                  [ "${name}: the file does not record the version of its package." ]
                else if current == null then
                  [ "${name}: the package `pkgs.${package}` does not exist." ]
                else
                  lib.optional (recorded != current)
                    "${name}: the file is from ${package} ${recorded}, but the package is ${package} ${current}. ${remedy}";

              problems = lib.concatMap problem files;
            in
            pkgs.runCommand "spec-versions" { } (
              if problems == [ ] then
                "touch $out"
              else
                ''
                  printf '%s\n' ${lib.escapeShellArgs problems} >&2
                  exit 1
                ''
            );

          # The UI writes a changed TOML file of `process.publicConfig` with
          # `fileContent` of `ui/forms/forge-config-form.ts`. For each TOML file,
          # the check writes the unchanged value with `fileContent`, and
          # compares the data of the result with the data of the built file.
          toml-writer =
            let
              files = lib.concatLists (
                lib.mapAttrsToList (
                  appName: app:
                  lib.concatLists (
                    lib.mapAttrsToList (
                      componentName: component:
                      lib.mapAttrsToList (path: file: {
                        name = "${appName}/${componentName}/${path}";
                        value = pkgs.writeText "value.json" (builtins.toJSON file.value);
                        built = component.process.configData.${path}.source;
                      }) (lib.filterAttrs (_: file: file.format == "toml") component.process.publicConfig)
                    ) app.services.components
                  )
                ) enabledApps
              );
            in
            pkgs.runCommand "toml-writer"
              {
                nativeBuildInputs = [
                  pkgs.esbuild
                  pkgs.nodejs
                  pkgs.python3
                ];
              }
              ''
                mkdir src
                cp ${../ui/forms/forge-config-form.ts} src/forge-config-form.ts
                # The check uses no function of the library of the forms.
                echo 'export const mountDeploymentForm = () => {}; export const setTheme = () => {};' > src/index.ts
                cat > src/write.ts <<'EOF'
                import { readFileSync } from "node:fs";
                import { fileContent } from "./forge-config-form";
                process.stdout.write(fileContent("toml", JSON.parse(readFileSync(process.argv[2], "utf8"))));
                EOF
                esbuild --bundle --platform=node --format=esm --log-level=warning src/write.ts --outfile=write.mjs
                ${lib.concatMapStrings (file: ''
                  node write.mjs ${file.value} > written.toml
                  if ! python3 -c 'import sys, tomllib; sys.exit(tomllib.load(open(sys.argv[1], "rb")) != tomllib.load(open(sys.argv[2], "rb")))' written.toml ${file.built}; then
                    echo "${file.name}: the data of the file of \`fileContent\` is not the data of the built file." >&2
                    diff -u ${file.built} written.toml >&2
                    exit 1
                  fi
                '') files}
                touch $out
              '';

          # The UI makes the form of the command line of a service from
          # `process.usageSpec`, and sets the value of the form from
          # `process.argv` with `parseCommandLine` of
          # `ui/forms/forge-config-form.ts`. For each service with a usage
          # spec, the check makes sure that the parser accepts `argv`, and that
          # the arguments that the form writes for the unchanged value have the
          # same value. The label `help` of a container image gets the
          # subcommands of `argv` from `usageSubcommands` of the forge library.
          # The check makes sure that the parser gets the same subcommands, for
          # `argv` of each service and for the arguments in `cases`.
          cli-parser =
            let
              clis = lib.concatLists (
                lib.mapAttrsToList (
                  appName: app:
                  lib.mapAttrsToList
                    (componentName: component: {
                      name = "${appName}/${componentName}";
                      cli = pkgs.writeText "cli.json" (
                        builtins.toJSON {
                          spec = component.process.usageSpec;
                          inherit (component.process) argv;
                          subcommands = self.lib.usageSubcommands component.process.usageSpec.cmd component.process.argv;
                        }
                      );
                    })
                    (
                      lib.filterAttrs (_: component: component.process.usageSpec or null != null) app.services.components
                    )
                ) enabledApps
              );

              flag = long: short: arg: global: {
                long = [ long ];
                short = lib.optional (short != null) short;
                arg = if arg then { name = long; } else null;
                inherit global;
              };
              arg = name: var: {
                inherit name var;
                required = false;
              };
              spec.cmd = {
                flags = [
                  (flag "config" "c" true true)
                  (flag "verbose" "v" false false)
                ];
                args = [ ];
                subcommands = {
                  serve = {
                    aliases = [ "s" ];
                    flags = [ (flag "port" null true false) ];
                    args = [ (arg "dir" false) ];
                    subcommands.now.hidden_aliases = [ "n" ];
                  };
                  run = {
                    args = [ (arg "files" true) ];
                    subcommands.now = { };
                  };
                };
              };
              # Arguments, and the subcommands that they select.
              cases = [
                [ [ "--config" "serve" "serve" ] [ "serve" ] ]
                [ [ "-cserve" "serve" ] [ "serve" ] ]
                [ [ "--config=serve" "-v" "s" "n" ] [ "serve" "now" ] ]
                [ [ "-v" "serve" "--config" "now" "now" ] [ "serve" "now" ] ]
                [ [ "serve" "--port" "now" "now" ] [ "serve" "now" ] ]
                [ [ "serve" "dir" "now" ] [ "serve" ] ]
                [ [ "run" "a" "b" "now" ] [ "run" ] ]
                [ [ "--" "serve" ] [ ] ]
                [ [ "-" "serve" ] [ "serve" ] ]
              ];
              wrongCases = lib.filter (
                case: self.lib.usageSubcommands spec.cmd (lib.head case) != lib.last case
              ) cases;
              caseFile = pkgs.writeText "cases.json" (
                builtins.toJSON (
                  map (case: {
                    inherit spec;
                    argv = lib.head case;
                    subcommands = lib.last case;
                  }) cases
                )
              );
            in
            assert lib.assertMsg (wrongCases == [ ])
              "cli-parser: `usageSubcommands` gives other subcommands for ${builtins.toJSON (map lib.head wrongCases)}.";
            pkgs.runCommand "cli-parser"
              {
                nativeBuildInputs = [
                  pkgs.esbuild
                  pkgs.nodejs
                ];
              }
              ''
                mkdir src
                cp ${../ui/forms/forge-config-form.ts} src/forge-config-form.ts
                # The check uses no function of the library of the forms.
                echo 'export const mountDeploymentForm = () => {}; export const setTheme = () => {};' > src/index.ts
                cat > src/parse.ts <<'EOF'
                import { readFileSync } from "node:fs";
                import { cliArguments, commandLineArguments, commandSchema, parseCommandLine } from "./forge-config-form";
                // The names of the subcommands in a value of the command line.
                const subcommands = (value: unknown): string[] => {
                  const sub = (value as Record<string, unknown> | undefined)?.command as Record<string, unknown> | undefined;
                  if (sub === undefined) return [];
                  const [name, subValue] = Object.entries(sub)[0];
                  return [name, ...subcommands(subValue)];
                };
                const sameSubcommands = (cli: { argv: string[]; subcommands: string[] }, value: unknown): string[] => {
                  const parsed = JSON.stringify(subcommands(value));
                  return parsed === JSON.stringify(cli.subcommands) ? [] : [
                    `''${JSON.stringify(cli.argv)}: the parser gives the subcommands ''${parsed}, but \`usageSubcommands\` gives ''${JSON.stringify(cli.subcommands)}`,
                  ];
                };
                if (process.argv[2] === "--cases") {
                  const problems = JSON.parse(readFileSync(process.argv[3], "utf8")).flatMap((cli: { spec: { cmd: never }; argv: string[]; subcommands: string[] }) =>
                    sameSubcommands(cli, parseCommandLine(cli.spec.cmd, cli.argv).value)
                  );
                  if (problems.length > 0) {
                    console.error(problems.join("\n"));
                    process.exit(1);
                  }
                  process.exit(0);
                }
                const cli = JSON.parse(readFileSync(process.argv[2], "utf8"));
                const parsed = parseCommandLine(cli.spec.cmd, cli.argv);
                const args = commandLineArguments(cli.spec.cmd, parsed.value);
                const problems = [
                  ...sameSubcommands(cli, parsed.value),
                  ...parsed.errors.map((error) => `\`argv\`: ''${error}`),
                  ...parseCommandLine(cli.spec.cmd, args).errors.map((error) => `''${JSON.stringify(args)}: ''${error}`),
                ];
                if (cliArguments({ spec: cli.spec, argv: args }, parsed.value) !== null) {
                  problems.push(`the value of ''${JSON.stringify(args)} is not the value of \`argv\``);
                }
                commandSchema(cli.spec.cmd, parsed.value);
                if (problems.length > 0) {
                  console.error(problems.join("\n"));
                  process.exit(1);
                }
                EOF
                esbuild --bundle --platform=node --format=esm --log-level=warning src/parse.ts --outfile=parse.mjs
                node parse.mjs --cases ${caseFile}
                ${lib.concatMapStrings (cli: ''
                  if ! node parse.mjs ${cli.cli}; then
                    echo "${cli.name}: the form of the command line does not accept \`argv\`." >&2
                    exit 1
                  fi
                '') clis}
                touch $out
              '';

          # The UI makes the form of a configuration file of
          # `process.publicConfig` from its JSON Schema `schema`. For each file
          # with a `format`, the check makes sure that the data of the built
          # file is valid for the schema.
          config-schemas =
            let
              files = lib.concatLists (
                lib.mapAttrsToList (
                  appName: app:
                  lib.concatLists (
                    lib.mapAttrsToList (
                      componentName: component:
                      lib.mapAttrsToList (path: file: {
                        name = "${appName}/${componentName}/${path}";
                        schema = pkgs.writeText "schema.json" (builtins.toJSON file.schema);
                        built = component.process.configData.${path}.source;
                        inherit (file) format;
                      }) (lib.filterAttrs (_: file: file.format != null) component.process.publicConfig)
                    ) app.services.components
                  )
                ) enabledApps
              );
              validate = pkgs.writeText "validate.py" ''
                import datetime, json, sys, tomllib
                import jsonschema, yaml

                name, schema, built, format = sys.argv[1:]

                # TOML and YAML have dates and times. JSON has strings.
                def plain(value):
                    if isinstance(value, dict):
                        return {key: plain(item) for key, item in value.items()}
                    if isinstance(value, list):
                        return [plain(item) for item in value]
                    if isinstance(value, (datetime.date, datetime.time)):
                        return value.isoformat()
                    return value

                with open(built, "rb") as file:
                    data = {"json": json.load, "toml": tomllib.load, "yaml": yaml.safe_load}[format](file)
                with open(schema) as file:
                    schema = json.load(file)
                errors = list(jsonschema.validators.validator_for(schema)(schema).iter_errors(plain(data)))
                for error in errors:
                    path = "/".join(str(part) for part in error.absolute_path)
                    print(f"{name}: /{path}: {error.message}", file=sys.stderr)
                sys.exit(1 if errors else 0)
              '';
            in
            pkgs.runCommand "config-schemas"
              {
                nativeBuildInputs = [
                  (pkgs.python3.withPackages (ps: [
                    ps.jsonschema
                    ps.pyyaml
                  ]))
                ];
              }
              ''
                status=0
                ${lib.concatMapStrings (file: ''
                  python3 ${validate} ${lib.escapeShellArgs [ file.name ]} ${file.schema} ${file.built} ${file.format} || status=1
                '') files}
                if [ "$status" != 0 ]; then
                  echo "The data of a built file is not valid for the JSON Schema of the file in \`process.publicConfig\`." >&2
                  exit 1
                fi
                touch $out
              '';
        };
    };
}
