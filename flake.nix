{
  description = "Vector - A lightweight and ultra-fast tool for building observability pipelines";

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";
    flake-parts.url = "github:hercules-ci/flake-parts";
    rust-overlay = {
      url = "github:oxalica/rust-overlay";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    crane.url = "github:ipetkov/crane";
    vector = {
      url = "github:mushrowan/vector/host_metrics_fixes";
      # url = "github:vectordotdev/mushrowan";
      flake = false;
    };
  };

  outputs = inputs @ {
    self,
    nixpkgs,
    flake-parts,
    rust-overlay,
    crane,
    vector,
  }:
    flake-parts.lib.mkFlake {inherit inputs;} {
      systems = ["x86_64-linux" "aarch64-linux" "x86_64-darwin" "aarch64-darwin"];

      perSystem = {
        config,
        self',
        inputs',
        pkgs,
        system,
        ...
      }: let
        overlays = [(import rust-overlay)];
        pkgs = import nixpkgs {
          inherit system overlays;
        };
        vectorSrc = vector;

        rustToolchain = pkgs.rust-bin.stable."1.92.0".default.override {
          extensions = ["rust-src" "rust-analyzer" "clippy"];
        };

        craneLib = (crane.mkLib pkgs).overrideToolchain rustToolchain;

        # Custom source filter that includes .graphql, schema.json (needed by graphql_client
        # macro) and .proto for protobuf
        graphqlFilter = filePath: _type: builtins.match ".*\\.graphql$" filePath != null || builtins.match ".*/schema\\.json$" filePath != null;
        protoFilter = filePath: _type: builtins.match ".*\\.proto$" filePath != null;
        sourceFilter = filePath: type:
          (graphqlFilter filePath type) || (protoFilter filePath type) || (craneLib.filterCargoSources filePath type);

        src = pkgs.lib.cleanSourceWith {
          src = vectorSrc;
          filter = sourceFilter;
        };

        # Tools needed at build time
        nativeBuildInputs = [
          pkgs.clang
          pkgs.cmake
          pkgs.git
          pkgs.perl
          pkgs.pkg-config
          pkgs.protobuf
          pkgs.tcl # Needed for tests
          pkgs.zstd

          pkgs.rustPlatform.bindgenHook # Needed for bindgen
        ];
        # Common build inputs
        buildInputs =
          [
            pkgs.openssl
            pkgs.cyrus_sasl
            pkgs.rdkafka
            pkgs.libkrb5
            pkgs.zstd
            pkgs.lz4
          ]
          ++ pkgs.lib.optionals pkgs.stdenv.hostPlatform.isDarwin [
            pkgs.darwin.apple_sdk.frameworks.Security
            pkgs.darwin.apple_sdk.frameworks.SystemConfiguration
            pkgs.libiconv
          ];

        # Common arguments for crane builds
        commonArgs = {
          inherit src;
          strictDeps = true;

          inherit buildInputs nativeBuildInputs;

          # Enable dynamic linking for using system stuff instead of vendored stuff
          cargoExtraArgs = "--no-default-features --features api,api-client,enrichment-tables,sinks,sources,sources-dnstap,transforms,unix,secrets,rdkafka/gssapi,rdkafka/dynamic-linking";

          # Tell rdkafka-sys to use system librdkafka via pkg-config
          LIBRDKAFKA_SYS_USE_PKG_CONFIG = "1";

          # Avoid constantly rebuilding bindgen
          NIX_OUTPATH_USED_AS_RANDOM_SEED = "aaaaaaaaaa";

            # ZSTD_SYS_USE_PKG_CONFIG = "1";
            # SASL2_SYS_USE_PKG_CONFIG = "1";
            # SASL2_STATIC = "0";

            # SASL2_LIB_DIR = "${pkgs.cyrus_sasl}/lib";
            # SASL2_INCLUDE_DIR = "${pkgs.cyrus_sasl.dev}/include";
            # SASL2_SHARED = "1";

          KRB5_CONFIG = "${pkgs.libkrb5.dev}/bin/krb5-config";
          RUSTFLAGS = "-C link-arg=-L${pkgs.libkrb5}/lib";

          # cflags for krb5/bindgen compatibility
          CFLAGS = "-std=gnu99 -Wno-error=incompatible-pointer-types -Wno-error=int-conversion -Wno-error=implicit-function-declaration";

          # Debugging
          RUST_BACKTRACE = "full";
          CARGO_PROFILE_RELEASE_BUILD_OVERRIDE_DEBUG = true;
        };

        # Build just the cargo dependencies for caching
        cargoArtifacts = craneLib.buildDepsOnly (commonArgs
          // {
            pname = "vector-deps";
            version = "0.53.0";
          });
      in {
        packages = {
          default = craneLib.buildPackage (commonArgs
            // {
              inherit cargoArtifacts;
              pname = "vector";
              version = "0.53.0";

              # Skip tests during nix build (run separately)
              doCheck = false;

              meta = {
                description = "A lightweight and ultra-fast tool for building observability pipelines";
                homepage = "https://vector.dev";
                license = pkgs.lib.licenses.mpl20;
              };
            });

          vector = self'.packages.default;

          # Stream Docker image for testing: nix build .#dockerImage && ./result | docker load
          dockerImage = pkgs.dockerTools.streamLayeredImage {
            name = "vector";
            tag = "dev";
            contents = [
              self'.packages.default
              pkgs.tzdata
              pkgs.dockerTools.binSh
              pkgs.dockerTools.caCertificates
            ];
            config = {
              Entrypoint = ["${self'.packages.default}/bin/vector"];
              Env = [
                # "SSL_CERT_FILE=${pkgs.cacert}/etc/ssl/certs/ca-bundle.crt"
                "TZDIR=${pkgs.tzdata}/share/zoneinfo"
              ];
            };
          };
        };

        checks = {
          # Build the package as a check
          package = self'.packages.default;

          # Run clippy
          clippy = craneLib.cargoClippy (commonArgs
            // {
              inherit cargoArtifacts;
              cargoClippyExtraArgs = "--all-targets -- --deny warnings";
            });

          # Check formatting
          fmt = craneLib.cargoFmt {
            inherit src;
          };
        };

        devShells.default = craneLib.devShell {
          inherit buildInputs;

          packages = [
            rustToolchain
            pkgs.pkg-config
            pkgs.protobuf
            pkgs.cmake
            pkgs.perl
            pkgs.git
            pkgs.cargo-watch
            pkgs.cargo-edit
          ];

          RUST_BACKTRACE = "1";

          shellHook = ''
            echo "Vector development environment loaded"
            echo "Rust version: $(rustc --version)"
          '';
        };
      };
    };
}
