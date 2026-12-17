-- |
-- Module      :  Network.GRPC.MQTT.RateLimit
-- Copyright   :  (c) Arista Networks, 2022-2023
-- License     :  Apache License 2.0, see COPYING
--
-- Stability   :  stable
-- Portability :  non-portable (GHC extensions)
--
-- A publish rate limiter, shared by every data publish of one MQTT connection.
--
-- Each publish reserves a slot of time proportional to its size. A slot starts
-- at the later of now and the end of the previous slot. An idle limiter
-- therefore grants no burst: the next publish goes out at once, and publishes
-- that follow wait for their own slots.
module Network.GRPC.MQTT.RateLimit
  ( -- * Rate Limiter
    RateLimiter,
    newRateLimiter,
    acquireRateLimit,
  )
where

--------------------------------------------------------------------------------

import Control.Concurrent (threadDelay)

import GHC.Clock (getMonotonicTimeNSec)

import Relude

-- Rate Limiter ----------------------------------------------------------------

-- | A rate limiter that admits bytes at a fixed rate.
--
-- @since 2.0.0
data RateLimiter = RateLimiter
  { -- | The admitted rate in bytes per second.
    rateBytesPerSecond :: Natural
  , -- | The monotonic time, in nanoseconds, at which the next slot starts.
    nextSlotNanos :: TVar Integer
  }

-- | Constructs a 'RateLimiter' admitting the given number of bytes per second.
--
-- The rate must be positive; 'Network.GRPC.MQTT.Core.mqttPublishRateLimit'
-- rejects zero before a limiter is built.
--
-- @since 2.0.0
newRateLimiter :: Natural -> IO RateLimiter
newRateLimiter rate = do
  slot <- newTVarIO 0
  pure (RateLimiter rate slot)

-- | Reserves a slot for the given number of bytes, and waits until the slot
-- starts.
--
-- @since 2.0.0
acquireRateLimit :: RateLimiter -> Int -> IO ()
acquireRateLimit limiter bytes = do
  now <- toInteger <$> getMonotonicTimeNSec
  let cost :: Integer
      cost = toInteger bytes * 1_000_000_000 `quot` toInteger (rateBytesPerSecond limiter)
  start <- atomically do
    next <- readTVar (nextSlotNanos limiter)
    let start :: Integer
        start = max now next
    writeTVar (nextSlotNanos limiter) (start + cost)
    pure start
  when (start > now) do
    threadDelay (fromInteger ((start - now) `quot` 1_000))
