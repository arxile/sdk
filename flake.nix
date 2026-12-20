{
  description = "The core of Arxile";

  inputs = {
    nixpkgs = {
      owner = "NixOS";
      # Only this branch has passed the channel tests and has a populated
      # binary cache.
      ref = "nixpkgs-unstable";
      repo = "nixpkgs";
      type = "github";
    };
  };

  outputs =
    { nixpkgs, ... }:
    let
      inherit (nixpkgs) lib;

      systems = [
        "aarch64-darwin"
        "aarch64-linux"
        "x86_64-linux"
      ];
    in
    {
      devShells = lib.genAttrs systems (
        system:
        let
          pkgs = nixpkgs.legacyPackages.${system};

          # Zig installs into `zig-out` and caches in `.zig-cache` unless a
          # flag says otherwise, and no setting of the build changes that.
          # This command keeps everything that is built under `build`.
          build = pkgs.writeShellApplication {
            name = "build";
            runtimeInputs = [ pkgs.zig_0_17 ];
            text = ''
              exec zig build --prefix build --cache-dir build/cache "$@"
            '';
          };
        in
        {
          default = pkgs.mkShellNoCC {
            packages = [
              build
              pkgs.zig_0_17
            ];
          };
        }
      );

      formatter = lib.genAttrs systems (system: nixpkgs.legacyPackages.${system}.nixfmt-tree);
    };
}
