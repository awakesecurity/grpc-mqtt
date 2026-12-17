-- | Tests that the MQTT topics, filters and user properties used by
-- grpc-mqtt keep the wire format of grpc-mqtt 1.x, so that old and new peers
-- can talk to each other, and tests of what grpc-mqtt adds for MQTT 5.0.
module Test.Network.GRPC.MQTT.Topic
  ( -- * Test Tree
    tests,
  )
where

--------------------------------------------------------------------------------

import Hedgehog (Gen, Property, forAll, property, (===))
import Hedgehog qualified
import Hedgehog.Gen qualified as Gen
import Hedgehog.Range qualified as Range

import Test.Tasty (TestTree, testGroup)
import Test.Tasty.HUnit (assertBool, testCase, (@?=))
import Test.Tasty.Hedgehog (testProperty)

--------------------------------------------------------------------------------

import Control.Exception (try)

import Data.ByteString qualified as ByteString
import Data.Default (def)
import Data.List qualified as List
import Data.Text qualified as Text

import Network.GRPC.HighLevel (MethodName (MethodName))

import Network.MQTT
  ( ConnectOptions (optionsProperties, optionsWill),
    ConnectProperties,
    Message (..),
    MessageExpiryInterval (MessageExpiryInterval, NoMessageExpiryInterval),
    Payload (Payload),
    ProtocolVersion (MQTT311, MQTT50),
    QoS (AtLeastOnce),
    Transport (..),
    WillDelayInterval (WillDelayInterval),
    WillProperties,
  )
import Network.MQTT.Codec (EncodeError (UnsupportedInV311), encodedLength)
import Network.MQTT.Core (PacketId (PacketId))
import Network.MQTT.Packet (Packet (PublishPacket))
import Network.MQTT.Packet.Connect qualified as Connect
import Network.MQTT.Packet.Publish
  ( Publish (Publish),
    PublishProperties (propCorrelationData, propMessageExpiryInterval, propResponseTopic, propUserProperties),
    PublishTopic (Named),
    defaultPublishProperties,
  )
import Network.MQTT.Topic (matches)

import Relude

--------------------------------------------------------------------------------

import Control.Concurrent.TOrderedQueue (SequenceId (SequenceId, Unordered), Sequenced (Sequenced, idx, val))

import Network.GRPC.MQTT.Client
  ( ClientTopicError (BadRPCMethodTopicError),
    makeMethodRequestTopic,
  )
import Network.GRPC.MQTT.Core
  ( MQTTGRPCConfig (connectProps, protocolVersion, will),
    defaultMGConfig,
    effectivePacketLimit,
    expiringAfter,
    publishOverhead,
    readIndexFromProperties,
    readSequenced,
    toConnectOptions,
  )
import Proto3.Wire.Decode (ParseError)

import Network.GRPC.MQTT.Message.Packet
  ( Packet (Packet),
    minPacketSize,
    wireUnwrapPacket,
    wireWrapPacket',
  )
import Network.GRPC.MQTT.Message.Packet qualified as Message
import Network.GRPC.MQTT.Message.Sequenced (maxSequenceSize, wireUnwrapSequenced, wireWrapSequenced)
import Network.GRPC.MQTT.RemoteClient.Session
  ( SessionTopic (SessionTopic),
    fromRqtTopic,
  )
import Network.GRPC.MQTT.Topic
  ( TopicLevel (TopicLevel),
    Topic,
    makeControlFilter,
    makeControlTopic,
    makeRPCMethodTopic,
    makeRequestFilter,
    makeRequestTopic,
    makeResponseTopic,
    makeClientResponseTopic,
    isClientResponseTopic,
    mkTopicName,
    renderTopicFilter,
    renderTopicName,
  )

--------------------------------------------------------------------------------

