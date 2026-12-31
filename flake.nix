{
  inputs = {
    nixpkgs.url = "github:nixos/nixpkgs/nixos-unstable";
    flake-parts.follows = "baskingspot/flake-parts";
    baskingspot = {
      url = "github:baskingspot/nix";
      inputs.nixpkgs.follows = "nixpkgs";
    };
  };

  outputs =
    inputs@{ flake-parts, ... }:
    flake-parts.lib.mkFlake { inherit inputs; } {
      # imports and inputsFrom below mirror each other. The toolchain is picked
      # once, from build.zig.zon: the floor names the release line, and the
      # newest patch in it is the compiler. A template is copied before `zig
      # init` writes the manifest, so `fallback` is the line to start from.
      imports = with inputs.baskingspot.flakeModules; [
        base
        shed
        docs
        (zig.fromBuildZon {
          file = ./build.zig.zon;
          fallback = "0.17";
        })
      ];

      perSystem =
        { pkgs, config, ... }:
        {
          devShells.default = pkgs.mkShell {
            inputsFrom = [
              config.devShells.base
              config.devShells.shed
              config.devShells.docs
              config.devShells.zig
            ];

            # Project-specific tools.
            packages = with pkgs; [
              # Differential oracles for tools/check_differential.py, never
              # linked into the library. cmark is 0.31.2 and cmark-gfm is
              # 0.29.0.gfm.13, the same lines as the two specs.
              cmark
              cmark-gfm
              # commonmark.js 0.31.2 runs under node as the core tiebreaker
              # in tools/check_differential.py, kept to the dev shell.
              nodejs
            ];
          };
        };
    };
}
