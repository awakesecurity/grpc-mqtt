{-# LANGUAGE MagicHash #-}
{-# LANGUAGE TemplateHaskell #-}
{-# LANGUAGE ViewPatterns #-}

-- |
-- Module      :  Network.GRPC.MQTT.Message.Packet
-- Copyright   :  (c) Arista Networks, 2022-2023
-- License     :  Apache License 2.0, see COPYING
--
-- Stability   :  stable
-- Portability :  non-portable (GHC extensions)
--
-- This module exports definitions for the 'Packet' message type.
--
-- @since 1.0.0
module Network.GRPC.MQTT.Message.Packet
  ( -- * Packet
    Packet (Packet, payload, position, npackets),

    -- * Wire Encoding
    wireWrapPacket,
    wireWrapPacket',
    wireBuildPacket,

    -- * Wire Decoding
    wireUnwrapPacket,
    wireParsePacket,

    -- * Packet Readers
    makePacketReader,

    -- * Packet Senders
    PacketSizeError (PacketSizeError),
    isValidPacketSize,
    minPacketSize,
    maxPacketSize,
    makePacketSender,

    -- * Query
    isLastPacket,
  )
where

--------------------------------------------------------------------------------

import Control.Concurrent (getNumCapabilities)

import Control.Concurrent.TOrderedQueue
  ( TOrderedQueue,
    readTOrderedQueue,
  )

import Control.Monad.Except (MonadError, liftEither)

import Data.ByteString qualified as ByteString
import Data.Data (Data)
import Data.Map.Strict qualified as Map

import Proto3.Wire.Decode (ParseError, Parser, RawMessage)
import Proto3.Wire.Decode qualified as Decode
import Proto3.Wire.Encode (MessageBuilder)
import Proto3.Wire.Encode qualified as Encode

import Relude

import Text.Printf qualified as Text

import Control.Concurrent.STM (check)
import Data.Bits (Bits)
import UnliftIO (MonadUnliftIO, throwIO)
import UnliftIO.Async (race_, replicateConcurrently_)
import UnliftIO.Concurrent (threadDelay)

-- Packet ----------------------------------------------------------------------

-- | 'Packet' is a MQTT packet.
--
-- @since 1.0.0
data Packet msg = Packet
  { -- | 'payload' is the packets payload. For a @'Packet' 'ByteString'@, this
    -- is typically a serialized protobuf message.
    payload :: msg
  , -- | 'position' is an index referring to a packets location within a stream
    -- of packets. A packets 'position' should always be strictly less than the
    -- value for 'npackets'.
    position :: {-# UNPACK #-} !Word32
  , -- | 'npackets' is the number of packets expected in this packets stream.
    -- The last or terminal packet within a stream of packets should always
    -- have a 'position' equal to @'npackets' - 1@.
    npackets :: {-# UNPACK #-} !Word32
  }
  deriving stock (Data, Eq, Generic, Ord, Show)

-- Packet - Wire Format - Encoding ----------------------------------------------

-- | Encodes 'Packet' message in the wire binary format.
--
-- @since 1.0.0
wireWrapPacket :: Packet ByteString -> LByteString
wireWrapPacket = Encode.toLazyByteString . wireBuildPacket
{-# INLINE wireWrapPacket #-}

-- | Like 'wireWrapPacket', but the resulting 'ByteString' is strict.
--
-- @since 1.0.0
wireWrapPacket' :: Packet ByteString -> ByteString
wireWrapPacket' = toStrict . wireWrapPacket
{-# INLINE wireWrapPacket' #-}

-- | 'MessageBuilder' combinator capable of serializing a 'Packet' message.
--
-- @since 1.0.0
wireBuildPacket :: Packet ByteString -> MessageBuilder
wireBuildPacket (Packet bxs i n) =
  Encode.byteString 1 bxs
    <> Encode.fixed32 2 i
    <> Encode.fixed32 3 n
{-# INLINE wireBuildPacket #-}

-- Packet - Wire Format - Decoding ----------------------------------------------

-- | Parses a 'ByteString' encoding 'Packet' in the wire binary format.
--
-- @since 1.0.0
wireUnwrapPacket ::
  MonadError ParseError m =>
  ByteString ->
  m (Packet ByteString)
wireUnwrapPacket bxs = liftEither (Decode.parse wireParsePacket bxs)
{-# INLINE wireUnwrapPacket #-}

-- | Parses a serialized 'Packet' message.
--
-- @since 1.0.0
wireParsePacket :: Parser RawMessage (Packet ByteString)
wireParsePacket =
  Packet
    <$> Decode.at (Decode.one Decode.byteString ByteString.empty) 1
    <*> Decode.at (Decode.one Decode.fixed32 0) 2
    <*> Decode.at (Decode.one Decode.fixed32 1) 3
{-# INLINE wireParsePacket #-}

-- Packet - Packet Readers ----------------------------------------------------

-- | Construct an action that reads serialized packets out of a 'TOrderedQueue'
-- to produce the original unpacketized 'ByteString' reconstructed from each
-- packet payload.
--
-- Packets may arrive in any order. The number of packets to wait for is taken
-- from the first packet read, and if a 'position' arrives more than once, its
-- first copy is kept. The payloads are joined in 'position' order.
--
-- @since 1.0.0
makePacketReader ::
  forall m.
  (MonadIO m, MonadError ParseError m) =>
  TOrderedQueue ByteString ->
  m ByteString
makePacketReader queue = loop Nothing Map.empty
  where
    -- @total@ is the packet count from the first packet read, and @parts@
    -- holds each payload read so far by its 'position'.
    loop :: Maybe Word32 -> Map Word32 ByteString -> m ByteString
    loop total parts
      | Just n <- total, fromIntegral (Map.size parts) >= n =
          pure (ByteString.concat (Map.elems parts))
      | otherwise = do
          packet <- wireUnwrapPacket =<< liftIO (atomically (readTOrderedQueue queue))
          loop
            (total <|> Just (npackets packet))
            (Map.insertWith (\_new old -> old) (position packet) (payload packet) parts)

-- Packet - Packet Senders -----------------------------------------------------

newtype PacketSizeError = PacketSizeError
  {getPacketSizeError :: Integer}
  deriving stock (Data, Eq, Generic, Ord, Show)

-- | @since 1.0.0
instance Exception PacketSizeError where
  displayException exn =
    Text.printf
      "%s: maximum packet payload size must be between %d and %d bytes."
      (show exn :: String)
      minPacketSize
      maxPacketSize
  {-# INLINE displayException #-}

-- | The predicate 'isValidPacketSize' tests if the 'Word32' can be used as the
-- maximum packet payload size in 'makePacketSender'. This is any 'Word32' value
-- that is:
--
-- * Greater than or equal to 'minPacketSize'.
--
-- * Strictly less than 'maxPacketSize'.
--
-- @since 1.0.0
isValidPacketSize :: Word32 -> Bool
isValidPacketSize x = minPacketSize <= x && x < maxPacketSize

-- | The minimum packet payload size, 16 bytes.
--
-- @since 1.0.0
minPacketSize :: Word32
minPacketSize = 16

-- | The maximum packet payload size, @256mB - 128kB@.
--
-- @since 1.0.0
maxPacketSize :: Word32
maxPacketSize = 256 * 2 ^ (20 :: Int) - 128 * 2 ^ (10 :: Int)

-- | Construct a packetized message sender given the maximum size for each
-- packet payload (in bytes), the wire serialization options, and a MQTT publish
-- function.
--
-- @since 1.0.0
makePacketSender ::
  forall m.
  MonadUnliftIO m =>
  -- | The maximum packet payload size. This must be a 'Word32' value greater
  -- than or equal to 'minPacketSize' and less than 'maxPacketSize'. Otherwise,
  -- a 'PacketSizeError' exception will be thrown.
  Word32 ->
  -- | Optional rate limit for publishing as bytes per second.
  Maybe Natural ->
  (ByteString -> m ()) ->
  ByteString ->
  m ()
makePacketSender packetSizeLimit mRateLimit publish message = do
  unless (isValidPacketSize packetSizeLimit) do
    throwIO (PacketSizeError $ toInteger packetSizeLimit)

  if fromIntegral (ByteString.length message) <= maxPayloadSize
    then do
      -- Perform a single publish on the current thread in case that the
      -- @message@ length is less than the maximum payload size.
      let packet = Packet message 0 1
      publish (wireWrapPacket' packet)
    else do
      jobIds <- newTVarIO 0
      bytesAvailable <- newTVarIO 0

      let produceBytes :: m ()
          produceBytes =
            case mRateLimit of
              Nothing -> forever $ threadDelay maxBound
              Just (naturalToBounded -> rateLimit) -> forever do
                atomically $ modifyTVar' bytesAvailable (+ rateLimit)
                threadDelay 1_000_000

      let publishPackets :: m ()
          publishPackets = do
            caps <- liftIO getNumCapabilities
            replicateConcurrently_ caps $ fix \next -> do
              atomically (takeJobId bytesAvailable jobIds) >>= \case
                Nothing -> pure ()
                Just jobid -> do
                  let packet = makePacket jobid
                  publish (wireWrapPacket' packet)
                  next

      race_ produceBytes publishPackets
  where
    maxPayloadSize :: Word32
    maxPayloadSize = max (packetSizeLimit - minPacketSize) 1

    njobs :: Word32
    njobs = quotInf (fromIntegral $ ByteString.length message) maxPayloadSize

    takeJobId :: TVar Word32 -> TVar Word32 -> STM (Maybe Word32)
    takeJobId bytesAvailable jobs = do
      when (isJust mRateLimit) $ takeBytes bytesAvailable
      jobid <- readTVar jobs
      if jobid < njobs
        then writeTVar jobs (1 + jobid) $> Just jobid
        else pure Nothing

    takeBytes :: TVar Word32 -> STM ()
    takeBytes bytesAvailable = do
      nBytes <- readTVar bytesAvailable
      check $ nBytes >= maxPayloadSize
      modifyTVar' bytesAvailable (subtract maxPayloadSize)

    -- Takes the i-th @size@ length chunk of the 'ByteString' @bytes@.
    sliceBytes :: Word32 -> ByteString
    sliceBytes i = takePayload maxPayloadSize (dropPayload (i * maxPayloadSize) message)

    makePacket :: Word32 -> Packet ByteString
    makePacket jobid = Packet (sliceBytes jobid) jobid njobs

quotInf :: Integral a => a -> a -> a
quotInf x y = quot (x + (y - 1)) y

takePayload :: Word32 -> ByteString -> ByteString
takePayload n = ByteString.take (fromIntegral n)

dropPayload :: Word32 -> ByteString -> ByteString
dropPayload n = ByteString.drop (fromIntegral n)

naturalToBounded :: (Bounded a, Integral a, Bits a) => Natural -> a
naturalToBounded = fromMaybe maxBound . toIntegralSized

-- PacketInfo - Query ----------------------------------------------------------

-- | Predicate on 'PacketInfo' testing if the 'position' is the last position for
-- it's 'npackets'.
--
-- @since 1.0.0
isLastPacket :: Packet a -> Bool
isLastPacket (Packet _ i n) = i == n - 1
