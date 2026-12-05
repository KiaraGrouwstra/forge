{
  writeShellApplication,
  coreutils,
  gitMinimal,
  gawk,
  gnutar,
  gzip,
  nix,
}:

(writeShellApplication {
  name = "config-schema";
  runtimeInputs = [
    coreutils
    gitMinimal
    gawk
    gnutar
    gzip
    nix
  ];
  text = builtins.readFile ./config-schema.sh;
}).overrideAttrs
  (_: {
    meta.description = "make the JSON Schema of a configuration file from the Go struct of a program";
  })
