{-# LANGUAGE BlockArguments #-}
{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE QuasiQuotes #-}
{-# LANGUAGE RecordWildCards #-}
{-# LANGUAGE TemplateHaskellQuotes #-}

-- |
-- Module      :  Network.GRPC.MQTT.Client
-- Copyright   :  (c) Arista Networks, 2022-2023
-- License     :  Apache License 2.0, see COPYING
--
-- Stability   :  stable
-- Portability :  non-portable (GHC extensions)
--
-- The client API for making gRPC requests over MQTT.
--
-- @since 1.0.0
module Network.GRPC.MQTT.Client
  ( MQTTGRPCClient (..),
    mqttRequest,
    withMQTTGRPCClient,
    connectMQTTGRPC,
    disconnectMQTTGRPC,

    -- * Topics
    -- $client-topics
    ClientTopicError (BadSessionIdTopicError, BadRPCMethodTopicError),
    makeSessionIdTopic,
    makeMethodRequestTopic,
  )
where

---------------------------------------------------------------------------------

import Control.Exception
  ( bracket,
    bracket_,
    bracketOnError,
    handle,
    onException,
    throwIO,
    try,
  )
import Control.Exception.Safe (handleAny)

import Control.Concurrent.Async (Async)
import Control.Concurrent.MVar (modifyMVar_)
import Control.Concurrent.Async qualified as Async

import Control.Concurrent.TOrderedQueue
  ( TOrderedQueue,
    newTOrderedQueueIO,
    writeTOrderedQueue,
  )

import Control.Monad.Except (throwError, withExceptT)
import Control.Monad.IO.Unlift (MonadUnliftIO, withRunInIO)

import Crypto.Nonce qualified as Nonce

import Data.ByteString qualified as ByteString
import Data.Map qualified as Map
import Data.Set qualified as Set
import Data.Text qualified as Text

import Network.GRPC.HighLevel
  ( GRPCIOError (GRPCIOTimeout),
    MetadataMap,
    MethodName (MethodName),
    StreamRecv,
    StreamSend,
  )
import Network.GRPC.HighLevel.Client
  ( ClientError (ClientIOError),
    ClientResult (ClientErrorResponse),
    TimeoutSeconds,
    WritesDone,
  )
import Network.GRPC.MQTT.Core
  ( MQTTException (ConnectionLost),
    MQTTGRPCConfig (mqttMsgSizeLimit, mqttPublishRateLimit),
    connectMQTT,
    effectivePacketLimit,
    expiringAfter,
    heartbeatPeriodSeconds,
    isMQTT5,
    makeRateLimiter,
    mkSequencedPublish,
    publishOrThrow,
    readSequenced,
    serverMaxPacketSize,
    subscribeOrThrow,
    withSubscription,
  )
import Network.GRPC.MQTT.Logging (Logger, logDebug, logErr)
import Network.MQTT
  ( Client,
    CloseReason (ClosedByUser),
    ConnectionClosed (ConnectionClosed),
    Payload (getPayload),
    disconnect,
    receive,
  )
import Network.MQTT qualified as MQTT
import Network.MQTT.Packet.Publish
  ( PublishProperties (propCorrelationData, propResponseTopic),
    defaultPublishProperties,
  )
import Network.MQTT.Topic.TH qualified as MQTT

import Proto3.Suite (Enumerated (Enumerated), HasDefault, Message)
import Proto3.Suite qualified as Proto3

import Relude hiding (reader)

import System.Timeout qualified as System (timeout)

import Text.Show (ShowS, shows)
import Text.Show qualified as Show

import Turtle (sleep)

---------------------------------------------------------------------------------

import Network.GRPC.HighLevel.Extra (wireDecodeMetadataMap)

import Network.GRPC.MQTT.Message qualified as Message
import Network.GRPC.MQTT.Message.AuxControl
  ( AuxControl (AuxControlAlive, AuxControlTerminate),
    AuxControlMessage (AuxControlMessage),
  )
import Network.GRPC.MQTT.Message.Packet qualified as Packet
import Network.GRPC.MQTT.Message.Request qualified as Request
import Network.GRPC.MQTT.Message.Response qualified as Response
import Network.GRPC.MQTT.Message.Stream qualified as Stream

import Network.GRPC.MQTT.Option (ProtoOptions)

import Network.GRPC.MQTT.RateLimit (RateLimiter)

import Network.GRPC.MQTT.Serial qualified as Serial

import Network.GRPC.MQTT.Topic
  ( TopicLevel (getTopicLevel),
    Topic,
    exactFilter,
    textToTopicLevel,
    mkTopicName,
    renderTopicName,
    topicLast,
  )
import Network.GRPC.MQTT.Topic qualified as Topic
import Network.GRPC.MQTT.Types
  ( MQTTRequest
      ( MQTTBiDiRequest,
        MQTTNormalRequest,
        MQTTReaderRequest,
        MQTTWriterRequest
      ),
    MQTTResult (GRPCResult, MQTTError),
    requestTimeout,
  )

import Network.GRPC.MQTT.Wrapping
  ( fromRemoteError,
    parseErrorToRCE,
    toGRPCIOError,
  )

import Proto.Mqtt (RemoteError)

---------------------------------------------------------------------------------

-- | Client for making gRPC calls over MQTT
--
-- @since 1.0.0
data MQTTGRPCClient = MQTTGRPCClient
  { -- | The MQTT client
    mqttClient :: Client
  , -- | The queues that pass MQTT messages back to the calling threads, by the
    -- session ID of each request in flight.
    responseQueues :: IORef (Map Text (TOrderedQueue ByteString))
  , -- | The topic level that names this client in its response topics, see
    -- 'Topic.makeClientResponseTopic'. Only used with MQTT 5.0.
    clientLevel :: TopicLevel
  , -- | The response topics this client has subscribed to, one for each base
    -- topic it has made a request to. Only used with MQTT 5.0, where a
    -- subscription is kept for as long as the client is connected.
    responseSubscriptions :: MVar (Set Topic)
  , -- | Random number generator for generating session IDs
    rng :: Nonce.Generator
  , -- | Logging
    mqttLogger :: Logger
  , -- | Maximum size for an MQTT message in bytes
    msgSizeLimit :: Int64
  , -- | The broker's Maximum Packet Size, see 'serverMaxPacketSize'.
    serverPacketLimit :: Maybe Word32
  , -- | Limits the rate of publishing data in bytes per second. Shared by
    -- every request made through this client.
    rateLimiter :: Maybe RateLimiter
  , -- | Thread that receives messages from 'mqttClient' and passes each to
    -- the response queue for its topic.
    dispatcher :: Async CloseReason
  }

-- | Connects to the MQTT broker using the supplied 'MQTTConfig' and passes the
-- `MQTTGRPCClient' to the supplied function, closing the connection for you when
-- the function finishes.
--
-- @since 1.0.0
withMQTTGRPCClient :: Logger -> MQTTGRPCConfig -> (MQTTGRPCClient -> IO a) -> IO a
withMQTTGRPCClient logger cfg =
  bracket
    (connectMQTTGRPC logger cfg)
    disconnectMQTTGRPC

-- | Send a gRPC request over MQTT using the provided client This function makes
-- synchronous requests.
--
-- @since 1.0.0
mqttRequest ::
  forall request response streamtype.
  (Message request, Message response, HasDefault request) =>
  MQTTGRPCClient ->
  Topic ->
  MethodName ->
  ProtoOptions ->
  MQTTRequest streamtype request response ->
  IO (MQTTResult streamtype response)
mqttRequest MQTTGRPCClient{..} baseTopic nmMethod options request = do
  logDebug mqttLogger $ "Making gRPC request for method: " <> show nmMethod

  handle handleMQTTException $ guardConnection dispatcher $ do
    sessionId <- makeSessionIdTopic rng

    let timeout = requestTimeout request

    -- Topics
    --
    -- With MQTT 5.0 the responses of every session arrive on one topic, which
    -- each request names as its Response Topic, and carry the session ID as
    -- their Correlation Data. The broker drops a request that it has not
    -- delivered when the request times out.
    let useMQTT5 = isMQTT5 mqttClient
    let responseTopic
          | useMQTT5 = Topic.makeClientResponseTopic baseTopic clientLevel
          | otherwise = Topic.makeResponseTopic baseTopic sessionId
    let controlTopic = Topic.makeControlTopic baseTopic sessionId
    let requestProperties
          | useMQTT5 =
              expiringAfter
                timeout
                defaultPublishProperties
                  { propResponseTopic = Just responseTopic
                  , propCorrelationData = Just (encodeUtf8 (getTopicLevel sessionId))
                  }
          | otherwise = defaultPublishProperties

    withResponseQueue responseQueues (getTopicLevel sessionId) \responseQueue -> do
      -- Message options
      let encodeOptions = Serial.makeClientEncodeOptions options
      let decodeOptions = Serial.makeRemoteDecodeOptions options

      requestTopic <- makeMethodRequestTopic baseTopic sessionId nmMethod

      let packetSizeLimit =
            effectivePacketLimit serverPacketLimit (fromIntegral msgSizeLimit) requestTopic requestProperties

      publish <- mkSequencedPublish mqttClient rateLimiter requestTopic requestProperties

      (publishToStream, publishToStreamCompleted) <-
        Stream.makeStreamBatchSender packetSizeLimit encodeOptions \message -> do
          logDebug mqttLogger $ "client debug: publishing stream chunk to topic: " <> renderTopicName requestTopic
          publish message

      let publishToRequestStream :: request -> IO (Either GRPCIOError ())
          publishToRequestStream x =
            -- TODO: Fix this. Send errors won't be propagated to client's send handler
            let message :: ByteString
                message = Message.toWireEncoded encodeOptions x
             in publishToStream message $> Right ()

      -- Subscribe to response topic
      withResponseSubscription useMQTT5 responseTopic $ do
        -- Process request
        -- Heartbeats cover the upload as well as the response. The server
        -- cancels a session that has gone quiet, so a request that takes longer
        -- than a heartbeat period to upload must send heartbeats while it uploads.
        timeoutGRPC timeout $ withControlSignals (publishControl controlTopic) do
          Request.makeRequestSender
            packetSizeLimit
            publish
            (Message.toWireEncoded encodeOptions <$> Request.fromMQTTRequest options request)

          exceptToResult do
            case request of
              -- Unary Requests
              MQTTNormalRequest{} ->
                Response.makeNormalResponseReader responseQueue decodeOptions
              -- Client Streaming Requests
              MQTTWriterRequest _ _ streamHandler -> do
                liftIO $ do
                  -- do client streaming
                  streamHandler publishToRequestStream
                  -- Send end of stream indicator
                  publishToStreamCompleted

                Response.makeClientResponseReader responseQueue decodeOptions

              -- Server Streaming Requests
              MQTTReaderRequest _ _ _ streamHandler -> do
                -- Wait for initial metadata
                metadata <- makeMetadataMapReader responseQueue

                reader <- Stream.makeStreamReader responseQueue decodeOptions

                let mqttSRecv :: StreamRecv response
                    mqttSRecv = runExceptT $ withExceptT toGRPCIOError do
                      reader >>= \case
                        Nothing -> pure Nothing
                        Just bs -> withExceptT Message.toRemoteError do
                          Just <$> Message.fromWireEncoded @_ @response decodeOptions bs

                -- Run user-provided stream handler
                liftIO (streamHandler metadata mqttSRecv)

                -- Return final result
                drainStream reader
                Response.makeServerResponseReader responseQueue decodeOptions

              -- BiDirectional Server Streaming Requests
              MQTTBiDiRequest _ _ streamHandler -> do
                -- Wait for initial metadata
                metadata <- makeMetadataMapReader responseQueue

                reader <- Stream.makeStreamReader responseQueue decodeOptions

                let mqttSRecv :: StreamRecv response
                    mqttSRecv = runExceptT $ withExceptT toGRPCIOError do
                      chunk <- reader
                      case chunk of
                        Nothing -> pure Nothing
                        Just bs -> withExceptT Message.toRemoteError do
                          Just <$> Message.fromWireEncoded decodeOptions bs

                let mqttSSend :: StreamSend request
                    mqttSSend = publishToRequestStream

                -- The end of stream indicator is sent once: by the stream
                -- handler, or else when the handler returns. The remote
                -- client waits for it before it finishes the call.
                writesDone <- newIORef False

                let mqttWritesDone :: WritesDone
                    mqttWritesDone = do
                      alreadyDone <- atomicModifyIORef' writesDone \done -> (True, done)
                      unless alreadyDone publishToStreamCompleted
                      return $ Right ()

                -- Run user-provided stream handler
                liftIO $ streamHandler metadata mqttSRecv mqttSSend mqttWritesDone
                _ <- liftIO mqttWritesDone

                -- Return final result
                drainStream reader
                Response.makeBiDiResponseReader responseQueue decodeOptions
  where
    makeMetadataMapReader ::
      TOrderedQueue ByteString ->
      ExceptT RemoteError IO MetadataMap
    makeMetadataMapReader queue = do
      bytes <- runExceptT (Packet.makePacketReader queue)
      case wireDecodeMetadataMap =<< bytes of
        Left err -> throwError (parseErrorToRCE err)
        Right rx -> pure rx

    -- Reads the rest of the response stream. The final response follows the
    -- stream on the same queue, so a stream handler that returns before the
    -- end of the stream must not leave chunks ahead of it.
    drainStream :: ExceptT RemoteError IO (Maybe ByteString) -> ExceptT RemoteError IO ()
    drainStream reader = reader >>= maybe (pure ()) (const (drainStream reader))

    -- Subscribes to the response topic for the action. With MQTT 5.0 the
    -- topic is the same for every request to its base topic, so the first of
    -- them subscribes and the subscription is kept. Otherwise the topic is the
    -- session's own, and the subscription ends with the action.
    withResponseSubscription :: Bool -> Topic -> IO a -> IO a
    withResponseSubscription useMQTT5 responseTopic action
      | useMQTT5 = do
          modifyMVar_ responseSubscriptions \subscribed ->
            if Set.member responseTopic subscribed
              then pure subscribed
              else do
                subscribeOrThrow mqttClient (exactFilter responseTopic :| [])
                pure (Set.insert responseTopic subscribed)
          action
      | otherwise = withSubscription mqttClient (exactFilter responseTopic :| []) action

    publishControl :: Topic -> AuxControl -> IO ()
    publishControl ctrlTopic ctrl = do
      logDebug mqttLogger $ "Publishing control message " <> show ctrl <> " to topic: " <> renderTopicName ctrlTopic
      let encoded :: ByteString
          encoded = toStrict (Proto3.toLazyByteString (AuxControlMessage (Enumerated (Right ctrl))))
       in publishOrThrow mqttClient ctrlTopic encoded (controlProperties ctrl)

    -- A heartbeat is of no use once the remote client's watchdog has given up
    -- on the session, so with MQTT 5.0 the broker drops one that it has not
    -- delivered by then.
    controlProperties :: AuxControl -> PublishProperties
    controlProperties = \case
      AuxControlAlive -> expiringAfter (round (3 * heartbeatPeriodSeconds)) defaultPublishProperties
      _ -> defaultPublishProperties

    handleMQTTException :: MQTTException -> IO (MQTTResult streamtype response)
    handleMQTTException e = do
      let errMsg = toText (displayException e)
      logErr mqttLogger errMsg
      return $ MQTTError errMsg

-- | Runs the action until the connection to the broker closes, and then fails
-- it with 'ConnectionLost'. The requests in flight therefore fail as soon as
-- the connection is lost, rather than when their timeouts expire.
--
-- The action runs on its own thread, so that it is cancelled, not interrupted,
-- when the connection closes.
guardConnection :: Async CloseReason -> IO (MQTTResult s rsp) -> IO (MQTTResult s rsp)
guardConnection dispatcher action =
  Async.race (Async.waitCatch dispatcher) action >>= \case
    Right result -> pure result
    Left (Right reason) -> throwIO (ConnectionLost reason)
    Left (Left err)
      -- The dispatcher is only cancelled by 'disconnectMQTTGRPC'.
      | isJust (fromException @Async.AsyncCancelled err) -> throwIO (ConnectionLost ClosedByUser)
      | otherwise -> throwIO err

-- | Creates a response queue, registers it under the given session ID for
-- the duration of the inner action, and removes it afterwards.
--
-- @since 2.0.0
withResponseQueue ::
  IORef (Map Text (TOrderedQueue ByteString)) ->
  Text ->
  (TOrderedQueue ByteString -> IO a) ->
  IO a
withResponseQueue queues sessionId k = do
  queue <- newTOrderedQueueIO
  bracket_ (insertQueue queue) deleteQueue (k queue)
  where
    insertQueue queue =
      atomicModifyIORef' queues \cxs -> (Map.insert sessionId queue cxs, ())

    deleteQueue =
      atomicModifyIORef' queues \cxs -> (Map.delete sessionId cxs, ())

-- | Helper function to run an 'ExceptT RemoteError' action and convert any failure
-- to an 'MQTTResult'
--
-- @since 1.0.0
exceptToResult :: Functor f => ExceptT RemoteError f (MQTTResult s rsp) -> f (MQTTResult s rsp)
exceptToResult = fmap (either fromRemoteError id) . runExceptT

-- | Manages the control signals (Heartbeat and Terminate) asynchronously while
-- the provided action performs a request
--
-- @since 1.0.0
withControlSignals :: (AuxControl -> IO ()) -> IO a -> IO a
withControlSignals publishControlMsg =
  withMQTTHeartbeat . sendTerminateOnException
  where
    -- The heartbeat only ends by failing to publish. That failure ends the
    -- request: without heartbeats the server cancels the session, and the
    -- request would otherwise wait for its timeout.
    withMQTTHeartbeat :: IO a -> IO a
    withMQTTHeartbeat action =
      either absurd id
        <$> Async.race
          (forever (sleep heartbeatPeriodSeconds >> publishControlMsg AuxControlAlive))
          action

    -- A failure to publish the terminate message must not replace the
    -- exception that ended the request.
    sendTerminateOnException :: IO a -> IO a
    sendTerminateOnException action =
      action `onException` handleAny (\_ -> pure ()) (publishControlMsg AuxControlTerminate)

-- | Connects to the MQTT broker and creates a 'MQTTGRPCClient'.
--
-- @since 1.0.0
connectMQTTGRPC :: MonadIO io => Logger -> MQTTGRPCConfig -> io MQTTGRPCClient
connectMQTTGRPC logger cfg = liftIO do
  queues <- newIORef (Map.empty @Text @(TOrderedQueue ByteString))
  uuid <- Nonce.new
  level <- makeSessionIdTopic uuid
  subscriptions <- newMVar Set.empty
  limiter <- makeRateLimiter (mqttPublishRateLimit cfg)

  bracketOnError (connectMQTT cfg) disconnect \conn -> do
    packetLimit <- serverMaxPacketSize conn
    thread <- Async.async (dispatchResponses logger conn queues)
    pure
      MQTTGRPCClient
        { mqttClient = conn
        , responseQueues = queues
        , clientLevel = level
        , responseSubscriptions = subscriptions
        , rng = uuid
        , mqttLogger = logger
        , msgSizeLimit = fromIntegral (mqttMsgSizeLimit cfg)
        , serverPacketLimit = packetLimit
        , rateLimiter = limiter
        , dispatcher = thread
        }

-- | Disconnects the 'MQTTGRPCClient' from the MQTT broker.
--
-- @since 1.0.0
disconnectMQTTGRPC :: MonadIO io => MQTTGRPCClient -> io ()
disconnectMQTTGRPC client = liftIO do
  disconnect (mqttClient client)
  Async.cancel (dispatcher client)

-- | Receives each message from the MQTT client and writes it to the response
-- queue registered for its session, until the connection closes. Returns the
-- reason the connection closed.
--
-- The session ID of a message is its Correlation Data, which an MQTT 5.0
-- remote client copies from the request. A message without any arrived on a
-- session's own response topic, whose last level is the session ID.
--
-- This is the only thread that receives from the client, so it must never
-- block: writing to a 'TOrderedQueue' does not.
dispatchResponses :: Logger -> Client -> IORef (Map Text (TOrderedQueue ByteString)) -> IO CloseReason
dispatchResponses logger client queues = loop
  where
    loop :: IO CloseReason
    loop =
      try (receive client) >>= \case
        Left (ConnectionClosed reason) -> do
          case reason of
            ClosedByUser -> logDebug logger "MQTT connection closed by client"
            _ -> logErr logger ("MQTT connection lost: " <> show reason)
          pure reason
        Right message -> do
          handleAny onError (dispatch message)
          loop

    dispatch :: MQTT.Message Topic PublishProperties -> IO ()
    dispatch message = do
      let topic = MQTT.messageTopic message
      let msg = getPayload (MQTT.messagePayload message)
      let props = MQTT.messageProperties message
      let sessionId = maybe (getTopicLevel (topicLast topic)) decodeUtf8 (propCorrelationData props)
      cxs <- readIORef queues
      case Map.lookup sessionId cxs of
        Nothing -> do
          logDebug logger $ "no such response topic: " <> renderTopicName topic
        Just chan -> do
          logDebug logger $ "clientMQTTHandler received message on topic: " <> renderTopicName topic
          logDebug logger $ " Raw: " <> decodeUtf8 msg
          atomically $ writeTOrderedQueue chan (readSequenced props msg)

    onError :: SomeException -> IO ()
    onError err = logErr logger ("error dispatching MQTT response: " <> toText (displayException err))

-- | Wraps a 'MQTTResult' computation in a 'Just' if it's result is avaliable
-- before the timeout period, given in unit seconds. In the case that the
-- timeout period expires before the computation finishes, a timeout error
-- is returned:
--
-- @'GRPCResult' ('ClientErrorResponse' ('ClientIOError' 'GRPCIOTimeout'))@
--
-- @since 1.0.0
timeoutGRPC ::
  MonadUnliftIO m =>
  TimeoutSeconds ->
  m (MQTTResult s rsp) ->
  m (MQTTResult s rsp)
timeoutGRPC timelimit'secs action = do
  result <- timeout'secs timelimit'secs action
  pure (fromMaybe onExpired result)
  where
    onExpired :: MQTTResult s rsp
    onExpired = GRPCResult (ClientErrorResponse (ClientIOError GRPCIOTimeout))

-- | A variant of 'System.timeout' that accepts the timeout period in unit
-- seconds (as opposed to microseconds).
--
-- @since 1.0.0
timeout'secs :: MonadUnliftIO m => TimeoutSeconds -> m a -> m (Maybe a)
timeout'secs period'secs action =
  -- @System.timeout@ expects the timeout period given to be in unit
  -- microseconds, multiplying by 1*10^6 converts the given @period'secs@ to
  -- microseconds (although using @1e6 * secs@ directly needs 'truncate').
  let period'usecs :: Int
      period'usecs = 1_000_000 * period'secs
   in withRunInIO \runIO ->
        System.timeout period'usecs (runIO action)

-- Topics ----------------------------------------------------------------------

-- $client-topics
--
-- MQTT topics used by the client in order to make requests to a remote client.

-- | 'ClientTopicError' captures all exceptions that can be raised when
-- constructing MQTT topics required by a client.
--
-- @since 1.0.0
data ClientTopicError
  = -- | Exception that is raised when the client generates a nonce that does
    -- not form a valid MQTT topic (this should be impossible).
    BadSessionIdTopicError Text
  | -- | Exception that is raised when preparing a request for RPC method with a
    -- name that does not form a valid MQTT topic.
    BadRPCMethodTopicError Text
  deriving stock (Eq, Ord)

-- | @since 1.0.0
instance Exception ClientTopicError

-- | @since 1.0.0
instance Show ClientTopicError where
  show e = case e of
    BadSessionIdTopicError x -> formatS ("session ID " ++ show x)
    BadRPCMethodTopicError x -> formatS ("method name " ++ show x)
    where
      formatS :: ShowS
      formatS x = shows ''ClientTopicError ": " ++ x ++ " forms invalid topic"
  {-# INLINE show #-}

-- | Generates a new randomized 128-bit nonce word to use as a fresh session ID
-- topic level.
--
-- /Note:/ Although it should __never__ happen, function can potentially throw
-- a 'BadSessionIdTopicError'.
--
-- >>> import qualified Crypto.Nonce -- from the package "nonce"
-- >>> makeSessionIdTopic =<< Crypto.Nonce.new
-- "fA6L7xKY6_-qa7k3g3J7DZ-e"
--
-- @since 1.0.0
makeSessionIdTopic :: Nonce.Generator -> IO TopicLevel
makeSessionIdTopic gen = do
  uuid <- Nonce.nonce128urlT gen
  -- The text produced by 'nonce128urlT' is base64url, which never contains
  -- the characters that 'textToTopicLevel' rejects.
  either (const (throwIO (BadSessionIdTopicError uuid))) pure (textToTopicLevel uuid)

-- | Constructs a session request topic for a given base topic, session ID, and
-- the 'MethodName' of the RPC requested.
--
-- /Note:/ This function will throw a 'BadRPCMethodTopicError' 'IO' exception
-- if the 'MethodName' provided would not form a valid MQTT topic.
--
-- >>> makeMethodRequestTopic "base.topic" (TopicLevel "BgHY9DxnsLj7-IEq4IxTgqMg") "/proto.package.ServiceName/MyRPC"
-- "base.topic/grpc/request/BgHY9DxnsLj7-IEq4IxTgqMg/proto-package-ServiceName/MyRPC"
--
-- >>> -- The method "/bad/#/topic" forms an invalid topic (contains a '#')
-- >>> makeMethodRequestTopic "base" (TopicLevel "sid") "/bad/#/topic"
-- *** Exception: Network.GRPC.MQTT.Client.ClientTopicError: method name "/bad/#/topic" forms invalid topic
--
-- @since 1.0.0
makeMethodRequestTopic :: Topic -> TopicLevel -> MethodName -> IO Topic
makeMethodRequestTopic baseTopic sid (MethodName nm) =
  -- Some MQTT implementations (for e.g. RabbitMQ) can't handle dots
  -- in topic names. We replace them with hyphens. This is unambiguous
  -- because hyphens cannot occur in method names.
  let escapeDots :: Text -> Text
      escapeDots = Text.map \case
        '.' -> '-'
        c -> c

      -- The leading '/' character is removed via @drop 1@, since the method
      -- name's levels are appended to the request topic's levels.
      methodTopic :: Either Topic.TopicNameError Topic
      methodTopic = mkTopicName . escapeDots . decodeUtf8 . ByteString.drop 1 $ nm

      requestPrefix :: Topic
      requestPrefix = baseTopic <> [MQTT.topic|grpc/request/+sid|]
   in case methodTopic of
        Left _ -> throwIO (BadRPCMethodTopicError (decodeUtf8 nm))
        Right ts -> pure (requestPrefix <> ts)
