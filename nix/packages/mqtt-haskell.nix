{ mkDerivation, aeson, async, attoparsec, attoparsec-binary, base
, base64-bytestring, bytestring, containers, criterion
, data-default, deepseq, directory, fetchgit, hashable, hedgehog
, lib, mtl, nanotime, network, process, safe-exceptions, scientific
, stm, tasty, tasty-hedgehog, template-haskell, text, time
, transformers
}:
mkDerivation {
  pname = "mqtt-haskell";
  version = "1.0.0";
  src = fetchgit {
    url = "https://github.com/riz0id/mqtt-haskell.git";
    sha256 = "1i39d6vsccpcccx7mn2qmb5xccb19admkl537sg1xnbdnphzlrdn";
    rev = "76a1d5d9bd09888a871efa1315f2cadeb4167009";
    fetchSubmodules = true;
  };
  libraryHaskellDepends = [
    aeson async attoparsec attoparsec-binary base base64-bytestring
    bytestring containers data-default deepseq hashable mtl nanotime
    network safe-exceptions scientific stm template-haskell text time
    transformers
  ];
  testHaskellDepends = [
    aeson base bytestring containers data-default deepseq directory
    hashable hedgehog nanotime process stm tasty tasty-hedgehog
    template-haskell text
  ];
  benchmarkHaskellDepends = [
    async base bytestring criterion data-default deepseq nanotime text
  ];
  description = "A Haskell library for the MQTT 3.1.1 and 5.0 protocols";
  license = lib.meta.getLicenseFromSpdxId "BSD-3-Clause";
}
