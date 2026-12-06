{
  lib,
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
                ) (lib.filterAttrs (_: app: !app.broken && app.enable) config.forge.apps)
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
          # same value.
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
                        }
                      );
                    })
                    (
                      lib.filterAttrs (_: component: component.process.usageSpec or null != null) app.services.components
                    )
                ) (lib.filterAttrs (_: app: !app.broken && app.enable) config.forge.apps)
              );
            in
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
                const cli = JSON.parse(readFileSync(process.argv[2], "utf8"));
                const parsed = parseCommandLine(cli.spec.cmd, cli.argv);
                const args = commandLineArguments(cli.spec.cmd, parsed.value);
                const problems = [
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
                ${lib.concatMapStrings (cli: ''
                  if ! node parse.mjs ${cli.cli}; then
                    echo "${cli.name}: the form of the command line does not accept \`argv\`." >&2
                    exit 1
                  fi
                '') clis}
                touch $out
              '';
        };
    };
}
