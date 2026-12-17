{-# LANGUAGE CPP #-}
{-# LANGUAGE TypeApplications #-}

-- |
module Test.Service
  ( tests,
  )
where

--------------------------------------------------------------------------------

import Test.Tasty (TestTree, after, testGroup)
import Test.Tasty qualified as Test
import Test.Tasty.HUnit (assertFailure, (@?=))

--------------------------------------------------------------------------------

import Control.Concurrent.Async (Async)
import Control.Concurrent.Async qualified as Async
import Control.Concurrent.TOrderedQueue (SequenceId (SequenceId), Sequenced (Sequenced, idx))

import Network.GRPC.MQTT.Message.Packet (Packet (Packet), wireWrapPacket')
import Network.GRPC.MQTT.Message.Sequenced (wireWrapSequenced)
import Control.Exception (bracket, throwIO, try)

import Data.Default (def)
import Data.Sequence qualified as Seq
import GHC.IO.Exception (userError)

import Network.GRPC.HighLevel qualified as GRPC
import Network.GRPC.HighLevel.Client
  ( ClientResult (..),
    MetadataMap,
    StreamRecv,
    StreamSend,
    WritesDone,
  )
import Network.GRPC.HighLevel.Client qualified as GRPC.Client
import Network.GRPC.HighLevel.Generated
  ( GRPCMethodType (BiDiStreaming, ClientStreaming, Normal, ServerStreaming),
    StatusCode (StatusOk),
    withGRPCClient,
  )
import Network.GRPC.Unsafe qualified as GRPC.Unsafe

import Relude hiding (reader)

import Turtle (NominalDiffTime, sleep)

--------------------------------------------------------------------------------

import Test.Suite.Config qualified as Suite
import Test.Suite.Fixture (Fixture)
import Test.Suite.Fixture qualified as Suite

--------------------------------------------------------------------------------

import Network.GRPC.MQTT.Client (MQTTGRPCClient, withMQTTGRPCClient)
import Network.GRPC.MQTT.Client qualified as GRPC.MQTT.Client
import Network.GRPC.MQTT (emptyClientId)
import Network.GRPC.MQTT.Core
  ( MQTTGRPCConfig (..),
    connectMQTT,
    mkSequencedPublish,
    publishOrThrow,
    readSequenced,
    withSubscription,
  )
import Network.GRPC.MQTT.Logging (Logger (Logger), RemoteClientLogger (logger), defaultRemoteClientLogger)
import Network.GRPC.MQTT.Logging qualified as GRPC.MQTT.Logging
import Network.GRPC.MQTT.RemoteClient (runRemoteClient)
import Network.GRPC.MQTT.Topic (TopicLevel (TopicLevel), exactFilter, makeControlFilter)
import Network.MQTT
  ( Message (..),
    Payload (..),
    ProtocolVersion (MQTT311, MQTT50),
    QoS (AtLeastOnce),
    WillDelayInterval (WillDelayInterval),
    WillProperties,
    disconnect,
    receive,
    (</>),
  )
import Network.MQTT.Packet.Connect qualified as Connect
import Network.MQTT.Packet.Publish
  ( PublishProperties (propCorrelationData, propResponseTopic, propUserProperties),
    defaultPublishProperties,
  )
import System.Timeout qualified as System
import Network.GRPC.MQTT.Types
  ( MQTTRequest (MQTTBiDiRequest, MQTTReaderRequest),
    MQTTResult (GRPCResult, MQTTError),
  )
import Network.GRPC.MQTT.Types qualified as GRPC.MQTT

import Test.Proto.Clients (testServiceMqttClient)
import Test.Proto.RemoteClients (testServiceRemoteClientMethodMap)
import Test.Proto.Service (newTestService)

import Data.ByteString qualified as ByteString
import Proto.Message (BiDiRequestReply, OneInt, StreamReply, TwoInts)
import Proto.Message qualified as Message
import Proto.Service
  ( TestService
      ( testServiceBatchBiDiStreamCall,
        testServiceBatchClientStreamCall,
        testServiceBatchServerStreamCall,
        testServiceBiDiStreamCall,
        testServiceClientStreamCall,
        testServiceCompressClientStreamCall,
        testServiceCompressServerStreamCall,
        testServiceServerStreamCall,
        testServicenormalCall
      ),
    testServicecallLongBytes,
  )

import Data.UUID qualified as UUID
import Data.UUID.V4 qualified as UUID

import Data.Map.Strict qualified as Map


--------------------------------------------------------------------------------

-- | The service tests run with the client and the remote client on MQTT 5.0,
-- and again with both on MQTT 3.1.1. An MQTT 5.0 remote client also serves
-- MQTT 3.1.1 clients, which the normal calls are run for.
--
-- No group's name may end another's, see 'scopeOf'.
tests :: TestTree
tests =
  testGroup
    "Service"
    [ withVersions "v5" MQTT50 MQTT50 serviceTrees
    , -- Every group uses the same client IDs, so one runs after another.
      after Test.AllFinish "/Service.v5./" $
        withVersions "v3.1.1" MQTT311 MQTT311 serviceTrees
    , after Test.AllFinish "/Service.v3.1.1./" $
        withVersions "mixed-v3.1.1-client-v5-remote" MQTT311 MQTT50 \scope ->
          [after Test.AllSucceed "MQTT" (testTreeNormal scope)]
    ]
  where
    serviceTrees :: Scope -> [TestTree]
    serviceTrees scope =
      [ after Test.AllSucceed "MQTT" (testTreeNormal scope)
      , after Test.AllSucceed (scope "Normal") (testTreeClientStream scope)
      , after Test.AllSucceed (scope "ClientStream") (testTreeServerStream scope)
      , after Test.AllSucceed (scope "ServerStream") (testTreeBiDiStream scope)
      , after Test.AllSucceed (scope "BiDiStream") (testTreeErrors scope)
      , after Test.AllFinish (scope "Errors") (testTreeCompression scope)
      , after Test.AllFinish (scope "Compressed") testTreeHeartbeat
      , after Test.AllFinish (scope "Heartbeat") testTreeProperties
      ]

    withVersions :: String -> ProtocolVersion -> ProtocolVersion -> (Scope -> [TestTree]) -> TestTree
    withVersions name clientVersion remoteVersion trees =
      Test.localOption (Suite.TestOption @"client-mqtt-version" clientVersion) $
        Test.localOption (Suite.TestOption @"remote-mqtt-version" remoteVersion) $
          testGroup name (trees (scopeOf name))

-- | Narrows an 'after' pattern to the tests of one version group, so that a
-- test only waits for tests that run with the same protocol versions.
type Scope = String -> String

-- | The 'Scope' of the version group with the given name: a pattern for the
-- tests in the group whose path contains the given text.
scopeOf :: String -> Scope
scopeOf name text = "/Service." <> name <> "./ && /" <> text <> "/"

withTestService :: (Async () -> IO a) -> Fixture a
withTestService k = do
  svcOptions <- Suite.askServiceOptions
  -- liftIO (print $ GRPC.optMaxReceiveMessageLength svcOptions)
  liftIO (Async.withAsync (newTestService svcOptions) k)

-- | Interval to wait for the remote client to be fully ready
remoteClientWaitSecs :: NominalDiffTime
remoteClientWaitSecs = 1

withServiceFixture :: (MQTTGRPCConfig -> MQTTGRPCClient -> IO a) -> Fixture a
withServiceFixture k = do
  configGRPC <- Suite.askConfigClientGRPC
  remoteConfig <- Suite.askRemoteConfigMQTT
  clientConfig <- Suite.askClientConfigMQTT
  baseTopic <- asks Suite.testConfigBaseTopic

  withTestService \server -> do
    withGRPCClient configGRPC \client -> do
      methods <- testServiceRemoteClientMethodMap client
      Async.withAsync (runRemoteClient rcLogger remoteConfig baseTopic methods) \remote -> do
        Async.link2 server remote
        sleep remoteClientWaitSecs
        withMQTTGRPCClient logger clientConfig (k clientConfig)
  where
    logger :: Logger
    logger = Logger print GRPC.MQTT.Logging.Silent

    rcLogger :: RemoteClientLogger
    rcLogger = defaultRemoteClientLogger{logger = logger}

--------------------------------------------------------------------------------

testTreeNormal :: Scope -> TestTree
testTreeNormal scope =
  testGroup
    "Normal"
    [ Suite.testFixture "LongBytes" testCallLongBytes
    , after
        Test.AllSucceed
        (scope "LongBytes")
        (Suite.testFixture "Call" testNormalCall)
    ]

testCallLongBytes :: Fixture ()
testCallLongBytes = do
  configGRPC <- Suite.askConfigClientGRPC
  remoteConfig <- Suite.askRemoteConfigMQTT
  clientConfig <- Suite.askClientConfigMQTT
  baseTopic <- asks Suite.testConfigBaseTopic

  withTestService \_ -> do
    withGRPCClient configGRPC \grpcClient -> do
      methods <- testServiceRemoteClientMethodMap grpcClient
      result <- Async.withAsync (runRemoteClient rcLogger remoteConfig baseTopic methods) \_ -> do
        -- A request published before the remote client has subscribed is lost.
        sleep remoteClientWaitSecs
        withMQTTGRPCClient logger clientConfig \client -> do
          -- For uniquely identifying requests to the server.
          uuid <- UUID.nextRandom

          -- NB: 2022-08-02 we discovered a bug with concurrent client
          -- requests that send responses which, when sent back by the
          -- server trigger a GRPCIOTimeout error in some of the clients.
          let msg = Message.OneInt 64
          let rqt = GRPC.MQTT.MQTTNormalRequest msg 300 (GRPC.Client.MetadataMap (Map.fromList [("rqt-uuid", [UUID.toASCIIBytes uuid])]))

          testServicecallLongBytes (testServiceMqttClient client baseTopic) rqt

      liftIO case result of
        GRPCResult (ClientNormalResponse (Message.BytesResponse x) _ms0 _ms1 _stat _details) -> do
          print (ByteString.length x)
        GRPCResult (ClientErrorResponse err) -> do
          assertFailure (show err)
        MQTTError err -> do
          error err
  where
    logger :: Logger
    logger = Logger print GRPC.MQTT.Logging.Silent

    rcLogger :: RemoteClientLogger
    rcLogger = defaultRemoteClientLogger{logger = logger}

testNormalCall :: Fixture ()
testNormalCall = do
  let msg = Message.TwoInts 5 10
  let rqt = GRPC.MQTT.MQTTNormalRequest msg 5 mempty
  rsp <- makeMethodCall testServicenormalCall rqt

  checkNormalResponse msg rsp

--------------------------------------------------------------------------------

testTreeClientStream :: Scope -> TestTree
testTreeClientStream scope =
  testGroup
    "ClientStream"
    [ Suite.testFixture "Test.Service.ClientStream.Unbatched" testClientStreamCall
    , after
        Test.AllSucceed
        (scope "Test.Service.ClientStream.Unbatched")
        (Suite.testFixture "Batched" testBatchClientStreamCall)
    ]

testClientStreamCall :: Fixture ()
testClientStreamCall = do
  let msg = map Message.OneInt [1 .. 5]
  let rqt = GRPC.MQTT.MQTTWriterRequest 5 mempty (clientStreamHandler msg)

  rsp <- makeMethodCall testServiceClientStreamCall rqt

  checkClientStreamResponse msg rsp

testBatchClientStreamCall :: Fixture ()
testBatchClientStreamCall = do
  let msg = map Message.OneInt [1 .. 5]
  let rqt = GRPC.MQTT.MQTTWriterRequest 10 mempty (clientStreamHandler msg)
  rsp <- makeMethodCall testServiceBatchClientStreamCall rqt

  checkClientStreamResponse msg rsp

--------------------------------------------------------------------------------

testTreeServerStream :: Scope -> TestTree
testTreeServerStream scope =
  testGroup
    "ServerStream"
    [ Suite.testFixture "Test.Service.ServerStream.Unbatched" testServerStreamCall
    , after
        Test.AllSucceed
        (scope "Test.Service.ServerStream.Unbatched")
        (Suite.testFixture "Test.Service.ServerBigStream.Unbatched" testServerBigStreamCall)
    , after
        Test.AllSucceed
        (scope "Test.Service.ServerBigStream.Unbatched")
        (Suite.testFixture "Test.Service.ServerStream.Batched" testBatchServerStreamCall)
    ]

testServerStreamCall :: Fixture ()
testServerStreamCall = do
  buffer <- liftIO $ newIORef Seq.empty

  let msg = Message.StreamRequest "Alice" 100
  let rqt = MQTTReaderRequest msg 100 mempty (serverStreamHandler buffer)
  rsp <- makeMethodCall testServiceServerStreamCall rqt

  let expected :: Seq StreamReply
      expected = fmap (\(n :: Int) -> Message.StreamReply ("Alice" <> show n)) (Seq.fromList [1 .. 100])
   in checkServerStreamResponse rsp expected buffer

testServerBigStreamCall :: Fixture ()
testServerBigStreamCall = do
  buffer <- liftIO $ newIORef Seq.empty

  let bigTxt = toLText $ take 127_000 (cycle "Alice")
  let msg = Message.StreamRequest bigTxt 2
  let rqt = MQTTReaderRequest msg 30 mempty (serverStreamHandler buffer)
  rsp <- makeMethodCall testServiceServerStreamCall rqt

  let expected :: Seq StreamReply
      expected = fmap (\(n :: Int) -> Message.StreamReply (bigTxt <> show n)) (Seq.fromList [1 .. 2])
   in checkServerStreamResponse rsp expected buffer

testBatchServerStreamCall :: Fixture ()
testBatchServerStreamCall = do
  buffer <- liftIO $ newIORef Seq.empty

  let msg = Message.StreamRequest "Alice" 100
  let rqt = MQTTReaderRequest msg 300 mempty (serverStreamHandler buffer)
  rsp <- makeMethodCall testServiceBatchServerStreamCall rqt

  let expected :: Seq StreamReply
      expected = fmap (\(n :: Int) -> Message.StreamReply ("Alice" <> show n)) (Seq.fromList [1 .. 100])
   in checkServerStreamResponse rsp expected buffer

--------------------------------------------------------------------------------

testTreeBiDiStream :: Scope -> TestTree
testTreeBiDiStream scope =
  testGroup
    "BiDiStream"
    [ Suite.testFixture "Test.Service.BiDiStream.Unbatched" testBiDiStreamCall
    , after
        Test.AllSucceed
        (scope "Test.Service.BiDiStream.Unbatched")
        (Suite.testFixture "Batched" testBatchBiDiStreamCall)
    , after
        Test.AllSucceed
        (scope "BiDiStream.Batched")
        (Suite.testFixture "Test.Service.BiDiStream.NoWritesDone" testBiDiNoWritesDone)
    ]

testBiDiStreamCall :: Fixture ()
testBiDiStreamCall = do
  let rqt = MQTTBiDiRequest 10 mempty bidiStreamHandler
  rsp <- makeMethodCall testServiceBiDiStreamCall rqt

  checkBiDiStreamResponse rsp

testBatchBiDiStreamCall :: Fixture ()
testBatchBiDiStreamCall = do
  let rqt = MQTTBiDiRequest 10 mempty bidiStreamHandler
  rsp <- makeMethodCall testServiceBatchBiDiStreamCall rqt

  checkBiDiStreamResponse rsp

-- | A stream handler that returns without calling 'WritesDone' must still end
-- the client's stream. Otherwise the remote client waits for the end of the
-- stream, the client waits for the response, and the call times out.
testBiDiNoWritesDone :: Fixture ()
testBiDiNoWritesDone = do
  let rqt = MQTTBiDiRequest 10 mempty \_ recv send _done -> do
        sent <- send (Message.BiDiRequestReply "Alice")
        whenLeft_ sent \err -> error (show err)
        echoed <- recv
        case echoed of
          Right (Just _) -> pure ()
          other -> error (show other)
  rsp <- makeMethodCall testServiceBiDiStreamCall rqt

  checkBiDiStreamResponse rsp

--------------------------------------------------------------------------------

-- | Client and remote compression levels are set independently. These calls
-- set only one side, so the compressed direction must be decoded with the
-- options of the sender (regression: client-streaming decode options).
testTreeCompression :: Scope -> TestTree
testTreeCompression scope =
  testGroup
    "Compressed"
    [ Suite.testFixture "Test.Service.Compressed.ClientOnly" testCompressClientStreamCall
    , after
        Test.AllFinish
        (scope "Test.Service.Compressed.ClientOnly")
        (Suite.testFixture "Test.Service.Compressed.ServerOnly" testCompressServerStreamCall)
    ]

testCompressClientStreamCall :: Fixture ()
testCompressClientStreamCall = do
  -- Each reply is 4kB of repeated text, which zstandard really compresses. Tiny
  -- payloads are stored as raw blocks and would pass even if decoded wrongly.
  let replies = replicate 5 (Message.BiDiRequestReply (toLText (replicate 4096 'a')))
  let rqt = GRPC.MQTT.MQTTWriterRequest 5 mempty (replyStreamHandler replies)
  rsp <- makeMethodCall testServiceCompressClientStreamCall rqt

  checkClientStreamResponse [Message.OneInt (5 * 4096)] rsp

replyStreamHandler :: [BiDiRequestReply] -> GRPC.Client.StreamSend BiDiRequestReply -> IO ()
replyStreamHandler replies send =
  forM_ replies \reply -> do
    send reply

testCompressServerStreamCall :: Fixture ()
testCompressServerStreamCall = do
  buffer <- liftIO $ newIORef Seq.empty

  -- A 4kB name makes each reply large and compressible.
  let name = toLText (replicate 4096 'a')
  let msg = Message.StreamRequest name 5
  let rqt = MQTTReaderRequest msg 30 mempty (serverStreamHandler buffer)
  rsp <- makeMethodCall testServiceCompressServerStreamCall rqt

  let expected :: Seq StreamReply
      expected = fmap (\(n :: Int) -> Message.StreamReply (name <> show n)) (Seq.fromList [1 .. 5])
   in checkServerStreamResponse rsp expected buffer

--------------------------------------------------------------------------------

-- | A request whose upload takes longer than one heartbeat period must send
-- heartbeats while it uploads. Otherwise the remote client cancels the session
-- after its watchdog period, before the upload finishes.
testTreeHeartbeat :: TestTree
testTreeHeartbeat =
  testGroup
    "Heartbeat"
    [ Suite.testFixture "Test.Service.Heartbeat.SlowUpload" testSlowUploadHeartbeat
    ]

testSlowUploadHeartbeat :: Fixture ()
testSlowUploadHeartbeat = do
  clientConfig <- Suite.askClientConfigMQTT
  baseTopic <- asks Suite.testConfigBaseTopic

  -- A 260kB metadata value is more than one packet and, at 20kB/s, takes
  -- about 13 seconds to upload. The heartbeat period is 10 seconds.
  let slowConfig = clientConfig{mqttPublishRateLimit = Just 20_000}
  let subscriberConfig = clientConfig{clientId = emptyClientId}
  let bigMetadata = GRPC.Client.MetadataMap (Map.fromList [("big-key", [ByteString.replicate 260_000 0x41])])
  let rqt = GRPC.MQTT.MQTTNormalRequest (Message.TwoInts 1 2) 60 bigMetadata

  firstHeartbeat <- liftIO newEmptyMVar

  seen <- liftIO $ bracket (connectMQTT subscriberConfig) disconnect \subscriber ->
    withSubscription subscriber (makeControlFilter baseTopic :| []) do
      Async.withAsync (forever (receive subscriber >> void (tryPutMVar firstHeartbeat ()))) \_ ->
        withMQTTGRPCClient logger slowConfig \client ->
          Async.withAsync (void (testServicenormalCall (testServiceMqttClient client baseTopic) rqt)) \_ ->
            System.timeout 12_000_000 (takeMVar firstHeartbeat)

  liftIO $ seen @?= Just ()
  where
    logger :: Logger
    logger = Logger print GRPC.MQTT.Logging.Silent

--------------------------------------------------------------------------------

-- | MQTT 3.1.1 has no properties, and a publish with any fails on an MQTT
-- 3.1.1 connection. So a publisher must drop the properties it is given when
-- its connection uses MQTT 3.1.1, and the sequence number that it adds must
-- reach the subscriber without them.
testTreeProperties :: TestTree
testTreeProperties =
  testGroup
    "Properties"
    [ Suite.testFixture "Test.Service.Properties.SequencedPublish" testSequencedPublishProperties
    , Suite.testFixture "Test.Service.Properties.Will" testWillProperties
    ]

-- | A Will Message with properties can be given whatever the version of MQTT.
-- With MQTT 3.1.1 the connection is refused unless the properties are dropped.
testWillProperties :: Fixture ()
testWillProperties = do
  clientConfig <- Suite.askClientConfigMQTT
  baseTopic <- asks Suite.testConfigBaseTopic

  let willProperties :: WillProperties
      willProperties = def{Connect.propWillDelayInterval = WillDelayInterval 30}
  let willMessage =
        Message
          { messageTopic = baseTopic </> TopicLevel "will"
          , messagePayload = Payload "gone"
          , messageQoS = AtLeastOnce
          , messageRetain = False
          , messageProperties = willProperties
          }

  -- Throws 'ConnectFailed' if the broker, or the client itself, refuses the
  -- connection. The will is not published, since the client disconnects.
  liftIO (bracket (connectMQTT clientConfig{clientId = emptyClientId, will = Just willMessage}) disconnect \_ -> pass)

testSequencedPublishProperties :: Fixture ()
testSequencedPublishProperties = do
  clientConfig <- Suite.askClientConfigMQTT
  baseTopic <- asks Suite.testConfigBaseTopic
  nonce <- liftIO UUID.nextRandom

  let publisherConfig = clientConfig{clientId = emptyClientId}
  -- The subscriber uses MQTT 5.0 whatever the publisher uses, so that it is
  -- given the properties of the messages that have any.
  let subscriberConfig = publisherConfig{protocolVersion = MQTT50}

  -- The remote client of another test is not subscribed to this topic.
  let topic = baseTopic </> TopicLevel "properties" </> TopicLevel (UUID.toText nonce)
  let properties =
        defaultPublishProperties
          { propResponseTopic = Just topic
          , propCorrelationData = Just "correlation"
          , propUserProperties = [("key", "value")]
          }
  let packets = [wireWrapPacket' (Packet chunk 0 1) | chunk <- ["zero", "one", "two"]]
  -- The sequence number is in the payload, whatever the version of MQTT.
  let payloads = zipWith (\index -> wireWrapSequenced . Sequenced (SequenceId index)) [0 ..] packets

  received <- liftIO $
    bracket (connectMQTT subscriberConfig) disconnect \subscriber ->
      withSubscription subscriber (exactFilter topic :| []) do
        bracket (connectMQTT publisherConfig) disconnect \publisher -> do
          -- With MQTT 3.1.1 this throws 'PublishFailed' unless the publisher
          -- drops the properties.
          publish <- mkSequencedPublish publisher Nothing topic properties
          traverse_ publish packets
        System.timeout 5_000_000 (replicateM (length payloads) (receive subscriber))

  let sequenced :: Natural -> PublishProperties
      sequenced index = properties{propUserProperties = ("i", show index) : propUserProperties properties}

  liftIO do
    fmap (map (getPayload . messagePayload)) received @?= Just payloads
    case protocolVersion clientConfig of
      MQTT311 -> do
        fmap (map messageProperties) received @?= Just (map (const defaultPublishProperties) payloads)
      MQTT50 ->
        fmap (map messageProperties) received @?= Just (map sequenced [0, 1, 2])
    fmap (map sequenceIdOf) received @?= Just (map SequenceId [0, 1, 2])
  where
    sequenceIdOf message = idx (readSequenced (messageProperties message) (getPayload (messagePayload message)))

--------------------------------------------------------------------------------

testTreeErrors :: Scope -> TestTree
testTreeErrors scope =
  let timeout :: TestTree
      timeout = Suite.testFixture "Test.Service.Errors.Timeout" testClientTimeout

      missing :: TestTree
      missing = Suite.testFixture "Test.Service.Errors.Missing" testMissingClientMethod

      malform :: TestTree
      malform = Suite.testFixture "Test.Service.Errors.Malform" testMalformedMessage

      cleanup :: TestTree
      cleanup = Suite.testFixture "Test.Service.Errors.QueueCleanup" testResponseQueueCleanup

      failure :: TestTree
      failure = Suite.testFixture "Test.Service.Errors.HandlerFailure" testHandlerFailure
   in testGroup
        "Test.Service.Errors"
        [ timeout
        , after Test.AllSucceed (scope "Errors.Timeout") missing
        , after Test.AllSucceed (scope "Errors.Missing") malform
        , after Test.AllSucceed (scope "Errors.Malform") cleanup
        , after Test.AllFinish (scope "Errors.QueueCleanup") failure
        ]

testClientTimeout :: Fixture ()
testClientTimeout = do
  clientConfig <- Suite.askClientConfigMQTT
  baseTopic <- asks Suite.testConfigBaseTopic

  rsp <- liftIO $ withMQTTGRPCClient logger clientConfig \client -> do
    let msg = Message.TwoInts 5 10
    let rqt = GRPC.MQTT.MQTTNormalRequest msg 5 mempty
    testServicenormalCall (testServiceMqttClient client baseTopic) rqt

  liftIO case rsp of
    MQTTError err -> do
      assertFailure (show err)
    GRPCResult (ClientNormalResponse result _ _ _ _) -> do
      assertFailure (show result)
    GRPCResult (ClientErrorResponse err) -> do
      err @?= expectation
  where
    logger :: Logger
    logger = Logger print GRPC.MQTT.Logging.Silent

    expectation :: GRPC.Client.ClientError
    expectation = GRPC.Client.ClientIOError GRPC.GRPCIOTimeout

testMissingClientMethod :: Fixture ()
testMissingClientMethod = do
  configGRPC <- Suite.askConfigClientGRPC
  remoteConfig <- Suite.askRemoteConfigMQTT
  clientConfig <- Suite.askClientConfigMQTT
  baseTopic <- asks Suite.testConfigBaseTopic

  rsp <- withTestService \_ -> do
    withGRPCClient configGRPC \_ -> do
      -- The critical change in this service setup is in passing a @mempty@
      -- MethodMap to the remote client. This test is ensuring that this
      -- will cause a failure upon when the remote client attempts to handle
      -- the non-existent request.
      let remoteClient = runRemoteClient rcLogger remoteConfig baseTopic mempty
      Async.withAsync remoteClient \_ -> do
        sleep remoteClientWaitSecs
        withMQTTGRPCClient logger clientConfig \clientMQTT -> do
          let msg = Message.TwoInts 5 10
          let rqt = GRPC.MQTT.MQTTNormalRequest msg 5 mempty
          testServicenormalCall (testServiceMqttClient clientMQTT baseTopic) rqt

  liftIO case rsp of
    MQTTError err -> do
      assertFailure (show err)
    GRPCResult (ClientNormalResponse result _ _ _ _) -> do
      assertFailure (show result)
    GRPCResult (ClientErrorResponse err) ->
      err @?= expectation
  where
    logger :: Logger
    logger = Logger print GRPC.MQTT.Logging.Debug

    rcLogger :: RemoteClientLogger
    rcLogger = defaultRemoteClientLogger{logger = logger}

    expectation :: GRPC.Client.ClientError
    expectation = GRPC.Client.ClientIOError (GRPC.GRPCIOCallError GRPC.Unsafe.CallError)

-- | An exception thrown by a remote client's handler is sent to the client as
-- an error. The client must not wait for a response until its timeout.
testHandlerFailure :: Fixture ()
testHandlerFailure = do
  configGRPC <- Suite.askConfigClientGRPC
  remoteConfig <- Suite.askRemoteConfigMQTT
  clientConfig <- Suite.askClientConfigMQTT
  baseTopic <- asks Suite.testConfigBaseTopic

  let boom :: GRPC.MQTT.ClientHandler
      boom = GRPC.MQTT.ClientUnaryHandler \_ _ _ -> throwIO (userError "boom")

  rsp <- withTestService \_ -> do
    withGRPCClient configGRPC \clientGRPC -> do
      methods <- testServiceRemoteClientMethodMap clientGRPC
      let remoteClient = runRemoteClient rcLogger remoteConfig baseTopic (boom <$ methods)
      Async.withAsync remoteClient \_ -> do
        sleep remoteClientWaitSecs
        withMQTTGRPCClient logger clientConfig \clientMQTT -> do
          let rqt = GRPC.MQTT.MQTTNormalRequest (Message.TwoInts 5 10) 10 mempty
          testServicenormalCall (testServiceMqttClient clientMQTT baseTopic) rqt

  liftIO case rsp of
    MQTTError err -> err @?= "user error (boom)"
    GRPCResult (ClientNormalResponse result _ _ _ _) -> assertFailure (show result)
    GRPCResult (ClientErrorResponse err) -> assertFailure (show err)
  where
    logger :: Logger
    logger = Logger print GRPC.MQTT.Logging.Silent

    rcLogger :: RemoteClientLogger
    rcLogger = defaultRemoteClientLogger{logger = logger}

testMalformedMessage :: Fixture ()
testMalformedMessage = do
  configGRPC <- Suite.askConfigClientGRPC
  remoteConfig <- Suite.askRemoteConfigMQTT
  clientConfig <- Suite.askClientConfigMQTT
  baseTopic <- asks Suite.testConfigBaseTopic

  let msg = Message.TwoInts 5 10
  let rqt = GRPC.MQTT.MQTTNormalRequest msg 5 mempty

  rsp <- withTestService \_ -> do
    withGRPCClient configGRPC \clientGRPC -> do
      methods <- testServiceRemoteClientMethodMap clientGRPC
      let remoteClient = runRemoteClient rcLogger remoteConfig baseTopic methods
      Async.withAsync remoteClient \_ -> do
        withMQTTGRPCClient logger clientConfig \clientMQTT -> do
          -- Send a malformed message to an unknown topic
          publishOrThrow (GRPC.MQTT.Client.mqttClient clientMQTT) (baseTopic </> TopicLevel "bad") "blah" defaultPublishProperties
          sleep 1

          -- Make a well-formed request to ensure the previous request did not
          -- take down the service
          testServicenormalCall (testServiceMqttClient clientMQTT baseTopic) rqt

  checkNormalResponse msg rsp
  where
    logger :: Logger
    logger = Logger print GRPC.MQTT.Logging.Debug

    rcLogger :: RemoteClientLogger
    rcLogger = defaultRemoteClientLogger{logger = logger}

testResponseQueueCleanup :: Fixture ()
testResponseQueueCleanup = do
  baseTopic <- asks Suite.testConfigBaseTopic

  withServiceFixture \_ client -> do
    let service = testServiceMqttClient client baseTopic

    -- 1. normal completion
    let msg = Message.TwoInts 5 10
    _ <- testServicenormalCall service (GRPC.MQTT.MQTTNormalRequest msg 5 mempty)
    queues0 <- readIORef (GRPC.MQTT.Client.responseQueues client)
    Map.keys queues0 @?= []

    -- 2. exceptional exit: a user stream handler that throws propagates out of
    -- 'mqttRequest' (it is not an MQTTException), so only the bracket can clean up.
    let boom :: StreamSend OneInt -> IO ()
        boom _ = throwIO (userError "boom")
    result <- try @SomeException do
      testServiceClientStreamCall service (GRPC.MQTT.MQTTWriterRequest 5 mempty boom)
    whenRight_ result \_ -> assertFailure "expected the stream handler to throw"
    queues1 <- readIORef (GRPC.MQTT.Client.responseQueues client)
    Map.keys queues1 @?= []

--------------------------------------------------------------------------------

checkNormalResponse :: TwoInts -> MQTTResult 'Normal OneInt -> Fixture ()
checkNormalResponse (Message.TwoInts x y) rsp =
  liftIO case rsp of
    MQTTError err -> do
      assertFailure (show err)
    GRPCResult (ClientErrorResponse err) -> do
      assertFailure (show err)
    GRPCResult (ClientNormalResponse result _ _ status _) -> do
      status @?= StatusOk
      result @?= expectation
  where
    expectation :: OneInt
    expectation = Message.OneInt (x + y)

checkClientStreamResponse ::
  [OneInt] ->
  MQTTResult 'ClientStreaming OneInt ->
  Fixture ()
checkClientStreamResponse ints rsp =
  liftIO case rsp of
    MQTTError err -> do
      assertFailure (show err)
    GRPCResult (ClientErrorResponse err) -> do
      assertFailure (show err)
    GRPCResult (ClientWriterResponse result _ _ status _) -> do
      status @?= StatusOk
      result @?= expectation
  where
    plusOneInt :: OneInt -> OneInt -> OneInt
    plusOneInt (Message.OneInt x) (Message.OneInt y) = Message.OneInt (x + y)

    expectation :: Maybe OneInt
    expectation = Just (foldr plusOneInt (Message.OneInt 0) ints)

checkServerStreamResponse ::
  MQTTResult 'ServerStreaming StreamReply ->
  Seq StreamReply ->
  IORef (Seq StreamReply) ->
  Fixture ()
checkServerStreamResponse rsp expected buffer =
  liftIO case rsp of
    MQTTError err -> do
      assertFailure (show err)
    GRPCResult (ClientErrorResponse err) -> do
      assertFailure (show err)
    GRPCResult (ClientReaderResponse _ status _) -> do
      actual <- readIORef buffer
      actual @?= expected
      status @?= StatusOk

checkBiDiStreamResponse ::
  MQTTResult 'BiDiStreaming BiDiRequestReply ->
  Fixture ()
checkBiDiStreamResponse rsp =
  liftIO case rsp of
    MQTTError err -> do
      assertFailure (show err)
    GRPCResult (ClientErrorResponse err) -> do
      assertFailure (show err)
    GRPCResult (ClientBiDiResponse _ status _) -> do
      status @?= StatusOk

--------------------------------------------------------------------------------

type Handler s rqt rsp = MQTTRequest s rqt rsp -> IO (MQTTResult s rsp)

makeMethodCall ::
  (TestService MQTTRequest MQTTResult -> Handler s rqt rsp) ->
  MQTTRequest s rqt rsp ->
  Fixture (MQTTResult s rsp)
makeMethodCall method request = do
  baseTopic <- asks Suite.testConfigBaseTopic
  withServiceFixture \_ client -> do
    method (testServiceMqttClient client baseTopic) request

--------------------------------------------------------------------------------

clientStreamHandler :: [OneInt] -> GRPC.Client.StreamSend OneInt -> IO ()
clientStreamHandler ints send =
  forM_ ints \int -> do
    send int

serverStreamHandler ::
  IORef (Seq StreamReply) ->
  MetadataMap ->
  StreamRecv StreamReply ->
  IO ()
serverStreamHandler buffer _ recv =
  fix \loop -> do
    recieved <- recv
    case recieved of
      Left err -> error (show err)
      Right Nothing -> pure ()
      Right (Just reply) -> do
        modifyIORef buffer (Seq.|> reply)
        loop

bidiStreamHandler ::
  MetadataMap ->
  StreamRecv BiDiRequestReply ->
  StreamSend BiDiRequestReply ->
  WritesDone ->
  IO ()
bidiStreamHandler _ recv send done = do
  Async.concurrently_ sender reader
  where
    sender :: IO ()
    sender = do
      results <-
        sequence
          [ send (Message.BiDiRequestReply "Alice1Alice1Alice1")
          , send (Message.BiDiRequestReply "Alice2")
          , send (Message.BiDiRequestReply "Alice3Alice3Alice3")
          , done
          ]
      case sequence results of
        Left err -> error (show err)
        Right _ -> pure ()

    reader :: IO ()
    reader = do
      fix \loop -> do
        recieved <- recv
        case recieved of
          Left err -> error (show err)
          Right Nothing -> pure ()
          Right (Just _) -> loop