tests :: TestTree
tests =
  testGroup
    "Network.GRPC.MQTT.Topic"
    [ testGroup
        "Wire format"
        [ testCase "request filter" do
            renderTopicFilter (makeRequestFilter "base/topic") @?= "base/topic/grpc/request/+/+/+"
        , testCase "control filter" do
            renderTopicFilter (makeControlFilter "base/topic") @?= "base/topic/grpc/session/+/control"
        , testCase "response topic" do
            renderTopicName (makeResponseTopic "base/topic" sid) @?= "base/topic/grpc/session/fA6L7xKY6_-qa7k3g3J7DZ-e"
        , testCase "control topic" do
            renderTopicName (makeControlTopic "base/topic" sid) @?= "base/topic/grpc/session/fA6L7xKY6_-qa7k3g3J7DZ-e/control"
        , testCase "request topic" do
            renderTopicName (makeRequestTopic "base/topic" sid (TopicLevel "pkg.Svc") (TopicLevel "Call"))
              @?= "base/topic/grpc/request/fA6L7xKY6_-qa7k3g3J7DZ-e/pkg.Svc/Call"
        , testCase "RPC method topic" do
            renderTopicName (makeRPCMethodTopic (TopicLevel "pkg.Svc") (TopicLevel "Call")) @?= "pkg.Svc/Call"
        , testCase "method request topic" do
            topic <- makeMethodRequestTopic "base/topic" sid (MethodName "/proto.package.ServiceName/MyRPC")
            renderTopicName topic @?= "base/topic/grpc/request/fA6L7xKY6_-qa7k3g3J7DZ-e/proto-package-ServiceName/MyRPC"
        , testCase "invalid method name" do
            result <- try (makeMethodRequestTopic "base" sid (MethodName "/bad/#/topic"))
            void result @?= Left (BadRPCMethodTopicError "/bad/#/topic")
        , testCase "sequence index property" do
            readIndexFromProperties (userProperties [("i", "42")]) @?= SequenceId 42
            readIndexFromProperties (userProperties [("x", "1"), ("i", "7"), ("i", "9")]) @?= SequenceId 7
            readIndexFromProperties (userProperties []) @?= Unordered
            readIndexFromProperties (userProperties [("i", "-1")]) @?= Unordered
            readIndexFromProperties (userProperties [("i", "seven")]) @?= Unordered
        ]
    , testProperty "Request topics round-trip" requestTopicRoundTrip
    , testProperty "Filters match their topics" filtersMatch
    , testProperty "Sequence index round-trip" sequenceIndexRoundTrip
    , testGroup
        "Version 5"
        [ testCase "client response topic" do
            renderTopicName (makeClientResponseTopic "base/topic" sid) @?= "base/topic/grpc/response/fA6L7xKY6_-qa7k3g3J7DZ-e"
            isClientResponseTopic "base/topic" "base/topic/grpc/response/fA6L7xKY6_-qa7k3g3J7DZ-e" @?= True
            isClientResponseTopic "base" "base/topic/grpc/response/fA6L7xKY6_-qa7k3g3J7DZ-e" @?= False
            isClientResponseTopic "base/topic" "other/topic/grpc/response/fA6L7xKY6_-qa7k3g3J7DZ-e" @?= False
            isClientResponseTopic "base/topic" "base/topic/grpc/response" @?= False
            isClientResponseTopic "base/topic" "base/topic/grpc/response/a/b" @?= False
            isClientResponseTopic "base/topic" (makeResponseTopic "base/topic" sid) @?= False
            isClientResponseTopic "base/topic" (makeControlTopic "base/topic" sid) @?= False
        , testCase "message expiry" do
            propMessageExpiryInterval (expiringAfter 30 defaultPublishProperties) @?= MessageExpiryInterval 30
            propMessageExpiryInterval (expiringAfter 0 defaultPublishProperties) @?= NoMessageExpiryInterval
            propMessageExpiryInterval (expiringAfter (-5) defaultPublishProperties) @?= NoMessageExpiryInterval
        , testCase "packet limit" do
            let overhead = publishOverhead "base/topic" defaultPublishProperties
            -- Without a maximum from the broker, the configured limit stands.
            effectivePacketLimit Nothing 128000 "base/topic" defaultPublishProperties @?= 128000
            effectivePacketLimit (Just 1000000) 128000 "base/topic" defaultPublishProperties @?= 128000
            effectivePacketLimit (Just 4096) 128000 "base/topic" defaultPublishProperties @?= 4096 - overhead
            effectivePacketLimit (Just 10) 128000 "base/topic" defaultPublishProperties @?= 0
        , testProperty "Publish overhead bounds the packet" publishOverheadBounds
        , testProperty "Split messages fit the broker's maximum" splitMessagesFit
        ]
    , testGroup
        "Version 3.1.1"
        [ testCase "connect properties" do
            -- The default CONNECT properties are not empty, so they must be
            -- dropped for MQTT 3.1.1, which has none.
            assertBool "the default config has CONNECT properties" (connectProps defaultMGConfig /= def)
            connectPropertiesFor MQTT311 @?= def
            connectPropertiesFor MQTT50 @?= connectProps defaultMGConfig
        , testCase "will properties" do
            -- The Will Message is kept, without its properties.
            fmap messageProperties (willFor MQTT311) @?= Just def
            fmap messagePayload (willFor MQTT311) @?= Just (Payload "gone")
            fmap messageProperties (willFor MQTT50) @?= Just willProperties
        , testCase "sequence index" do
            -- A message of an MQTT 3.1.1 peer has no properties, so its
            -- sequence number is in its payload.
            let packet = wireWrapPacket' (Packet "payload" 0 1)
            readIndexFromProperties defaultPublishProperties @?= Unordered
            let sequenced = wireWrapSequenced (Sequenced (SequenceId 7) packet)
            idx (readSequenced defaultPublishProperties sequenced) @?= SequenceId 7
            -- The payload's sequence number is used before the property's.
            idx (readSequenced (userProperties [("i", "9")]) sequenced) @?= SequenceId 7
            -- A packet of grpc-mqtt 1.x has a sequence number only as a property.
            idx (readSequenced (userProperties [("i", "9")]) packet) @?= SequenceId 9
            idx (readSequenced defaultPublishProperties packet) @?= Unordered
            idx (readSequenced defaultPublishProperties "not a packet") @?= Unordered
            -- An unordered message is published as it is.
            wireWrapSequenced (Sequenced Unordered packet) @?= packet
        , testProperty "Sequence numbers round-trip in the payload" payloadSequenceRoundTrip
        , testProperty "Publish properties are refused" v311RefusesProperties
        ]
    ]
  where
    sid :: TopicLevel
    sid = TopicLevel "fA6L7xKY6_-qa7k3g3J7DZ-e"

    connectPropertiesFor :: ProtocolVersion -> ConnectProperties
    connectPropertiesFor version =
      optionsProperties (toConnectOptions defaultMGConfig{protocolVersion = version} unusedTransport)

    willFor :: ProtocolVersion -> Maybe (Message Topic WillProperties)
    willFor version =
      optionsWill (toConnectOptions defaultMGConfig{protocolVersion = version, will = Just willMessage} unusedTransport)

    willMessage :: Message Topic WillProperties
    willMessage =
      Message
        { messageTopic = "base/topic/will"
        , messagePayload = Payload "gone"
        , messageQoS = AtLeastOnce
        , messageRetain = False
        , messageProperties = willProperties
        }

    willProperties :: WillProperties
    willProperties = def{Connect.propWillDelayInterval = WillDelayInterval 30}

    unusedTransport :: Transport
    unusedTransport =
      Transport
        { transportSend = \_ -> pass
        , transportRecv = \_ -> pure mempty
        , transportClose = pass
        }

    userProperties :: [(Text, Text)] -> PublishProperties
    userProperties props = defaultPublishProperties{propUserProperties = props}

