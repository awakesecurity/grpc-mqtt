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
import Test.Tasty.HUnit (assertBool, assertFailure, (@?=))

--------------------------------------------------------------------------------

import Control.Concurrent.Async (Async)
import Control.Concurrent.Async qualified as Async
import Control.Exception (bracket, throwIO, try)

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

import Network.MQTT.Client
  ( MessageCallback (OrderedCallback),
    QoS (QoS1),
    normalDisconnect,
    publishq,
  )
import Network.MQTT.Topic (toFilter)

import Relude hiding (reader)

import System.Directory (listDirectory)
import System.Timeout qualified as System (timeout)

import Turtle (NominalDiffTime, sleep)

--------------------------------------------------------------------------------

import Test.Suite.Config qualified as Suite
import Test.Suite.Fixture (Fixture)
import Test.Suite.Fixture qualified as Suite

--------------------------------------------------------------------------------

import Network.GRPC.MQTT.Client (MQTTGRPCClient, withMQTTGRPCClient)
import Network.GRPC.MQTT.Client qualified as GRPC.MQTT.Client
import Network.GRPC.MQTT.Core
  ( MQTTGRPCConfig (..),
    connectMQTT,
    subscribeOrThrow,
    withSubscription,
  )
import Network.GRPC.MQTT.Logging (Logger (Logger), RemoteClientLogger (logger), defaultRemoteClientLogger)
import Network.GRPC.MQTT.Logging qualified as GRPC.MQTT.Logging
import Network.GRPC.MQTT.RemoteClient (runRemoteClient)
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
        testServiceServerStreamCall,
        testServicenormalCall
      ),
    testServicecallLongBytes,
  )

import Data.UUID qualified as UUID
import Data.UUID.V4 qualified as UUID

import Data.Map.Strict qualified as Map

--------------------------------------------------------------------------------

tests :: TestTree
tests =
  testGroup
    "Service"
    [ after Test.AllSucceed "MQTT" testTreeNormal
    , after Test.AllSucceed "Normal" testTreeClientStream
    , after Test.AllSucceed "ClientStream" testTreeServerStream
    , after Test.AllSucceed "ServerStream" testTreeBiDiStream
    , after Test.AllSucceed "BiDiStream" testTreeErrors
    , after Test.AllSucceed "Test.Service.Errors" testTreeResources
    ]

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

