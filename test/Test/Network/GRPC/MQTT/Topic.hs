-- | Tests that the MQTT topics, filters and user properties used by
-- grpc-mqtt keep the wire format of grpc-mqtt 1.x, so that old and new peers
-- can talk to each other.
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
import Test.Tasty.HUnit (testCase, (@?=))
import Test.Tasty.Hedgehog (testProperty)

--------------------------------------------------------------------------------

import Control.Exception (try)

import Data.Text qualified as Text

import Network.GRPC.HighLevel (MethodName (MethodName))

import Network.MQTT.Packet.Publish
  ( PublishProperties (propUserProperties),
    defaultPublishProperties,
  )
import Network.MQTT.Topic (matches)

import Relude

--------------------------------------------------------------------------------

import Control.Concurrent.TOrderedQueue (SequenceId (SequenceId, Unordered))

import Network.GRPC.MQTT.Client
  ( ClientTopicError (BadRPCMethodTopicError),
    makeMethodRequestTopic,
  )
import Network.GRPC.MQTT.Core (readIndexFromProperties)
import Network.GRPC.MQTT.RemoteClient.Session
  ( SessionTopic (SessionTopic),
    fromRqtTopic,
  )
import Network.GRPC.MQTT.Topic
  ( TopicLevel (TopicLevel),
    TopicName,
    makeControlFilter,
    makeControlTopic,
    makeRPCMethodTopic,
    makeRequestFilter,
    makeRequestTopic,
    makeResponseTopic,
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
    ]
  where
    sid :: TopicLevel
    sid = TopicLevel "fA6L7xKY6_-qa7k3g3J7DZ-e"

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

--------------------------------------------------------------------------------

genBaseTopic :: Gen TopicName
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