-- | A request topic made by the client parses, on the remote client, into the
-- session ID and the method the client asked for.
requestTopicRoundTrip :: Property
requestTopicRoundTrip = property do
  base <- forAll genBaseTopic
  sessionId <- forAll genSessionId
  (pkg, svc, rpc) <- forAll genMethod

  let qualifiedSvc :: Text
      qualifiedSvc = Text.intercalate "." (pkg ++ [svc])

      methodName :: Text
      methodName = "/" <> qualifiedSvc <> "/" <> rpc

  topic <- Hedgehog.evalIO (makeMethodRequestTopic base (TopicLevel sessionId) (MethodName (encodeUtf8 methodName)))
  fromRqtTopic base topic
    === Just (SessionTopic base (TopicLevel sessionId) (TopicLevel qualifiedSvc) (TopicLevel rpc))

  -- The remote client looks the method up under the name the client used.
  ("/" <> renderTopicName (makeRPCMethodTopic (TopicLevel qualifiedSvc) (TopicLevel rpc))) === methodName

-- | The remote client's filters match the topics that the client publishes to.
filtersMatch :: Property
filtersMatch = property do
  base <- forAll genBaseTopic
  sessionId <- TopicLevel <$> forAll genSessionId
  svc <- TopicLevel <$> forAll genName
  rpc <- TopicLevel <$> forAll genName

  Hedgehog.assert (matches (makeRequestFilter base) (makeRequestTopic base sessionId svc rpc))
  Hedgehog.assert (matches (makeControlFilter base) (makeControlTopic base sessionId))
  Hedgehog.assert (not (matches (makeRequestFilter base) (makeControlTopic base sessionId)))
  Hedgehog.assert (not (matches (makeControlFilter base) (makeResponseTopic base sessionId)))

