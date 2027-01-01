# Fragile. One compiler, one package, no libc.

{
  description = "Fragile HTTP server";

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs";
  };

  outputs = { self, nixpkgs }:
  let
    system = "x86_64-linux";
    pkgs = import nixpkgs { inherit system; };

    fragile = pkgs.stdenvNoCC.mkDerivation {
      pname = "fragile";
      version = "unstable-${self.shortRev or "local"}";

      src = ./.;

      nativeBuildInputs = [ pkgs.zig_0_17 ];
      strictDeps = true;

      dontConfigure = true;
      dontStrip = true;

      buildPhase = ''
        runHook preBuild
        export ZIG_GLOBAL_CACHE_DIR="$TMPDIR/zig-global-cache"
        export ZIG_LOCAL_CACHE_DIR="$TMPDIR/zig-local-cache"
        zig build -Doptimize=ReleaseFast -Dcpu=baseline
        runHook postBuild
      '';

      doCheck = true;
      checkPhase = ''
        runHook preCheck
        zig build test --summary all -Dcpu=baseline
        runHook postCheck
      '';

      installPhase = ''
        runHook preInstall
        install -Dm755 zig-out/bin/fragile "$out/bin/fragile"
        mkdir -p "$out/share/fragile"
        cp -R public "$out/share/fragile/"
        runHook postInstall
      '';

      meta = {
        description = "Strict HTTP/1.1 server at the kernel boundary";
        homepage = "https://github.com/keix/fragile";
        license = pkgs.lib.licenses.mit;
        mainProgram = "fragile";
        platforms = [ system ];
      };
    };
  in {
    packages.${system} = {
      inherit fragile;
      default = fragile;
    };

    checks.${system}.package = fragile;

    devShells.${system}.default = pkgs.mkShell {
      buildInputs = [
        pkgs.zig_0_17   # Zig 0.17.x fixed
        pkgs.wrk        # load testing
        pkgs.netcat     # raw TCP (nc)
        pkgs.jq         # JSON / log processing
        pkgs.curl       # HTTP smoke tests
      ];
    };
  };
}