testTreeNormal :: TestTree
testTreeNormal =
  testGroup
    "Normal"
    [ Suite.testFixture "LongBytes" testCallLongBytes
    , after
        Test.AllSucceed
        "LongBytes"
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
        withMQTTGRPCClient logger clientConfig \client -> do
          -- For uniquely identifying requests to the server.
          uuid <- UUID.nextRandom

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

testTreeClientStream :: TestTree
testTreeClientStream =
  testGroup
    "ClientStream"
    [ Suite.testFixture "Test.Service.ClientStream.Unbatched" testClientStreamCall
    , after
        Test.AllSucceed
        "Test.Service.ClientStream.Unbatched"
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

testTreeServerStream :: TestTree
testTreeServerStream =
  testGroup
    "ServerStream"
    [ Suite.testFixture "Test.Service.ServerStream.Unbatched" testServerStreamCall
    , after
        Test.AllSucceed
        "Test.Service.ServerStream.Unbatched"
        (Suite.testFixture "Test.Service.ServerBigStream.Unbatched" testServerBigStreamCall)
    , after
        Test.AllSucceed
        "Test.Service.ServerBigStream.Unbatched"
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

testTreeBiDiStream :: TestTree
testTreeBiDiStream =
  testGroup
    "BiDiStream"
    [ Suite.testFixture "Test.Service.BiDiStream.Unbatched" testBiDiStreamCall
    , after
        Test.AllSucceed
        "Test.Service.BiDiStream.Unbatched"
        (Suite.testFixture "Batched" testBatchBiDiStreamCall)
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

--------------------------------------------------------------------------------

testTreeErrors :: TestTree
testTreeErrors =
  let timeout :: TestTree
      timeout = Suite.testFixture "Test.Service.Errors.Timeout" testClientTimeout

      missing :: TestTree
      missing = Suite.testFixture "Test.Service.Errors.Missing" testMissingClientMethod

      malform :: TestTree
      malform = Suite.testFixture "Test.Service.Errors.Malform" testMalformedMessage

      cleanup :: TestTree
      cleanup = Suite.testFixture "Test.Service.Errors.QueueCleanup" testResponseQueueCleanup
   in testGroup
        "Test.Service.Errors"
        [ timeout
        , after Test.AllSucceed "Errors.Timeout" missing
        , after Test.AllSucceed "Errors.Missing" malform
        , after Test.AllSucceed "Errors.Malform" cleanup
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
          publishq (GRPC.MQTT.Client.mqttClient clientMQTT) (baseTopic <> "bad") "blah" False QoS1 []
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

testTreeResources :: TestTree
testTreeResources =
  testGroup
    "Test.Service.Resources"
    [ Suite.testFixture "Test.Service.Resources.ClientFds" testClientReleasesFds
    , after
        Test.AllSucceed
        "Test.Service.Resources.ClientFds"
        (Suite.testFixture "Test.Service.Resources.SlowUpload" testSlowUpload)
    , after
        Test.AllSucceed
        "Test.Service.Resources.ClientFds"
        (Suite.testFixture "Test.Service.Resources.SubscriptionCleanup" testSubscriptionCleanup)
    ]

-- | Disconnecting a client releases its file descriptors. On systems without
-- @getrandom@ (e.g. macOS), each client's session id generator holds an open
-- @/dev/urandom@ descriptor.
testClientReleasesFds :: Fixture ()
testClientReleasesFds = do
  clientConfig <- Suite.askClientConfigMQTT
  liftIO do
    -- Warm up, so that descriptors opened once per process aren't counted.
    withMQTTGRPCClient logger clientConfig \_ -> pure ()
    before <- countOpenFds
    replicateM_ 50 (withMQTTGRPCClient logger clientConfig \_ -> pure ())
    after' <- countOpenFds
    assertBool
      ("open file descriptors grew from " <> show before <> " to " <> show after')
      (after' - before < 25)
  where
    logger :: Logger
    logger = Logger print GRPC.MQTT.Logging.Silent

    countOpenFds :: IO Int
    countOpenFds = length <$> listDirectory "/dev/fd"

-- | A request whose upload takes longer than the remote client's session
-- watchdog period (30s) still succeeds, because the client sends heartbeats
-- while it uploads.
testSlowUpload :: Fixture ()
testSlowUpload = do
  configGRPC <- Suite.askConfigClientGRPC
  remoteConfig <- Suite.askRemoteConfigMQTT
  clientConfig <- Suite.askClientConfigMQTT
  baseTopic <- asks Suite.testConfigBaseTopic
  buffer <- liftIO $ newIORef Seq.empty

  -- About ten 16kB packets published at 4kB/s, so the upload takes ~40s.
  let slowConfig = clientConfig{mqttMsgSizeLimit = 16_000, mqttPublishRateLimit = Just 4_000}
  let name = toLText $ take 160_000 (cycle "Alice")
  let rqt = MQTTReaderRequest (Message.StreamRequest name 1) 120 mempty (serverStreamHandler buffer)

  rsp <- withTestService \_ -> do
    withGRPCClient configGRPC \grpcClient -> do
      methods <- testServiceRemoteClientMethodMap grpcClient
      Async.withAsync (runRemoteClient rcLogger remoteConfig baseTopic methods) \_ -> do
        sleep remoteClientWaitSecs
        withMQTTGRPCClient logger slowConfig \client ->
          testServiceServerStreamCall (testServiceMqttClient client baseTopic) rqt

  let expected :: Seq StreamReply
      expected = Seq.singleton (Message.StreamReply (name <> show (1 :: Int)))
   in checkServerStreamResponse rsp expected buffer
  where
    logger :: Logger
    logger = Logger print GRPC.MQTT.Logging.Silent

    rcLogger :: RemoteClientLogger
    rcLogger = defaultRemoteClientLogger{logger = logger}

-- | Interrupting 'withSubscription' while it subscribes doesn't leave the
-- subscription on the broker.
testSubscriptionCleanup :: Fixture ()
testSubscriptionCleanup = do
  config <- Suite.askClientConfigMQTT
  baseTopic <- asks Suite.testConfigBaseTopic
  liftIO do
    leaked <- newIORef (0 :: Int)
    sentinelSeen <- newEmptyMVar
    let prefix = baseTopic <> "subscription-cleanup"
        sentinel = prefix <> "sentinel"
        topics = [prefix <> show i | i <- [1 .. 1000 :: Int]]
        -- Ordered, so every earlier delivery is counted before the sentinel's.
        callback = OrderedCallback \_ topic _ _ ->
          if topic == sentinel
            then void (tryPutMVar sentinelSeen ())
            else atomicModifyIORef' leaked \n -> (n + 1, ())
        cfg = config{_connID = "Test.SubscriptionCleanup", _msgCB = callback}
    bracket (connectMQTT cfg) normalDisconnect \client -> do
      -- Interrupt at varying points, many of them while waiting for the SUBACK.
      for_ (zip [1 :: Int ..] topics) \(i, topic) ->
        System.timeout (i `mod` 400) (withSubscription client [toFilter topic] pass)
      subscribeOrThrow client [toFilter sentinel]
      for_ topics \topic -> publishq client topic "x" False QoS1 []
      publishq client sentinel "x" False QoS1 []
      System.timeout 5_000_000 (takeMVar sentinelSeen) >>= (@?= Just ())
      n <- readIORef leaked
      assertBool ("subscriptions left on the broker: " <> show n) (n == 0)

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