-- | The "i" user property is the decimal sequence number.
sequenceIndexRoundTrip :: Property
sequenceIndexRoundTrip = property do
  index <- forAll (Gen.integral (Range.linear 0 (10 ^ (30 :: Int))))
  let props = defaultPublishProperties{propUserProperties = [("i", show index)]}
  readIndexFromProperties props === SequenceId index

-- | A sequenced packet is decoded in two stages: the sequence number first,
-- which leaves the packet serialized, and then the packet. The sequence number
-- takes no more than 'maxSequenceSize' bytes, and a reader that does not know
-- of sequence numbers, such as grpc-mqtt 1.x, decodes the packet as it was.
payloadSequenceRoundTrip :: Property
payloadSequenceRoundTrip = property do
  index <- forAll (fromIntegral <$> Gen.choice [Gen.word64 (Range.linear 0 1_000), Gen.word64 Range.linearBounded])
  packet <-
    forAll $
      Packet
        <$> Gen.bytes (Range.linear 0 200)
        <*> Gen.word32 Range.linearBounded
        <*> Gen.word32 Range.linearBounded
  let bytes = wireWrapPacket' packet
  let sequenced = wireWrapSequenced (Sequenced (SequenceId index) bytes)
  Hedgehog.diff (ByteString.length sequenced - ByteString.length bytes) (<=) (fromIntegral maxSequenceSize)

  -- The first stage.
  let staged = wireUnwrapSequenced sequenced
  idx staged === SequenceId index
  val staged === sequenced
  idx (wireUnwrapSequenced bytes) === Unordered
  idx (readSequenced defaultPublishProperties sequenced) === SequenceId index

  -- The second stage.
  decoded <- Hedgehog.evalEither (traverse wireUnwrapPacket staged :: Either ParseError (Sequenced (Message.Packet ByteString)))
  idx decoded === SequenceId index
  val decoded === packet

-- | A PUBLISH is never larger than its payload and 'publishOverhead'.
publishOverheadBounds :: Property
publishOverheadBounds = property do
  topic <- forAll genRequestTopic
  properties <- forAll genRequestProperties
  index <- forAll (Gen.integral (Range.linear 0 (10 ^ (19 :: Int))))
  size <- forAll (Gen.choice [Gen.element payloadSizes, Gen.int (Range.linear 0 300_000)])

  let payload = ByteString.replicate size 0
  encoded <- Hedgehog.evalEither (encodedPublishLength MQTT50 topic (withIndex index properties) payload)
  Hedgehog.diff encoded (<=) (size + fromIntegral (publishOverhead topic properties))
  where
    -- The payload sizes around which the Remaining Length field grows.
    payloadSizes :: [Int]
    payloadSizes = [0, 1, 127, 128, 16_383, 16_384, 2_097_151, 2_097_152]

