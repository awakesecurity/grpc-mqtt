-- |
-- Tests for "Network.GRPC.MQTT.RateLimit". The limiter is timed on the
-- monotonic clock, so these tests assert lower bounds only.
module Test.Network.GRPC.MQTT.RateLimit
  ( -- * Test Tree
    tests,
  )
where

--------------------------------------------------------------------------------

import Test.Tasty (TestTree, testGroup)
import Test.Tasty.HUnit (assertBool, testCase)

--------------------------------------------------------------------------------

import Control.Concurrent (threadDelay)

import GHC.Clock (getMonotonicTime)

import Relude

--------------------------------------------------------------------------------

import Network.GRPC.MQTT.RateLimit (acquireRateLimit, newRateLimiter)

--------------------------------------------------------------------------------

tests :: TestTree
tests =
  testGroup
    "Network.GRPC.MQTT.RateLimit"
    [ testCase "RateLimit.SmallMessages" testSmallMessages
    , testCase "RateLimit.NoIdleBurst" testNoIdleBurst
    ]

-- | Five 4000 byte messages at 20000 bytes per second. The first is admitted
-- at once and each of the other four waits 0.2 seconds, so at least 0.8
-- seconds pass. Small messages must be throttled too.
testSmallMessages :: IO ()
testSmallMessages = do
  limiter <- newRateLimiter 20_000
  elapsed <- timed (replicateM_ 5 (acquireRateLimit limiter 4000))
  assertBool ("elapsed " <> show elapsed <> "s, expected at least 0.75s") (elapsed >= 0.75)

-- | After two idle seconds the limiter has no saved-up burst. Three 20000 byte
-- messages at 20000 bytes per second take at least two seconds: the first is
-- admitted at once, and the others wait one second each.
testNoIdleBurst :: IO ()
testNoIdleBurst = do
  limiter <- newRateLimiter 20_000
  threadDelay 2_000_000
  elapsed <- timed (replicateM_ 3 (acquireRateLimit limiter 20_000))
  assertBool ("elapsed " <> show elapsed <> "s, expected at least 1.9s") (elapsed >= 1.9)

timed :: IO () -> IO Double
timed action = do
  start <- getMonotonicTime
  action
  end <- getMonotonicTime
  pure (end - start)
