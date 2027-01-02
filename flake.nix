# Fragile development environment.
# Minimal. Reproducible. The compiler is fixed.

{
  description = "Fragile minimal dev environment";

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs";
  };

  outputs = { self, nixpkgs }:
  let
    system = "x86_64-linux";
    pkgs = import nixpkgs { inherit system; };
  in {
    devShells.${system}.default = pkgs.mkShell {
      # One compiler, nothing else. The server and its proof call the kernel
      # directly, so the suites need no nc, curl, wrk or jq.
      buildInputs = [
        pkgs.zig_0_17   # Zig 0.17.x fixed
      ];
    };
  };
}
