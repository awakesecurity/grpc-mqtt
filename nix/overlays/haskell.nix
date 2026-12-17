{ gitignore, ghc }:

final: prev: {
  haskell = prev.haskell // {
    packages = prev.haskell.packages // {
      "${ghc}" = prev.haskell.packages."${ghc}".override (old: {
        overrides = prev.lib.foldr prev.lib.composeExtensions (old.overrides or (_: _: { })) [
          (hfinal: hprev: {
            # The test suite needs a running mosquitto broker.
            mqtt-haskell = final.haskell.lib.dontCheck (hfinal.callPackage ../packages/mqtt-haskell.nix { });

            proto3-wire = final.haskell.lib.dontCheck (hfinal.callPackage ../packages/proto3-wire.nix  { });
            proto3-suite = final.lib.pipe (hfinal.callPackage ../packages/proto3-suite.nix { }) [
              final.haskell.lib.dontCheck
              final.haskell.lib.doJailbreak
              # The swagger2 bound sits inside `if flag(swagger)`, which
              # doJailbreak does not relax; grpc-mqtt does not need swagger.
              (drv: final.haskell.lib.disableCabalFlag drv "swagger")
            ];

            grpc-haskell = final.lib.pipe (hfinal.callPackage ../packages/grpc-haskell.nix { }) [
              final.haskell.lib.dontCheck
            ];
            grpc-haskell-core = final.lib.pipe (hfinal.callPackage ../packages/grpc-haskell-core.nix { gpr = final.grpc; }) [
              final.haskell.lib.dontCheck
            ];
          })
          (hfinal: _: {
            grpc-mqtt = (hfinal.callCabal2nix "grpc-mqtt" (gitignore.lib.gitignoreSource ../..) { }).overrideAttrs (old: {
              buildInputs = (old.buildInputs or []) ++ [ final.mosquitto ];

              # The tests require a running mosquitto server
              preCheck = "bash ./scripts/host-mosquitto.sh -d &";
              postCheck = "xargs --arg-file=test-files/mqtt-broker.pid kill";
            });
          })
        ];
      });
    };
  };

  grpc-mqtt = final.haskell.packages.${ghc}.grpc-mqtt;

  grpc-mqtt-dev-shell =
    let
      hsPkgs = final.haskell.packages.${ghc};
    in
      hsPkgs.shellFor {
        name = "grpc-mqtt";

        buildInputs = [
          final.cabal-install
          final.grpc
          final.haskell-language-server
          final.hlint
          final.mosquitto
          hsPkgs.hp2pretty
          hsPkgs.proto3-suite
        ];

        packages = pkgs: [pkgs.grpc-mqtt];
      };
}
