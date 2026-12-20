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
          # This command keeps everything that is built under `build` at
          # the root of the package. Zig resolves both flags against the
          # current directory, so the command finds the root first.
          build = pkgs.writeShellApplication {
            name = "build";
            runtimeInputs = [ pkgs.zig_0_17 ];
            text = ''
              root=$PWD

              until [ -f "$root/build.zig.zon" ]; do
                if [ -z "$root" ]; then
                  echo "build: no build.zig.zon in $PWD or above it" >&2
                  exit 1
                fi

                root=''${root%/*}
              done

              exec zig build --build-file "$root/build.zig" --prefix "$root/build" --cache-dir "$root/build/cache" "$@"
            '';
          };
        in
        {
          default = pkgs.mkShellNoCC {
            packages = [
              build
              pkgs.nixfmt
              pkgs.zig_0_17
            ];
          };
        }
      );
    };
}
