{-# LANGUAGE BlockArguments #-}
{-# LANGUAGE DerivingVia #-}
{-# LANGUAGE GeneralizedNewtypeDeriving #-}
{-# LANGUAGE QuasiQuotes #-}
{-# LANGUAGE StandaloneKindSignatures #-}
{-# LANGUAGE ViewPatterns #-}

-- |
-- Module      :  Network.GRPC.MQTT.RemoteClient.Session
-- Copyright   :  (c) Arista Networks, 2022-2023
-- License     :  Apache License 2.0, see COPYING
--
-- Stability   :  stable
-- Portability :  non-portable (GHC extensions)
--
-- @since 1.0.0
module Network.GRPC.MQTT.RemoteClient.Session
  ( -- * Session
    Session (Session),
    runSessionIO,
    deliverToSession,

    -- ** Logging
    useSessionId,
    logInfo,
    logError,
    logDebug,
    logRequest,
    logResponse,

    -- ** Service Methods
    askMethod,
    askMethodKey,

    -- ** Topics
    askMethodTopic,
    askRequestTopic,
    askResponseTopic,

    -- ** Filters
    askRequestFilter,
    askControlFilter,

    -- * Session Handles
    SessionHandle
      ( SessionHandle,
        hdlRqtQueue,
        hdlHeartbeat,
        hdlTerminate,
        hdlClosed
      ),
    terminateSession,

    -- ** Session Watchdog
    newWatchdogIO,

    -- * Session Config
    SessionConfig
      ( SessionConfig,
        cfgSessions,
        cfgLogger,
        cfgTopics,
        cfgMsgSize,
        cfgShutdown,
        cfgMethods,
        cfgPublisher
      ),
    insertSessionM,
    lookupSessionM,
    deleteSessionM,

    -- * Session Topics
    SessionTopic
      ( SessionTopic,
        topicBase,
        topicSid,
        topicSvc,
        topicRpc
      ),

    -- ** Topics
    fromRqtTopic,
  )
where

----------------------------------------------------------------------------------

import Control.Monad.IO.Unlift (MonadUnliftIO)

import Data.Time.Clock (NominalDiffTime)

import Data.HashMap.Strict qualified as HashMap
import Data.Text qualified as Text

import Focus qualified

import Network.MQTT.Topic.TH qualified as MQTT

import StmContainers.Map qualified as StmMap

import UnliftIO.Async (async, race_)
import UnliftIO.Exception (catch, finally, throwIO)

import Control.Concurrent.STM (orElse)
import Control.Exception (SomeAsyncException)

import Relude

import System.Timeout qualified as System

----------------------------------------------------------------------------------

import Control.Concurrent.TOrderedQueue
  ( Sequenced,
    TOrderedQueue,
    newTOrderedQueueIO,
    writeTOrderedQueue,
  )

import Network.GRPC.MQTT.Core (Publisher, heartbeatPeriodSeconds)
import Network.GRPC.MQTT.Logging (Logger (..), RemoteClientLogger (..))
import Network.GRPC.MQTT.Logging qualified as Logging
import Network.GRPC.MQTT.Message (Request)
import Network.GRPC.MQTT.Topic
  ( TopicFilter,
    TopicLevel (TopicLevel, getTopicLevel),
    Topic,
    renderTopicName,
  )
import Network.GRPC.MQTT.Topic qualified as Topic
import Network.GRPC.MQTT.Types (ClientHandler, MethodMap, RemoteResult)

-- Session ----------------------------------------------------------------------

-- | TODO
--
-- @since 1.0.0
newtype Session a = Session
  {unSession :: ReaderT SessionConfig IO a}
  deriving
    (Functor, Applicative, Monad)
    via ReaderT SessionConfig IO
  deriving
    (MonadIO, MonadUnliftIO, MonadReader SessionConfig)
    via ReaderT SessionConfig IO

-- | Evaluates a 'Session' with the given 'SessionConfig'.
--
-- @since 1.0.0
runSessionIO :: Session a -> SessionConfig -> IO a
runSessionIO session = runReaderT (unSession session)

-- | Delivers a request packet to the session with the ambient session ID.
--
--   * If the session already has a 'SessionHandle', the packet is written to
--     its request queue.
--
--   * Otherwise a new 'SessionHandle' is registered under the session's
--     response topic and
--     the packet is written to its request queue, in the same STM transaction
--     as the lookup. Only then is the inner function started, in a new
--     thread, with the new 'SessionHandle'.
--
-- Registering the handle before the session's thread starts means that a
-- second packet for a new session always finds the session, instead of
-- starting another one.
--
-- Once the inner function yields a result or fails, the 'SessionHandle' is
-- closed, and it is freed from the sessions map when the session's client has
-- sent no heartbeat for three heartbeat periods. A packet delivered to a
-- closed session is dropped. A session ended with 'terminateSession', or by
-- the remote client stopping, is freed at once.
--
-- @since 2.0.0
deliverToSession :: Sequenced ByteString -> (SessionHandle -> Session ()) -> Session ()
deliverToSession packet k = do
  sessions <- asks cfgSessions
  sessionKey <- askResponseTopic
  fresh <- liftIO newSessionHandleIO
  (isNew, isClosed) <- liftIO $ atomically do
    (isNew, handle) <-
      StmMap.focus
        (Focus.cases ((True, fresh), Focus.Set fresh) \existing -> ((False, existing), Focus.Leave))
        sessionKey
        sessions
    isClosed <- readTVar (hdlClosed handle)
    unless isClosed (writeTOrderedQueue (hdlRqtQueue handle) packet)
    pure (isNew, isClosed)
  when isClosed do
    logDebug "session" "dropped a packet that arrived after the session ended"
  when isNew do
    shutdown <- asks cfgShutdown
    let stopped :: Session ()
        stopped = liftIO (atomically (readTMVar (hdlTerminate fresh) `orElse` readTMVar shutdown))

    -- Once its handler has ended, the session stays registered, closed, for
    -- as long as its client sends heartbeats. A packet that arrives late is
    -- then dropped, instead of starting a session that would wait forever
    -- for the start of a request. A session that was told to stop does not
    -- linger: 'stopped' has already happened.
    let linger :: Session ()
        linger = do
          liftIO (atomically (writeTVar (hdlClosed fresh) True))
          race_ (liftIO (newWatchdogIO (3 * heartbeatPeriodSeconds) (hdlHeartbeat fresh))) stopped

    void $ async do
      ( ((race_ (k fresh) stopped >> logDebug "session" "ended") `catch` logSessionFailure)
          >> linger
        )
        `finally` deleteSessionM sessionKey
  where
    -- A failure of the session's handler is logged, since nothing else
    -- waits for the session's thread. Asynchronous exceptions, such as the
    -- cancellation of a session at shutdown, are not failures and propagate.
    logSessionFailure :: SomeException -> Session ()
    logSessionFailure err
      | isJust (fromException @SomeAsyncException err) = throwIO err
      | otherwise = logError "session" ("failed: " <> show err)

-- | Querys the ambient sessions map for the session with the given response
-- topic.
--
-- @since 1.0.0
lookupSessionM :: Topic -> Session (Maybe SessionHandle)
lookupSessionM key = do
  sessions <- asks cfgSessions
  liftIO (atomically (StmMap.lookup key sessions))

-- | Registers a new 'SessionHandle' under the given response topic with the
-- ambient sessions map.
--
-- @since 1.0.0
insertSessionM :: Topic -> SessionHandle -> Session ()
insertSessionM key handle = do
  sessions <- asks cfgSessions
  liftIO (atomically (StmMap.insert handle key sessions))

-- | Frees the 'SessionHandle' registered under the given response topic from
-- the ambient sessions map, if one exists.
--
-- @since 1.0.0
deleteSessionM :: Topic -> Session ()
deleteSessionM key = do
  sessions <- asks cfgSessions
  liftIO (atomically (StmMap.delete key sessions))

-- Session - Logging ------------------------------------------------------------

-- | Modify a `RemoteClientLogger` to prefix log messages with the session ID
useSessionId :: TopicLevel -> RemoteClientLogger -> RemoteClientLogger
useSessionId sid rcLogger@RemoteClientLogger{logger} = rcLogger{logger = prefixedLogger}
  where
    prefixedLogger = logger{runLog = \msg -> runLog logger ("[" <> getTopicLevel sid <> "]: " <> msg)}

-- | Write a request to the ambient session's logger.
--
-- @since 1.0.0
logRequest :: (MonadReader SessionConfig m, MonadIO m) => Text -> Request ByteString -> m ()
logRequest method request = do
  RemoteClientLogger{formatRequest, logger} <- asks cfgLogger
  let msg = formatRequest (verbosity logger) method request
  logInfo "Request" msg

-- | Write a response to the ambient session's logger.
--
-- @since 1.0.0
logResponse :: (MonadReader SessionConfig m, MonadIO m) => RemoteResult s -> m ()
logResponse response = do
  RemoteClientLogger{formatResponse, logger} <- asks cfgLogger
  let msg = formatResponse (verbosity logger) response
  logInfo "Response" msg

-- | Write a info log to the ambient session's logger.
--
-- @since 1.0.0
logInfo :: (MonadReader SessionConfig m, MonadIO m) => Text -> Text -> m ()
logInfo ctx msg = do
  logger <- asks (logger . cfgLogger)
  Logging.logInfo logger ("info: " <> ctx <> ": " <> msg)

-- | Write a debug log to the ambient session's logger.
--
-- @since 1.0.0
logDebug :: (MonadReader SessionConfig m, MonadIO m) => Text -> Text -> m ()
logDebug ctx msg = do
  logger <- asks (logger . cfgLogger)
  Logging.logDebug logger ("debug: " <> ctx <> ": " <> msg)

-- | Write an error log to the ambient session's logger.
--
-- @since 1.0.0
logError :: (MonadReader SessionConfig m, MonadIO m) => Text -> Text -> m ()
logError ctx msg = do
  logger <- asks (logger . cfgLogger)
  Logging.logErr logger ("error: " <> ctx <> ": " <> msg)

-- 'Session' ---------------------------------------------------------------------

-- $session-methods

-- | Queries the session's method map for the 'ClientHandler' mapped to the
-- session's service and RPC name.
--
-- @since 1.0.0
askMethod :: Session (Maybe ClientHandler)
askMethod =
  HashMap.lookup
    <$> askMethodKey
    <*> asks cfgMethods

-- | TODO
--
-- @since 1.0.0
askMethodKey :: Session ByteString
askMethodKey = do
  -- 'askMethodTopic' renders the topic as "service/rpc", but a session's
  -- 'MethodMap' maps 'ByteString' keys of the form:
  --
  -- prop> askMethodKey ~ pure "/service/rpc"
  topic <- renderTopicName <$> askMethodTopic
  pure ("/" <> encodeUtf8 topic)

-- Session - MQTT Topics --------------------------------------------------------

-- | TODO
--
-- @since 1.0.0
askMethodTopic :: Session Topic
askMethodTopic =
  Topic.makeRPCMethodTopic
    <$> asks (topicSvc . cfgTopics)
    <*> asks (topicRpc . cfgTopics)

-- | TODO
--
-- @since 1.0.0
askRequestTopic :: Session Topic
askRequestTopic =
  Topic.makeRequestTopic
    <$> asks (topicBase . cfgTopics)
    <*> asks (topicSid . cfgTopics)
    <*> asks (topicSvc . cfgTopics)
    <*> asks (topicRpc . cfgTopics)

-- | TODO
--
-- @since 1.0.0
askResponseTopic :: Session Topic
askResponseTopic =
  Topic.makeResponseTopic
    <$> asks (topicBase . cfgTopics)
    <*> asks (topicSid . cfgTopics)

-- Session - MQTT Filters -------------------------------------------------------

-- | Like 'makeControlFilter', but uses the base topic provided by session's
-- ambient 'SessionConfig'.
--
-- @since 1.0.0
askControlFilter :: Session TopicFilter
askControlFilter = Topic.makeControlFilter <$> asks (topicBase . cfgTopics)

-- | Like 'makeRequestFilter', but uses the base topic provided by session's
-- ambient 'SessionConfig'.
--
-- @since 1.0.0
askRequestFilter :: Session TopicFilter
askRequestFilter = Topic.makeRequestFilter <$> asks (topicBase . cfgTopics)

-- SessionHandle ----------------------------------------------------------------

-- | The state shared between a session's thread and the thread that
-- dispatches MQTT messages to sessions.
--
-- @since 1.0.0
data SessionHandle = SessionHandle
  { -- | The session's request packets.
    hdlRqtQueue :: TOrderedQueue ByteString
  , -- | Filled by each heartbeat the session receives.
    hdlHeartbeat :: TMVar ()
  , -- | Filled to end the session; see 'terminateSession'.
    hdlTerminate :: TMVar ()
  , -- | Whether the session's handler has ended. The packets of a closed
    -- session are dropped.
    hdlClosed :: TVar Bool
  }

-- | Constructs a new 'SessionHandle'.
--
-- @since 1.0.0
newSessionHandleIO :: IO SessionHandle
newSessionHandleIO =
  SessionHandle
    <$> newTOrderedQueueIO
    <*> newTMVarIO ()
    <*> newEmptyTMVarIO
    <*> newTVarIO False

-- | Ends the session: its thread is cancelled and its handle freed from the
-- sessions map. This does not wait for the session's thread to finish.
--
-- @since 2.0.0
terminateSession :: SessionHandle -> STM ()
terminateSession handle = void (tryPutTMVar (hdlTerminate handle) ())

-- | TODO
--
-- @since 1.0.0
newWatchdogIO :: NominalDiffTime -> TMVar () -> IO ()
newWatchdogIO period'sec var = do
  -- 'NominalDiffTime' is measured in unit-seconds. Here @period'sec@ is converted
  -- to microseconds (1/10^6 seconds) to be compatible with 'System.timeout'.
  let period'usec :: NominalDiffTime
      period'usec = period'sec * 1e6
   in heartbeatIO (floor period'usec) var
  where
    heartbeatIO :: Int -> TMVar () -> IO ()
    heartbeatIO usec x = do
      signal <- System.timeout usec do
        atomically (takeTMVar x)
      case signal of
        Nothing -> pure ()
        Just () -> heartbeatIO usec x

-- SessionConfig ----------------------------------------------------------------

-- | TODO
--
-- @since 1.0.0
data SessionConfig = SessionConfig
  { -- | The live sessions, keyed by each session's response topic
    -- ('Topic.makeResponseTopic'). Every operation on the map, including
    -- adding or removing a session, is part of the enclosing STM transaction.
    cfgSessions :: StmMap.Map Topic SessionHandle
  , cfgLogger :: RemoteClientLogger
  , cfgTopics :: {-# UNPACK #-} !SessionTopic
  , cfgMsgSize :: {-# UNPACK #-} !Word32
  , cfgMethods :: MethodMap
  , cfgPublisher :: Publisher
  , -- | Filled when the remote client stops. Sessions still running then are
    -- stopped, as if they had been terminated.
    cfgShutdown :: TMVar ()
  }
  deriving (Generic)

-- SessionTopic -----------------------------------------------------------------

-- | The 'SessionTopic' is a collection of single-level topics used by remote
-- client sessions. 'SessionTopic' conversion functions (such as 'toRqtTopic') can
-- be used to deconstruct a 'SessionTopic' into frequently used MQTT topic.
--
-- @since 1.0.0
data SessionTopic = SessionTopic
  { topicBase :: !Topic
  , topicSid :: {-# UNPACK #-} !TopicLevel
  , topicSvc :: {-# UNPACK #-} !TopicLevel
  , topicRpc :: {-# UNPACK #-} !TopicLevel
  }
  deriving (Eq, Generic, Show)

-- SessionTopic -----------------------------------------------------------------

-- | Parses a request topic of the form
-- @base/grpc/request/{sid}/{svc}/{rpc}@ for the given base topic. The dots of
-- the service name, which the client escapes as @-@, are restored.
--
-- >>> fromRqtTopic "base" "base/grpc/request/sid/my-service/Method"
-- Just (SessionTopic {topicBase = "base", topicSid = "sid", topicSvc = "my.service", topicRpc = "Method"})
--
-- @since 1.0.0
fromRqtTopic :: Topic -> Topic -> Maybe SessionTopic
fromRqtTopic base topic = do
  [MQTT.topic|grpc/request/+sid/+escapedSvc/+rpc|] <- Topic.topicUnder base topic

  let unescapeDots :: Text -> Text
      unescapeDots =
        Text.map \case
          '-' -> '.'
          c -> c

  -- Replacing '-' with '.' cannot make a valid topic level invalid.
  let svc = TopicLevel (unescapeDots (getTopicLevel escapedSvc))
  pure (SessionTopic base sid svc rpc)
