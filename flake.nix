{
  description = "phpurs, a PureScript to PHP compiler backend";

  inputs = {
    nixpkgs.url = "github:nixos/nixpkgs/nixpkgs-unstable";

    # Only used by shell.nix for non-flake users.
    flake-compat = {
      url = "github:edolstra/flake-compat";
      flake = false;
    };

    # Canonical PureScript toolchain overlay (purs, spago, purs-tidy,
    # purs-backend-es, purescript-language-server).
    purescript-overlay = {
      url = "github:thomashoneyman/purescript-overlay";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    # Pure `nix build` for spago projects, driven entirely by spago.lock.
    # Registry packages use the integrity hashes recorded in the lock.
    mkSpagoDerivation = {
      url = "github:jeslie0/mkSpagoDerivation";
      inputs.nixpkgs.follows = "nixpkgs";
      inputs.ps-overlay.follows = "purescript-overlay";
    };

    # Keep these source dependencies aligned with tools/check/toolchain.json.
    # Their local Spago paths are replaced with store paths in the sandbox.
    pbo = {
      url = "github:0x000000000000000000001/purescript-backend-optimizer/e844c481738e0acc1bfb48ab75af94ca4cc89cef";
      flake = false;
    };

    mu = {
      url = "github:0x000000000000000000001/mu/b30ef7114fafd6c39be1f984e203472560ad8952";
      flake = false;
    };

    # TAST compiler fork (same revision as gopurs): phpurs emits typed CoreFn.
    purs-tast = {
      url = "github:0x000000000000000000001/purescript/105f5752b39cc0f6c99a40064295338bf57ad223";
      flake = false;
    };
  };

  outputs = { self, nixpkgs, pbo, mu, purs-tast, ... }@inputs:
    let
      supportedSystems = [ "x86_64-linux" "aarch64-linux" "aarch64-darwin" ];

      forAllSystems = nixpkgs.lib.genAttrs supportedSystems;

      nixpkgsFor = forAllSystems (system:
        import nixpkgs {
          inherit system;
          overlays = builtins.attrValues self.overlays;
        });

      # The backend consumes typed CoreFn: use the TAST fork, not upstream.
      pursFor = pkgs: import ./nix/purs-tast.nix { inherit pkgs; src = purs-tast; };
    in
    {
      overlays = {
        purescript = inputs.purescript-overlay.overlays.default;
        spago = inputs.mkSpagoDerivation.overlays.default;
      };

      packages = forAllSystems (system:
        let
          pkgs = nixpkgsFor.${system};
          purs = pursFor pkgs;
          version = "1.2.1";

          phpurs = pkgs.mkSpagoDerivation {
            pname = "phpurs";
            inherit version;
            src = ./.;
            spagoYaml = ./spago.yaml;
            spagoLock = ./spago.lock;

            preBuild = ''
              substituteInPlace spago.yaml spago.lock \
                --replace-fail '../../purescript-backend-optimizer' '${pbo}' \
                --replace-fail '../../mu' '${mu}'
            '';

            # Building the compiler host itself only requires stock purs 0.15.16
            # (prebuilt binary via purescript-overlay), avoiding a GHC build of
            # purs-tast on `nix run` / `nix build`.
            nativeBuildInputs = [
              pkgs.purs-bin.purs-0_15_16
              pkgs.spago-unstable
              pkgs.esbuild
              pkgs.makeWrapper
            ];

            # Bundle with Nix's esbuild without installing npm dependencies.
            buildPhase = ''
              spago build
              ${pkgs.esbuild}/bin/esbuild output/Main/index.js \
                --bundle --platform=node --format=cjs --outfile=phpurs-backend.cjs
            '';

            installPhase = ''
              mkdir -p $out/libexec/phpurs $out/bin
              cp phpurs-backend.cjs $out/libexec/phpurs/phpurs-backend.cjs
              cat > $out/libexec/phpurs/phpurs.js <<'EOF'
              #!/usr/bin/env node
              const crypto = require('node:crypto');
              const fs = require('node:fs');
              const path = require('node:path');
              const bundlePath = path.join(__dirname, 'phpurs-backend.cjs');
              const backend = crypto
                .createHash('sha256')
                .update(fs.readFileSync(bundlePath))
                .digest('hex');
              require(bundlePath).mainWithToolchain({
                phpursVersion: '${version}',
                pboVersion: 'nix-' + backend,
                backend,
                nodeVersion: process.versions.node,
                v8Version: process.versions.v8,
                platform: process.platform,
                arch: process.arch,
              })();
              EOF
              makeWrapper ${pkgs.nodejs-slim}/bin/node $out/bin/phpurs \
                --add-flags "--stack-size=4096 --expose-gc" \
                --add-flags "$out/libexec/phpurs/phpurs.js"
            '';

            meta = {
              description = "PureScript compiler backend targeting PHP";
              homepage = "https://github.com/0x000000000000000000001/phpurs";
              mainProgram = "phpurs";
            };
          };
        in
        {
          inherit phpurs;
          purs-tast = purs;
          default = phpurs;
        });

      apps = forAllSystems (system:
        let
          app = {
            type = "app";
            program = "${self.packages.${system}.default}/bin/phpurs";
            meta.description = "PureScript compiler backend targeting PHP";
          };
        in
        {
          phpurs = app;
          default = app;
        });

      checks = forAllSystems (system:
        let
          pkgs = nixpkgsFor.${system};
        in
        {
          build = self.packages.${system}.default;

          # Exercise CLI flags (--version, --help) and a missing typed CoreFn input.
          smoke = pkgs.runCommand "phpurs-smoke" { } ''
            ${self.packages.${system}.default}/bin/phpurs --version > version.log
            grep -q 'phpurs 1.2.1' version.log
            ${self.packages.${system}.default}/bin/phpurs --help > help.log
            grep -q 'Usage:' help.log
            if ${self.packages.${system}.default}/bin/phpurs --from-corefn --output missing-corefn 2> err.log; then
              echo "expected nonzero exit for missing typed CoreFn input" >&2
              exit 1
            fi
            grep -q 'missing-corefn' err.log
            touch $out
          '';
        });

      devShells = forAllSystems (system:
        let
          pkgs = nixpkgsFor.${system};
          purs = pursFor pkgs;
        in
        {
          default = pkgs.mkShell {
            name = "phpurs";
            packages = [
              # PureScript toolchain
              purs
              pkgs.spago-unstable
              pkgs.purs-backend-es
              pkgs.purs-tidy
              pkgs.purescript-language-server

              # Bundling and running the compiler itself. Full nodejs here on
              # purpose: bin/test invokes `npm run build`, which nodejs-slim
              # does not provide.
              pkgs.esbuild
              pkgs.nodejs

              # Running compiled output and the test suite (needs PHP >= 8.1
              # for Fibers; revolt/event-loop comes in per-project via composer)
              pkgs.php
              pkgs.phpPackages.composer

              pkgs.nixpkgs-fmt
            ];
          };
        });

      formatter = forAllSystems (system: nixpkgsFor.${system}.nixpkgs-fmt);
    };
}
