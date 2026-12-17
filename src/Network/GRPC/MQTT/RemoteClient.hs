{-# LANGUAGE QuasiQuotes #-}
{-# LANGUAGE RecordWildCards #-}
{-# LANGUAGE TemplateHaskell #-}
{-# LANGUAGE ViewPatterns #-}

-- |
-- Module      :  Network.GRPC.MQTT.RemoteClient
-- Copyright   :  (c) Arista Networks, 2022-2023
-- License     :  Apache License 2.0, see COPYING
--
-- Stability   :  stable
-- Portability :  non-portable (GHC extensions)
--
-- gRPC-MQTT remote clients.
--
-- @since 1.0.0
module Network.GRPC.MQTT.RemoteClient
  ( runRemoteClient,
    runRemoteClientWithConnect,
  )
where

---------------------------------------------------------------------------------

import Control.Concurrent (threadDelay)
import Control.Concurrent.Async qualified as Async

import Control.Concurrent.TOrderedQueue
  ( Sequenced (..),
    TOrderedQueue,
  )

import Control.Exception (bracket, finally, throwIO, try)
import Control.Exception.Safe (handleAny)

import Control.Monad.Except (MonadError, throwError)
import Control.Monad.IO.Unlift (withRunInIO)

import Data.Text qualified as Text
import Data.Traversable (for)

import Network.GRPC.LowLevel (GRPCIOError, StreamRecv, StreamSend)
import Network.GRPC.LowLevel.Op (WritesDone)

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

import Proto3.Suite qualified as Proto3

import Proto3.Wire.Decode qualified as Decode

import Relude hiding (reader)

import StmContainers.Map qualified as StmMap

import UnliftIO.Async (race_)
import UnliftIO.Exception qualified as UnliftIO

---------------------------------------------------------------------------------

import Network.GRPC.HighLevel.Extra (wireEncodeMetadataMap)

import Network.GRPC.MQTT.Core
  ( MQTTException (ConnectionLost),
    MQTTGRPCConfig (mqttMsgSizeLimit),
    connectMQTT,
    effectivePacketLimit,
    heartbeatPeriodSeconds,
    isMQTT5,
    makeRateLimiter,
    mkSequencedPublish,
    mqttPublishRateLimit,
    readSequenced,
    serverMaxPacketSize,
    subscribeOrThrow,
  )

import Network.GRPC.MQTT.Logging (RemoteClientLogger (..))
import Network.GRPC.MQTT.Logging qualified as Logger

import Network.GRPC.MQTT.Message qualified as Message
import Network.GRPC.MQTT.Message.AuxControl
  ( AuxControlMessage (AuxMessageAlive, AuxMessageTerminate),
  )
import Network.GRPC.MQTT.Message.Packet qualified as Packet
import Network.GRPC.MQTT.Message.Request qualified as Request
import Network.GRPC.MQTT.Message.Response qualified as Response
import Network.GRPC.MQTT.Message.Stream qualified as Stream


import Network.GRPC.MQTT.RemoteClient.Session
  ( Session,
    SessionConfig (..),
    SessionHandle (hdlHeartbeat, hdlRqtQueue),
    SessionTopic (topicBase, topicSid),
    askMethod,
    askMethodTopic,
    deliverToSession,
    fromRqtTopic,
    newWatchdogIO,
    runSessionIO,
    terminateSession,
  )
import Network.GRPC.MQTT.RemoteClient.Session qualified as Session

import Network.GRPC.MQTT.RateLimit (RateLimiter)

import Network.GRPC.MQTT.Serial (WireDecodeOptions, WireEncodeOptions)
import Network.GRPC.MQTT.Serial qualified as Serial
import Network.GRPC.MQTT.Topic
  ( TopicLevel (getTopicLevel),
    Topic,
    makeControlFilter,
    isClientResponseTopic,
    makeRequestFilter,
    makeResponseTopic,
    renderTopicName,
    topicUnder,
  )
import Network.GRPC.MQTT.Types (ClientHandler (..), MethodMap, RemoteResult (..))

import Network.GRPC.MQTT.Wrapping qualified as Wrapping

import Proto.Mqtt (RemoteError)
import Proto.Mqtt qualified as Proto

---------------------------------------------------------------------------------

-- | Run a client that handles incoming GRPC requests.
--
-- This returns once the MQTT connection is closed by this client, and throws
-- 'ConnectionLost' if the connection is closed for any other reason.
runRemoteClient ::
  -- | Logger for the client
  RemoteClientLogger ->
  -- | Configuration to establish an MQTT connection
  MQTTGRPCConfig ->
  -- | Base topic for messages
  Topic ->
  -- | GRPC method handlers
  MethodMap ->
  IO ()
runRemoteClient = runRemoteClientWithConnect connectMQTT disconnect

-- | Run a client that handles incoming GRPC requests. Unlike
-- 'runRemoteClient', the caller can supply custom MQTT client
-- initializer and finalizer functions.
runRemoteClientWithConnect ::
  -- | Initialize an MQTT client
  (MQTTGRPCConfig -> IO Client) ->
  -- | Disconnect an MQTT client
  (Client -> IO ()) ->
  -- | Logger for the client
  RemoteClientLogger ->
  -- | MQTT configuration
  MQTTGRPCConfig ->
  -- | Base topic for messages
  Topic ->
  -- | GRPC method handlers
  MethodMap ->
  IO ()
runRemoteClientWithConnect connect disconnect' rcLogger@RemoteClientLogger{logger} cfg baseTopic methods = do
  sessions <- StmMap.newIO
  limiter <- makeRateLimiter (mqttPublishRateLimit cfg)
  shutdown <- newEmptyTMVarIO
  -- Sessions still running when the receive loop ends are told to stop, so
  -- that no handler runs after this client has returned.
  bracket (connect cfg) disconnect' \client -> do
    packetMax <- serverMaxPacketSize client
    let gateway :: Gateway
        gateway = Gateway{gwSessions = sessions, gwLimiter = limiter, gwPacketMax = packetMax, gwShutdown = shutdown}
    subRemoteClient client baseTopic
    receiveLoop gateway client `finally` atomically (void (tryPutTMVar shutdown ()))
  where
    -- Receives each message and passes it to 'handleGateway', until the
    -- connection closes. This is the only thread that receives from the
    -- client, so 'handleGateway' must never block.
    receiveLoop :: Gateway -> Client -> IO ()
    receiveLoop gateway client =
      try (receive client) >>= \case
        Left (ConnectionClosed ClosedByUser) -> pure ()
        Left (ConnectionClosed reason) -> throwIO (ConnectionLost reason)
        Right message -> do
          handleGateway gateway client message
          receiveLoop gateway client

    handleGateway :: Gateway -> Client -> MQTT.Message Topic PublishProperties -> IO ()
    handleGateway gateway client message = do
      let topic = MQTT.messageTopic message
      let msg = getPayload (MQTT.messagePayload message)
      let props = MQTT.messageProperties message
      handleAny handleError do
        case fromRqtTopic baseTopic topic of
          Nothing -> case topicUnder baseTopic topic of
            Just [MQTT.topic|grpc/session/+sessionId/control|] ->
              atomically (StmMap.lookup (makeResponseTopic baseTopic sessionId) (gwSessions gateway)) >>= \case
                Nothing ->
                  let logmsg :: Text
                      logmsg = "Recieved control for non-existent session: " <> getTopicLevel sessionId
                   in Logger.logErr logger logmsg
                Just sessionHandle -> do
                  handleControlMessage (Session.useSessionId sessionId rcLogger) sessionHandle msg
            _ ->
              -- TODO: FIXME: handle parse errors with a RemoteError response along
              -- with the following log message.
              let logmsg :: Text
                  logmsg = "Failed to parse topic: " <> renderTopicName topic
               in Logger.logErr logger logmsg
          -- 'fromRqtTopic' only parses topics under the base topic.
          Just topics -> do
            (responseTopic, responseProperties) <-
              responseRoute client props (makeResponseTopic (topicBase topics) (topicSid topics))
            publisher <- mkSequencedPublish client (gwLimiter gateway) responseTopic responseProperties
            let config =
                  SessionConfig
                    { cfgSessions = gwSessions gateway
                    , cfgLogger = Session.useSessionId (topicSid topics) rcLogger
                    , cfgTopics = topics
                    , cfgMsgSize =
                        effectivePacketLimit (gwPacketMax gateway) (mqttMsgSizeLimit cfg) responseTopic responseProperties
                    , cfgMethods = methods
                    , cfgPublisher = publisher
                    , cfgShutdown = gwShutdown gateway
                    }

            let packet :: Sequenced ByteString
                packet = readSequenced props msg

            runSessionIO (deliverToSession packet (liftIO . handleNewSession config)) config

    -- The topic to publish a session's responses to, and the properties to
    -- publish them with, given the properties of a request message and the
    -- session's own response topic.
    --
    -- An MQTT 5.0 client names a Response Topic in its requests, and tells its
    -- sessions apart by the Correlation Data that the responses copy from the
    -- request. A Response Topic is only used if it is a client response topic
    -- of this remote client's base topic, so that a request cannot direct
    -- responses to any other topic. Requests without one, such as those of an
    -- MQTT 3.1.1 client, are answered on the session's own response topic.
    responseRoute :: Client -> PublishProperties -> Topic -> IO (Topic, PublishProperties)
    responseRoute client props sessionTopic
      | isMQTT5 client
      , Just requested <- propResponseTopic props =
          if isClientResponseTopic baseTopic requested
            then pure (requested, defaultPublishProperties{propCorrelationData = propCorrelationData props})
            else do
              Logger.logWarn logger ("Ignored a response topic outside of the base topic: " <> renderTopicName requested)
              pure (sessionTopic, defaultPublishProperties)
      | otherwise = pure (sessionTopic, defaultPublishProperties)

    handleError :: SomeException -> IO ()
    handleError err = do
      let prefix = "Network.GRPC.MQTT.RemoteClient.runRemoteClient: "
      let errmsg = "caught exception: " ++ displayException err
      Logger.logErr logger (Text.pack (prefix ++ errmsg))

-- | The state shared by the receive loop and the sessions it starts.
data Gateway = Gateway
  { -- | The live sessions, keyed by response topic.
    gwSessions :: StmMap.Map Topic SessionHandle
  , -- | The publish rate limiter shared by the sessions' publishes.
    gwLimiter :: Maybe RateLimiter
  , -- | The broker's Maximum Packet Size, see 'serverMaxPacketSize'.
    gwPacketMax :: Maybe Word32
  , -- | Filled when the receive loop ends, to stop every session.
    gwShutdown :: TMVar ()
  }

subRemoteClient :: Client -> Topic -> IO ()
subRemoteClient client baseTopic =
  subscribeOrThrow client (makeRequestFilter baseTopic :| [makeControlFilter baseTopic])

---------------------------------------------------------------------------------

handleNewSession :: SessionConfig -> SessionHandle -> IO ()
handleNewSession config handle = handleWithHeartbeat
  where
    handleWithHeartbeat :: IO ()
    handleWithHeartbeat = Async.race_ runSession runHeartbeat

    runSession :: IO ()
    runSession = runSessionIO (handleRequest handle) config

    runHeartbeat :: IO ()
    runHeartbeat = do
      let period'sec = 3 * heartbeatPeriodSeconds
      newWatchdogIO period'sec (hdlHeartbeat handle)
      Logger.logWarn (logger (cfgLogger config)) "Watchdog timed out"

-- | Handles AuxControl signals from the "/control" topic. This runs on the
-- thread that receives MQTT messages, so it must not block.
handleControlMessage :: RemoteClientLogger -> SessionHandle -> ByteString -> IO ()
handleControlMessage RemoteClientLogger{logger} handle msg =
  let result :: Either Decode.ParseError AuxControlMessage
      result = Proto3.fromByteString msg
   in case result of
        Right AuxMessageTerminate -> do
          Logger.logInfo logger "Received terminate message"
          atomically (terminateSession handle)
        Right AuxMessageAlive -> do
          Logger.logDebug logger "Received heartbeat message"
          atomically do
            _ <- tryPutTMVar (hdlHeartbeat handle) ()
            pure ()
        Right unknown -> do
          Logger.logWarn logger $ "Received unknown control message" <> show unknown
        Left other -> do
          Logger.logErr logger $ "Failed to parse control message: " <> show other

-- | TODO
--
-- @since 1.0.0
handleRequest :: SessionHandle -> Session ()
handleRequest handle = do
  let queue = hdlRqtQueue handle

  runExceptT (Request.makeRequestReader queue) >>= \case
    Left err -> do
      Session.logError "wire parse error encountered parsing Request" (show err)
      publishRemoteError Serial.defaultEncodeOptions (Message.toRemoteError err)
    Right request@Request.Request{..} -> do
      let encodeOptions = Serial.makeRemoteEncodeOptions options
      let decodeOptions = Serial.makeClientDecodeOptions options

      method <- askMethodTopic
      Session.logRequest (renderTopicName method) request

      reportHandlerFailure encodeOptions $ dispatchClientHandler \case
        ClientUnaryHandler k -> do
          result <- liftIO (k message timeout metadata)
          publishClientResponse encodeOptions result
        ClientClientStreamHandler k -> do
          result <- withRunInIO \runIO -> do
            let sender = makeClientStreamSender queue encodeOptions decodeOptions
            k timeout metadata (runIO . sender)
          publishClientResponse encodeOptions result
        ClientServerStreamHandler k -> do
          result <- withRunInIO \runIO -> do
            k message timeout metadata \_ ms recv -> runIO do
              publishPackets (toStrict $ wireEncodeMetadataMap ms)
              makeServerStreamReader encodeOptions recv
          publishClientResponse encodeOptions result
        ClientBiDiStreamHandler k -> do
          result <- withRunInIO \runIO -> do
            k timeout metadata \_ getMetadata recv send done ->
              liftIO getMetadata >>= either throwIO \ms -> runIO do
                publishPackets (toStrict $ wireEncodeMetadataMap ms)
                let reader = makeServerStreamReader encodeOptions recv
                    sender = makeServerStreamSender queue encodeOptions decodeOptions send done
                 in -- The call ends when the server's stream does, even if
                    -- the client has not ended its own stream: the sender
                    -- would otherwise wait for it forever.
                    race_ (sender >> liftIO (forever (threadDelay maxBound))) reader
          publishClientResponse encodeOptions result

-- | Runs a request's handler. If it throws a synchronous exception, the
-- exception is published to the client as a 'RemoteError' and then rethrown,
-- so that the client does not wait for a response until its timeout.
reportHandlerFailure :: WireEncodeOptions -> Session () -> Session ()
reportHandlerFailure options action =
  action `UnliftIO.catchAny` \err -> do
    -- A failure to publish the error must not replace the handler's exception.
    UnliftIO.handleAny (\_ -> pure ()) do
      publishRemoteError options (Wrapping.remoteError (toLText (displayException err)))
    UnliftIO.throwIO err

dispatchClientHandler :: (ClientHandler -> Session ()) -> Session ()
dispatchClientHandler k = do
  maybe onError k =<< askMethod
  where
    -- FIXME: The error message's details are lost in transit to the client.
    onError :: Session ()
    onError = do
      mthTopic <- askMethodTopic
      Session.logError "made request to unknown RPC" (renderTopicName mthTopic)
      -- When a non-existent 'ClientHandler' is requested, this remote error
      -- is sent bad reporting:
      --   1. That gRPC a call error occured.
      --   2. The name of the bad call that was requested.
      --   3. A gRPC status code 12 for an "unimplemented" call as per gRPC status
      --      code docs: https://grpc.github.io/grpc/core/md_doc_statuscodes.html
      let etype = Proto3.Enumerated (Right Proto.RErrorIOGRPCCallError)
          ecall = fromStrict ("/" <> renderTopicName mthTopic)
          extra = Just (Proto.RemoteErrorExtraStatusCode 12)
       in publishRemoteError
            Serial.defaultEncodeOptions
            (Proto.RemoteError etype ecall extra)

---------------------------------------------------------------------------------

publishClientResponse ::
  WireEncodeOptions ->
  RemoteResult s ->
  Session ()
publishClientResponse options result = do
  publisher <- asks cfgPublisher
  packetSizeLimit <- asks cfgMsgSize

  Session.logResponse result

  Response.makeResponseSender publisher packetSizeLimit options result

publishPackets :: ByteString -> Session ()
publishPackets message = do
  publish <- asks cfgPublisher
  packetSizeLimit <- asks cfgMsgSize

  Session.logDebug "publishing message as packets" (show message)

  Packet.makePacketSender packetSizeLimit (liftIO . publish) message

publishGRPCIOError :: WireEncodeOptions -> GRPCIOError -> Session ()
publishGRPCIOError options err =
  publishRemoteError options (Wrapping.toRemoteError err)

-- | Encodes the given 'RemoteError', and publishes it to the topic provided.
--
-- @since 1.0.0
publishRemoteError :: WireEncodeOptions -> RemoteError -> Session ()
publishRemoteError options err = do
  -- TODO: note why remote error cannot take encoding options
  let response = Proto.WrappedResponse $ Just $ Proto.WrappedResponseOrErrorError err
  publisher <- asks cfgPublisher
  packetSizeLimit <- asks cfgMsgSize

  Session.logError "publishing remote error as packets" (show response)

  Response.makeErrorResponseSender publisher packetSizeLimit options err

---------------------------------------------------------------------------------

handleStreamSend :: WireEncodeOptions -> StreamSend a -> a -> Session ()
handleStreamSend options send x = do
  result <- liftIO (send x)
  case result of
    Right () -> pure ()
    Left err -> do
      Session.logError "gRPC IO error encountered handling StreamSend" (show err)
      publishGRPCIOError options err

handleWritesDone :: WireEncodeOptions -> WritesDone -> Session ()
handleWritesDone options done =
  liftIO done >>= \case
    Right () -> pure ()
    Left err -> do
      Session.logError "gRPC IO error encountered handling WritesDone" (show err)
      publishGRPCIOError options err

---------------------------------------------------------------------------------

makeServerStreamSender ::
  TOrderedQueue ByteString ->
  WireEncodeOptions ->
  WireDecodeOptions ->
  StreamSend ByteString ->
  WritesDone ->
  Session ()
makeServerStreamSender queue encodeOptions decodeOptions sender done = do
  reader <- makeClientStreamReader @_ queue decodeOptions
  fix \loop -> do
    runExceptT reader >>= \case
      Left err -> do
        handleWritesDone encodeOptions done
        publishRemoteError encodeOptions err
      Right Nothing ->
        handleWritesDone encodeOptions done
      Right (Just x) -> do
        handleStreamSend encodeOptions sender x
        loop

makeServerStreamReader ::
  WireEncodeOptions ->
  StreamRecv ByteString ->
  Session ()
makeServerStreamReader options recv = do
  (send, done) <- makeStreamSender
  fix \loop ->
    liftIO recv >>= \case
      Left err -> do
        Session.logError "server stream reader: encountered error reading chunk" (show err)
        done
        publishGRPCIOError options err
      Right Nothing -> do
        Session.logDebug "server stream sender" "done"
        done
      Right (Just x) ->
        let message :: ByteString
            message = Message.mapEncodeOptions options x
         in send message >> loop
  where
    makeStreamSender :: Session (ByteString -> Session (), Session ())
    makeStreamSender = do
      publish <- asks cfgPublisher
      packetSizeLimit <- asks cfgMsgSize
      Stream.makeStreamBatchSender packetSizeLimit options \chunk -> do
        Session.logDebug "publish server stream chunk as bytes" (show chunk)
        liftIO (publish chunk)

---------------------------------------------------------------------------------

makeClientStreamReader ::
  (MonadError RemoteError m, MonadIO m) =>
  TOrderedQueue ByteString ->
  WireDecodeOptions ->
  Session (m (Maybe ByteString))
makeClientStreamReader queue options = do
  reader <- Stream.makeStreamReader queue options
  withRunInIO \runIO -> pure do
    result <- runExceptT reader
    case result of
      Left err -> do
        liftIO $ runIO do
          Session.logError "client stream reader: encountered error reading chunk" (show err)
        throwError err
      Right chunk -> do
        liftIO $ runIO do
          Session.logDebug "client stream reader: read chunk" (show chunk)
        for chunk \bytes -> do
          runExceptT (Message.mapDecodeOptions options bytes) >>= \case
            Left err -> throwError (Message.toRemoteError err)
            Right rx -> pure rx

-- | The client's chunks are decoded with the options of the client's request
-- (its client-side compression level), which is what 'handleRequest' passes.
makeClientStreamSender ::
  TOrderedQueue ByteString ->
  WireEncodeOptions ->
  WireDecodeOptions ->
  StreamSend ByteString ->
  Session ()
makeClientStreamSender queue encodeOptions decodeOptions sender = do
  reader <- makeClientStreamReader queue decodeOptions
  fix \loop ->
    runExceptT reader >>= \case
      Left err -> publishRemoteError encodeOptions err
      Right Nothing -> Session.logDebug "client stream sender" "done"
      Right (Just x) -> do
        Session.logDebug "client stream sender" "sending chunk"
        handleStreamSend encodeOptions sender x
        loop
