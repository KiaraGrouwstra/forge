# Configuration files of a service process from modules of the program.
#
# The inputs have the format of a `config-files.nix` file for
# `forge/upstream/pkgs/pkgs-lib/config-files.nix`. Thus, the modules of a
# package in Nixpkgs can give the configuration files of a service.
#
# Each enabled file in `portable.files` is an item of `configData`.
# `configModule.settings` makes the fields of a file public. The option has the
# fields of the file as its value, as the `settings` option of RFC 42.
# `publicConfig` describes the fields. `configModule.schemas` adds a JSON Schema
# of the file from the source of the program, for the fields that the options
# do not declare.
#
# The user of a built container can replace a file with a mount at
# `/config/<path>`. A user interface can use `publicConfig` to make the file.
{
  # Non-module arguments (`lib.modules.importApply`).
  module-schema,
  configFiles,
}:
{ config, lib, ... }:
let
  inherit (lib) mkOption types;

  cfg = config.configModule;

  evaluation = lib.evalModules {
    modules = [ (configFiles cfg.inputs).module ] ++ cfg.modules;
  };

  files = lib.filterAttrs (_: file: file.enable) evaluation.config.portable.files;

  targets = lib.mapAttrsToList (_: file: file.target) files;

  # The schema `upper` with the properties of `lower` that `upper` does not
  # have. The other keywords of `upper` replace the keywords of `lower`.
  mergeSchemas =
    lower: upper:
    lower
    // upper
    // lib.optionalAttrs (lower ? properties || upper ? properties) {
      properties =
        lib.zipAttrsWith
          (
            _: schemas:
            if lib.length schemas == 1 then lib.head schemas else lib.foldl' mergeSchemas { } schemas
          )
          [
            (lower.properties or { })
            (upper.properties or { })
          ];
    };

  toPublic =
    target: path:
    let
      option =
        lib.attrByPath path
          (throw "configuration file `${target}`: the config module has no option `${lib.showOption path}`.")
          evaluation.options;
    in
    lib.throwIfNot (lib.elem target targets)
      "configuration file `${target}`: the config module has no such file in `portable.files`. Files: ${lib.concatStringsSep ", " targets}"
      (
        let
          schema = module-schema.optionsToSchema { value = option; };
          # `attrName` of `module-schema` accepts the keys that Nix code can
          # write without quotes. A configuration file is data, so all strings
          # are valid keys, for example `with`.
          defs = lib.optionalAttrs (schema ? "$defs") {
            "$defs" =
              schema."$defs"
              // lib.optionalAttrs (schema."$defs" ? attrName) { attrName.type = "string"; };
          };
        in
        {
          schema = mergeSchemas (cfg.schemas.${target} or { }) (
            schema.properties.value // lib.intersectAttrs { "$schema" = null; } schema // defs
          );
          value = lib.getAttrFromPath path evaluation.config;
          inherit (config.configData.${target}) format;
          option = path;
        }
      );
in
{
  options = {
    configModule = {
      inputs = mkOption {
        type = types.nullOr (types.attrsOf types.raw);
        default = null;
        description = ''
          Inputs of `configFiles`, as in a `config-files.nix` file. If this is
          not `null`, the modules give `configData`.
        '';
        example = lib.literalExpression "import ./_upstream/config-files.nix";
      };

      modules = mkOption {
        type = types.listOf types.deferredModule;
        default = [ ];
        description = "More modules of the configuration, for example values of the options.";
        example = lib.literalExpression ''
          [ { settings.server.addr = ":''${toString config.app.parameters.port}"; } ]
        '';
      };

      schemas = mkOption {
        type = types.attrsOf (types.attrsOf types.anything);
        default = { };
        description = ''
          JSON Schema of each file in `settings`, from the source of the
          program, without `$ref`. The attribute name is the path of the file.
          The JSON Schema of the option replaces the keywords of this schema,
          and adds to its properties. Thus, the form shows the fields that the
          options do not declare.

          The command `config-schema` of the development shell makes the
          schema of a Go program.
        '';
        example = lib.literalExpression ''{ "config.toml" = lib.importJSON ./config.toml.schema.json; }'';
      };

      settings = mkOption {
        type = types.attrsOf (types.listOf types.str);
        default = { };
        description = ''
          Configuration files that the user of a built service can change.

          The attribute name is the `target` of a file in `portable.files`. The
          value is the attribute path of the option that has the fields of the
          file as its value.
        '';
        example = {
          "config.toml" = [ "settings" ];
        };
      };
    };

    publicConfig = mkOption {
      internal = true;
      readOnly = true;
      type = types.attrsOf types.anything;
      default =
        let
          unknown = lib.attrNames (removeAttrs cfg.schemas (lib.attrNames cfg.settings));
        in
        lib.throwIf (unknown != [ ])
          "configModule.schemas: the files ${lib.concatStringsSep ", " unknown} are not in `configModule.settings`."
          (lib.mapAttrs toPublic cfg.settings);
      description = ''
        Fields of each file in `configModule.settings`: `schema` is the JSON
        Schema of the fields, `value` is the value in the built file, `format`
        is the format of the file, and `option` is the path of the option in
        the config module. The attribute name is the path of the file.
      '';
    };
  };

  config = lib.mkIf (cfg.inputs != null) {
    configData = lib.mapAttrs' (
      _: file:
      lib.nameValuePair file.target {
        path = file.target;
        inherit (file) source;
      }
    ) files;
  };
}
