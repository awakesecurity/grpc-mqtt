{ mkDerivation, async, attoparsec, attoparsec-binary, base
, bytestring, containers, data-default, directory, fetchgit
, hashable, hedgehog, lib, mtl, nanotime, network, process
, safe-exceptions, stm, tasty, tasty-hedgehog, template-haskell
, text, time, transformers
}:
mkDerivation {
  pname = "mqtt-haskell";
  version = "0.1.0.0";
  src = fetchgit {
    url = "https://github.com/riz0id/mqtt-haskell.git";
    sha256 = "0qcjja1rr7yl794yv2psa2rxm4ldzm1mpn8sx92cai30nb7pgl68";
    rev = "c38fa571cc7a17a6a99a8bf0426173dc3ac2e0ec";
    fetchSubmodules = true;
  };
  libraryHaskellDepends = [
    async attoparsec attoparsec-binary base bytestring containers
    data-default hashable mtl nanotime network safe-exceptions stm
    template-haskell text time transformers
  ];
  testHaskellDepends = [
    base bytestring containers data-default directory hashable hedgehog
    nanotime process stm tasty tasty-hedgehog text
  ];
  benchmarkHaskellDepends = [ base ];
  description = "A Haskell library for the MQTT 3.1.1 and 5.0 protocols";
  license = lib.meta.getLicenseFromSpdxId "BSD-3-Clause";
}