-- | The largest packet of a message that is split by 'effectivePacketLimit'
-- makes a PUBLISH that is no larger than the broker's Maximum Packet Size.
splitMessagesFit :: Property
splitMessagesFit = property do
  topic <- forAll genRequestTopic
  properties <- forAll genRequestProperties
  index <- forAll (Gen.integral (Range.linear 0 (10 ^ (19 :: Int))))
  serverMax <- forAll (Gen.word32 (Range.linear 256 200_000))
  configured <- forAll (Gen.word32 (Range.linear minPacketSize 300_000))

  let limit = effectivePacketLimit (Just serverMax) configured topic properties
  Hedgehog.diff limit (<=) configured

  -- 'Network.GRPC.MQTT.Message.Packet.makePacketSender' rejects a smaller limit.
  when (limit >= minPacketSize) do
    let chunk = ByteString.replicate (fromIntegral (max (limit - min limit (minPacketSize + maxSequenceSize)) 1)) 0
    let payload = wireWrapSequenced (Sequenced (SequenceId (2 ^ (64 :: Int) - 1)) (wireWrapPacket' (Packet chunk maxBound maxBound)))
    encoded <- Hedgehog.evalEither (encodedPublishLength MQTT50 topic (withIndex index properties) payload)
    Hedgehog.diff encoded (<=) (fromIntegral serverMax)

-- | An MQTT 3.1.1 PUBLISH has nowhere to put properties. One with none is
-- exactly its header, topic, packet identifier and payload. One with any, such
-- as the sequence number that 'Network.GRPC.MQTT.Core.mkSequencedPublish'
-- adds, is refused instead of being sent without them, so properties that
-- reach an MQTT 3.1.1 connection fail the publish.
v311RefusesProperties :: Property
v311RefusesProperties = property do
  topic <- forAll genRequestTopic
  properties <- forAll (Gen.choice [genRequestProperties, withIndex <$> genIndex <*> genRequestProperties])
  size <- forAll (Gen.int (Range.linear 0 20_000))
  Hedgehog.cover 10 "no properties" (properties == defaultPublishProperties)
  Hedgehog.cover 10 "sequence number" (isJust (List.lookup "i" (propUserProperties properties)))

  let encoded = encodedPublishLength MQTT311 topic properties (ByteString.replicate size 0)
  if properties == defaultPublishProperties
    then encoded === Right (v311PublishLength topic size)
    else case encoded of
      Left (UnsupportedInV311 _) -> Hedgehog.success
      _ -> Hedgehog.annotateShow encoded >> Hedgehog.failure
  where
    genIndex :: Gen Integer
    genIndex = Gen.integral (Range.linear 0 (10 ^ (19 :: Int)))

-- | The size in bytes of an MQTT 3.1.1 PUBLISH at QoS 1 with a payload of the
-- given size: the header byte, the Remaining Length, then the topic and the
-- packet identifier, each with two bytes of length or value, and the payload.
v311PublishLength :: Topic -> Int -> Int
v311PublishLength topic size = 1 + remainingLengthSize + remaining
  where
    remaining :: Int
    remaining = 2 + ByteString.length (encodeUtf8 (renderTopicName topic)) + 2 + size

    remainingLengthSize :: Int
    remainingLengthSize
      | remaining < 128 = 1
      | remaining < 16_384 = 2
      | remaining < 2_097_152 = 3
      | otherwise = 4

-- | The size in bytes of the PUBLISH that 'publishOrThrow' sends, or the
-- reason that it cannot be sent with the given version of MQTT.
encodedPublishLength :: ProtocolVersion -> Topic -> PublishProperties -> ByteString -> Either EncodeError Int
encodedPublishLength version topic properties payload =
  encodedLength version (PublishPacket (Publish False (Just (PacketId 1)) message))
  where
    message :: Message PublishTopic PublishProperties
    message =
      Message
        { messageTopic = Named topic
        , messagePayload = Payload payload
        , messageQoS = AtLeastOnce
        , messageRetain = False
        , messageProperties = properties
        }

withIndex :: Integer -> PublishProperties -> PublishProperties
withIndex index properties = properties{propUserProperties = [("i", show index)]}

--------------------------------------------------------------------------------

-- | A request topic, as a client publishes to.
genRequestTopic :: Gen Topic
genRequestTopic =
  makeRequestTopic <$> genBaseTopic <*> (TopicLevel <$> genSessionId) <*> (TopicLevel <$> genName) <*> (TopicLevel <$> genName)

-- | The properties of a request: those of an MQTT 3.1.1 client, which has
-- none, or those of an MQTT 5.0 client.
genRequestProperties :: Gen PublishProperties
genRequestProperties =
  Gen.choice
    [ pure defaultPublishProperties
    , do
        base <- genBaseTopic
        clientLevel <- TopicLevel <$> genSessionId
        sessionId <- genSessionId
        timeout <- Gen.int (Range.linear 0 100_000)
        pure
          ( expiringAfter
              timeout
              defaultPublishProperties
                { propResponseTopic = Just (makeClientResponseTopic base clientLevel)
                , propCorrelationData = Just (encodeUtf8 sessionId)
                }
          )
    ]

genBaseTopic :: Gen Topic
genBaseTopic = do
  levels <- Gen.list (Range.linear 1 3) genName
  maybe Gen.discard pure (rightToMaybe (mkTopicName (Text.intercalate "/" levels)))

-- | A session ID, as 'Crypto.Nonce.nonce128urlT' makes them.
genSessionId :: Gen Text
genSessionId = Gen.text (Range.singleton 24) (Gen.element base64url)
  where
    base64url :: String
    base64url = ['A' .. 'Z'] ++ ['a' .. 'z'] ++ ['0' .. '9'] ++ "-_"

-- | A package (as a list of its components), service name and method name.
genMethod :: Gen ([Text], Text, Text)
genMethod = (,,) <$> Gen.list (Range.linear 0 3) genName <*> genName <*> genName

genName :: Gen Text
genName = Gen.text (Range.linear 1 12) Gen.alphaNum
