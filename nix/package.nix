{
  lib,
  callPackage,
  craneLib,
  linkFarm,
  llvmPackages_21,
  python3,
}:

let
  cargoToml = (lib.importTOML ../Cargo.toml).package;
  # The extractor's Python, from nixpkgs instead of downloaded by uv at runtime: works offline.
  # mupdf generates pymupdf's C++ bindings by parsing its headers with libclang's Python bindings. With
  # LLVM 23 (nixpkgs-unstable since 2026-12) that parse no longer finds fz_pixmap's `refs` member and the
  # build fails, so parse with LLVM 21 until nixpkgs fixes mupdf. mupdf runs the parse with the build
  # platform's interpreter (pythonOnBuildForHost), which only carries the override with `self` set.
  # nixpkgs' recipe fits LLVM 23's sources only: 21's bindings ship no pyproject.toml and load libclang
  # differently, so both are supplied here.
  pythonWithClang21 = python3.override {
    self = pythonWithClang21;
    packageOverrides = _: super: {
      clang = (super.clang.override { llvmPackages = llvmPackages_21; }).overridePythonAttrs {
        build-system = [ super.setuptools ];
        postPatch = ''
          cat > pyproject.toml <<'EOF'
          [build-system]
          requires = ["setuptools"]
          build-backend = "setuptools.build_meta"

          [project]
          name = "clang"
          version = "${llvmPackages_21.libclang.version}"

          [tool.setuptools]
          packages = ["clang"]
          EOF
          echo 'Config.set_library_path("${lib.getLib llvmPackages_21.libclang}/lib")' >> clang/cindex.py
        '';
        # The suite tracks LLVM 23's bindings.
        doCheck = false;
      };
    };
  };
  python = pythonWithClang21.withPackages (ps: [ ps.pymupdf4llm ]);
  web = callPackage ./web.nix { };
  common = {
    pname = cargoToml.name;
    inherit (cargoToml) version;
    src = lib.fileset.toSource {
      root = ../.;
      fileset = lib.fileset.unions [
        ../Cargo.toml
        ../Cargo.lock
        ../build.rs
        ../src
        ../tests
      ];
    };
    strictDeps = true;
  };
  # The dependencies alone, from a stub of carrel with its own version left out: built again only when the
  # dependencies change, not with each release. Your Nix store and CI keep them.
  unversioned =
    file: from: to:
    builtins.toFile (baseNameOf file) (
      builtins.replaceStrings [ from ] [ to ] (builtins.readFile file)
    );
  cargoLock =
    unversioned ../Cargo.lock
      ''
        name = "carrel"
        version = "${cargoToml.version}"
      ''
      ''
        name = "carrel"
        version = "0.0.0"
      '';
  stub = linkFarm "carrel-deps-src" [
    {
      name = "Cargo.toml";
      path =
        unversioned ../Cargo.toml
          ''
            version = "${cargoToml.version}"
          ''
          ''
            version = "0.0.0"
          '';
    }
    {
      name = "Cargo.lock";
      path = cargoLock;
    }
    {
      name = "build.rs";
      path = builtins.toFile "build.rs" "fn main() {}";
    }
    {
      name = "src/main.rs";
      path = builtins.toFile "main.rs" "fn main() {}";
    }
    {
      name = "src/lib.rs";
      path = builtins.toFile "lib.rs" "";
    }
  ];
  cargoArtifacts = craneLib.buildDepsOnly (
    removeAttrs common [ "src" ]
    // {
      # Given outright, so nothing is read from a build's output while evaluating.
      dummySrc = stub;
      cargoVendorDir = craneLib.vendorCargoDeps { inherit cargoLock; };
      version = "0.0.0";
    }
  );
in
craneLib.buildPackage (
  common
  // {
    inherit cargoArtifacts;

    # PyMuPDF's command, always available; `auto` still prefers Docling (not included: it brings PyTorch)
    # when it is on PATH, and the config's `extractor` and CARREL_EXTRACTOR override it.
    env.CARREL_DEFAULT_EXTRACTOR = ''${python}/bin/python -I -c "$CARREL_EXTRACT_PY" "$PDF"'';
    # `carrel web`'s UI, built into the binary.
    env.CARREL_WEB_DIST = web;

    passthru = { inherit web cargoArtifacts; };

    # `cargo test` runs the offline tests; the ones needing internet are #[ignore]d.

    meta = {
      inherit (cargoToml) description homepage;
      changelog = "${cargoToml.repository}/blob/main/CHANGELOG.md";
      license = with lib.licenses; [
        mit
        asl20
      ];
      mainProgram = "carrel";
      platforms = lib.platforms.unix;
    };
  }
)
