{-# LANGUAGE BlockArguments #-}
{-# LANGUAGE DerivingVia #-}
{-# LANGUAGE GeneralizedNewtypeDeriving #-}
{-# LANGUAGE StandaloneKindSignatures #-}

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
    withSession,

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

    -- * Session Registry
    Sessions,
    SessionEntry (SessionLive, SessionClosed),
    newSessionsIO,
    lookupSession,
    closeSessions,

    -- * Session Handles
    SessionHandle
      ( SessionHandle,
        hdlThread,
        hdlRqtQueue,
        hdlHeartbeat
      ),
    cancelSessionHandle,

    -- ** Session Watchdog
    newWatchdogIO,

    -- * Session Config
    SessionConfig
      ( SessionConfig,
        cfgSessions,
        cfgLogger,
        cfgTopics,
        cfgMsgSize,
        cfgRateLimit,
        cfgMethods,
        cfgPublisher
      ),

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

import Control.Concurrent.Async (Async)
import Control.Concurrent.Async qualified as Async

import Control.Exception (mask_)

import Control.Monad.IO.Unlift (MonadUnliftIO, withRunInIO)

import Data.Time.Clock (NominalDiffTime)

import Data.HashMap.Strict qualified as HashMap
import Data.List (stripPrefix)
import Data.Map.Strict qualified as Map
import Data.Text qualified as Text

import GHC.Clock (getMonotonicTime)

import Network.MQTT.Topic (Filter, Topic (unTopic))
import Network.MQTT.Topic qualified as Topic

import UnliftIO.Exception (finally, handleAny)

import Relude

import System.Timeout qualified as System

----------------------------------------------------------------------------------

import Control.Concurrent.TOrderedQueue
  ( Sequenced,
    TOrderedQueue,
    newTOrderedQueue,
    writeTOrderedQueue,
  )

import Network.GRPC.MQTT.Core (Publisher, heartbeatPeriodSeconds)
import Network.GRPC.MQTT.Logging (Logger (..), RemoteClientLogger (..))
import Network.GRPC.MQTT.Logging qualified as Logging
import Network.GRPC.MQTT.Message (Request)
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

-- | Routes a request packet to the ambient session (identified by the session id
-- in 'cfgTopics'), starting the session if necessary.
--
--   * If the session is running, the packet is written to its request queue.
--
--   * If the session id is unknown, a new 'SessionHandle' is registered, the
--     packet is written to its request queue, and the inner function is run
--     with the handle on a new thread. When the inner function finishes, the
--     session is replaced by a tombstone (see 'SessionClosed').
--
--   * If the session has finished, or the registry has been closed by
--     'closeSessions', the packet is dropped.
--
-- Looking up, registering and writing the packet happen in one transaction, so
-- concurrent packets for a new session always start exactly one session.
--
-- @since 1.0.0
withSession :: Sequenced ByteString -> (SessionHandle -> Session ()) -> Session ()
withSession packet k = do
  config <- ask
  let sid = topicSid (cfgTopics config)
  let sessions = cfgSessions config
  route <- withRunInIO \runIO -> do
    now <- getMonotonicTime
    -- Masked so that a session can't be registered without its thread being
    -- spawned and recorded in 'hdlThread'.
    mask_ do
      result <- atomically (routePacket now sid packet sessions)
      case result of
        RouteCreated handle -> do
          thread <- Async.asyncWithUnmask \unmask ->
            unmask (runIO (runSession handle)) `finally` closeSession sid sessions
          atomically (putTMVar (hdlThread handle) thread)
        _ -> pure ()
      pure result
  case route of
    RouteDroppedFinished -> logDebug "session" "dropped request packet for finished session"
    RouteDroppedShutdown -> logDebug "session" "dropped request packet during shutdown"
    _ -> pure ()
  where
    runSession :: SessionHandle -> Session ()
    runSession handle =
      handleAny
        (logError "session terminated with exception" . toText . displayException)
        (k handle)

-- | Result of routing a request packet with 'routePacket'.
data Route
  = RouteDelivered
  | RouteCreated SessionHandle
  | RouteDroppedFinished
  | RouteDroppedShutdown

-- | Delivers a request packet to the session with the given id, registering a
-- new session if the id is unknown and the registry is open.
routePacket :: Double -> Topic -> Sequenced ByteString -> Sessions -> STM Route
routePacket now sid packet Sessions{sessionsMap, sessionsOpen} = do
  entries <- readTVar sessionsMap
  case Map.lookup sid entries of
    Just (SessionLive handle) -> do
      writeTOrderedQueue (hdlRqtQueue handle) packet
      pure RouteDelivered
    Just SessionClosed{} -> do
      writeTVar sessionsMap (Map.insert sid (SessionClosed (now + tombstonePeriod)) entries)
      pure RouteDroppedFinished
    Nothing -> do
      open <- readTVar sessionsOpen
      if not open
        then pure RouteDroppedShutdown
        else do
          handle <- newSessionHandle
          writeTOrderedQueue (hdlRqtQueue handle) packet
          writeTVar sessionsMap (Map.insert sid (SessionLive handle) (pruneTombstones now entries))
          pure (RouteCreated handle)

-- | Replaces a finished session with a tombstone.
closeSession :: Topic -> Sessions -> IO ()
closeSession sid Sessions{sessionsMap} = do
  now <- getMonotonicTime
  atomically (modifyTVar' sessionsMap (Map.insert sid (SessionClosed (now + tombstonePeriod))))

-- | Removes tombstones that have expired at the given time.
pruneTombstones :: Double -> Map Topic SessionEntry -> Map Topic SessionEntry
pruneTombstones now =
  Map.filter \case
    SessionLive _ -> True
    SessionClosed expiry -> now < expiry

-- | How long, in seconds, a tombstone outlives the last message received for
-- its session. This matches the remote client's session watchdog period: a
-- client that is still running sends a heartbeat at least this often.
tombstonePeriod :: Double
tombstonePeriod = realToFrac (3 * heartbeatPeriodSeconds)

-- Session - Logging ------------------------------------------------------------

-- | Modify a `RemoteClientLogger` to prefix log messages with the session ID
useSessionId :: Topic -> RemoteClientLogger -> RemoteClientLogger
useSessionId sid rcLogger@RemoteClientLogger{logger} = rcLogger{logger = prefixedLogger}
  where
    prefixedLogger = logger{runLog = \msg -> runLog logger ("[" <> unTopic sid <> "]: " <> msg)}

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
  topic <- Topic.unTopic <$> askMethodTopic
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
askControlFilter :: Session Filter
askControlFilter = Topic.makeControlFilter <$> asks (topicBase . cfgTopics)

-- | Like 'makeRequestFilter', but uses the base topic provided by session's
-- ambient 'SessionConfig'.
--
-- @since 1.0.0
askRequestFilter :: Session Filter
askRequestFilter = Topic.makeRequestFilter <$> asks (topicBase . cfgTopics)

-- Sessions ---------------------------------------------------------------------

-- | Registry of a remote client's sessions, keyed by session id.
--
-- @since 1.0.0
data Sessions = Sessions
  { sessionsMap :: TVar (Map Topic SessionEntry)
  , -- | 'False' once 'closeSessions' has run; no new sessions are started.
    sessionsOpen :: TVar Bool
  }

-- | A session registered in 'Sessions'.
--
-- @since 1.0.0
data SessionEntry
  = -- | A running session.
    SessionLive SessionHandle
  | -- | A tombstone for a finished session, which expires at the given
    -- 'getMonotonicTime'. Messages that arrive for a finished session (late
    -- packets, heartbeats, or duplicate deliveries) are dropped rather than
    -- starting a new session. Each such message pushes the expiry back.
    SessionClosed {-# UNPACK #-} !Double

-- | Creates an empty, open session registry.
--
-- @since 1.0.0
newSessionsIO :: IO Sessions
newSessionsIO = Sessions <$> newTVarIO Map.empty <*> newTVarIO True

-- | Looks up the session with the given id. If the session has finished, its
-- tombstone's expiry is pushed back.
--
-- @since 1.0.0
lookupSession :: Topic -> Sessions -> IO (Maybe SessionEntry)
lookupSession sid Sessions{sessionsMap} = do
  now <- getMonotonicTime
  atomically do
    entries <- readTVar sessionsMap
    case Map.lookup sid entries of
      Just SessionClosed{} -> do
        let entry = SessionClosed (now + tombstonePeriod)
        writeTVar sessionsMap (Map.insert sid entry entries)
        pure (Just entry)
      result -> pure result

-- | Stops new sessions from starting, then cancels every running session and
-- waits for each to finish.
--
-- @since 1.0.0
closeSessions :: Sessions -> IO ()
closeSessions Sessions{sessionsMap, sessionsOpen} = do
  handles <- atomically do
    writeTVar sessionsOpen False
    entries <- readTVar sessionsMap
    pure [handle | SessionLive handle <- Map.elems entries]
  Async.mapConcurrently_ cancelSessionHandle handles

-- SessionHandle ----------------------------------------------------------------

-- | A running session.
--
-- @since 1.0.0
data SessionHandle = SessionHandle
  { -- | The session's thread. Filled immediately after the session is
    -- registered.
    hdlThread :: TMVar (Async ())
  , hdlRqtQueue :: TOrderedQueue ByteString
  , hdlHeartbeat :: TMVar ()
  }

-- | Constructs a 'SessionHandle' whose thread has not yet been spawned.
newSessionHandle :: STM SessionHandle
newSessionHandle =
  SessionHandle
    <$> newEmptyTMVar
    <*> newTOrderedQueue
    <*> newTMVar ()

-- | Cancels the session's thread and waits for it to finish.
--
-- @since 1.0.0
cancelSessionHandle :: SessionHandle -> IO ()
cancelSessionHandle handle =
  Async.cancel =<< atomically (readTMVar (hdlThread handle))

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
  { cfgSessions :: Sessions
  , cfgLogger :: RemoteClientLogger
  , cfgTopics :: {-# UNPACK #-} !SessionTopic
  , cfgMsgSize :: {-# UNPACK #-} !Word32
  , cfgRateLimit :: Maybe Natural
  , cfgMethods :: MethodMap
  , cfgPublisher :: Publisher
  }
  deriving (Generic)

-- SessionTopic -----------------------------------------------------------------

-- | The 'SessionTopic' is a collection of single-level topics used by remote
-- client sessions. 'SessionTopic' conversion functions (such as 'toRqtTopic') can
-- be used to deconstruct a 'SessionTopic' into frequently used MQTT topic.
--
-- @since 1.0.0
data SessionTopic = SessionTopic
  { topicBase :: {-# UNPACK #-} !Topic
  , topicSid :: {-# UNPACK #-} !Topic
  , topicSvc :: {-# UNPACK #-} !Topic
  , topicRpc :: {-# UNPACK #-} !Topic
  }
  deriving (Eq, Generic, Show)

-- SessionTopic -----------------------------------------------------------------

-- | TODO
--
-- @since 1.0.0
fromRqtTopic :: Topic -> Topic -> Maybe SessionTopic
fromRqtTopic base topic = do
  ["grpc", "request", sid, escapedSvc, rpc] <- stripPrefix (Topic.split base) (Topic.split topic)

  let unescapeDots :: Text -> Text
      unescapeDots =
        Text.map \case
          '-' -> '.'
          c -> c

  svc <- Topic.mkTopic $ unescapeDots $ Topic.unTopic escapedSvc
  pure (SessionTopic base sid svc rpc)
