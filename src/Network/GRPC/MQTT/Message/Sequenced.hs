-- |
-- Module      :  Network.GRPC.MQTT.Message.Sequenced
-- Copyright   :  (c) Arista Networks, 2022-2023
-- License     :  Apache License 2.0, see COPYING
--
-- Stability   :  stable
-- Portability :  non-portable (GHC extensions)
--
-- The wire format of 'Sequenced' messages: a serialized message together with
-- its sequence number among the messages published to one topic.
--
-- The sequence number is part of the MQTT payload, and not an MQTT property,
-- so that it reaches the subscriber whatever version of MQTT the publisher,
-- the broker or the subscriber uses. MQTT 3.1.1 has no properties.
--
-- A 'Sequenced' message is decoded in two stages. 'wireUnwrapSequenced' reads
-- only the sequence number, which is all that is needed to put the message in
-- order, for instance in a 'Control.Concurrent.TOrderedQueue.TOrderedQueue'.
-- The message itself is decoded later, by whatever reads it in order:
--
-- > traverse wireUnwrapPacket (wireUnwrapSequenced bytes)
--
-- @since 2.0.0
module Network.GRPC.MQTT.Message.Sequenced
  ( -- * Sequenced
    Sequenced (Sequenced, idx, val),
    SequenceId (Unordered, SequenceId),

    -- * Wire Encoding
    wireWrapSequenced,
    wireBuildSequenceId,
    maxSequenceSize,

    -- * Wire Decoding
    wireUnwrapSequenced,
    wireParseSequenceId,
  )
where

--------------------------------------------------------------------------------

import Control.Concurrent.TOrderedQueue
  ( SequenceId (SequenceId, Unordered),
    Sequenced (Sequenced, idx, val),
  )

import Proto3.Wire (FieldNumber)
import Proto3.Wire.Decode (Parser, RawMessage)
import Proto3.Wire.Decode qualified as Decode
import Proto3.Wire.Encode (MessageBuilder)
import Proto3.Wire.Encode qualified as Encode

import Relude

-- Sequenced - Wire Format -------------------------------------------------------

-- | The field of a 'Sequenced' message that holds its sequence number, as a
-- @uint64@. The wrapped message must not use this field itself.
--
-- 'Network.GRPC.MQTT.Message.Packet.Packet' uses fields 1 to 3.
sequenceField :: FieldNumber
sequenceField = 4

-- Sequenced - Wire Format - Encoding --------------------------------------------

-- | Encodes a serialized message with its sequence number.
--
-- The encoding is the message itself, followed by the sequence number as one
-- more field of the message. So a reader that does not know of sequence
-- numbers, such as grpc-mqtt 1.x, decodes the message as if it were not
-- wrapped. An 'Unordered' message is left as it is.
--
-- This adds at most 'maxSequenceSize' bytes to the message.
--
-- @since 2.0.0
wireWrapSequenced :: Sequenced ByteString -> ByteString
wireWrapSequenced (Sequenced sid message) =
  message <> toStrict (Encode.toLazyByteString (wireBuildSequenceId sid))

-- | 'MessageBuilder' for the sequence number field. Empty for 'Unordered'.
--
-- @since 2.0.0
wireBuildSequenceId :: SequenceId -> MessageBuilder
wireBuildSequenceId = \case
  Unordered -> mempty
  SequenceId index -> Encode.uint64 sequenceField (fromIntegral index)

-- | The most bytes that 'wireWrapSequenced' adds to a message: one for the
-- field's tag and ten for the largest @uint64@ as a varint.
--
-- @since 2.0.0
maxSequenceSize :: Word32
maxSequenceSize = 11

-- Sequenced - Wire Format - Decoding --------------------------------------------

-- | The first stage of decoding a 'Sequenced' message: reads its sequence
-- number, and leaves the wrapped message serialized.
--
-- The message is 'Unordered' if it has no sequence number, or the bytes are
-- not a serialized message at all. Decoding the wrapped message, the second
-- stage, reports the latter.
--
-- @since 2.0.0
wireUnwrapSequenced :: ByteString -> Sequenced ByteString
wireUnwrapSequenced bytes =
  Sequenced (fromRight Unordered (Decode.parse wireParseSequenceId bytes)) bytes

-- | Parses the sequence number field of a serialized message.
--
-- @since 2.0.0
wireParseSequenceId :: Parser RawMessage SequenceId
wireParseSequenceId =
  Decode.at (Decode.one (SequenceId . fromIntegral <$> Decode.uint64) Unordered) sequenceField
