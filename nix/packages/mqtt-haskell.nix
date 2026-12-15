{ mkDerivation, async, attoparsec, attoparsec-binary, base
, bytestring, containers, criterion, data-default, deepseq
, directory, fetchgit, hashable, hedgehog, lib, mtl, nanotime
, network, process, safe-exceptions, stm, tasty, tasty-hedgehog
, template-haskell, text, time, transformers
}:
mkDerivation {
  pname = "mqtt-haskell";
  version = "1.0.0";
  src = fetchgit {
    url = "https://github.com/riz0id/mqtt-haskell.git";
    sha256 = "08m6wggwv8sp2441b7k2qbh2k2fsk8bp9sph52v8mg08p149a1iy";
    rev = "1c4406128ddcfec1e590d7357f9205763ea8cbe0";
    fetchSubmodules = true;
  };
  libraryHaskellDepends = [
    async attoparsec attoparsec-binary base bytestring containers
    data-default deepseq hashable mtl nanotime network safe-exceptions
    stm template-haskell text time transformers
  ];
  testHaskellDepends = [
    base bytestring containers data-default deepseq directory hashable
    hedgehog nanotime process stm tasty tasty-hedgehog template-haskell
    text
  ];
  benchmarkHaskellDepends = [
    async base bytestring criterion data-default deepseq nanotime text
  ];
  description = "A Haskell library for the MQTT 3.1.1 and 5.0 protocols";
  license = lib.meta.getLicenseFromSpdxId "BSD-3-Clause";
}
