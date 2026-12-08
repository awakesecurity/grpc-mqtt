module Test.Network.GRPC.MQTT.RemoteClient.Session
  ( -- * Test Tree
    tests,
  )
where

--------------------------------------------------------------------------------

import Test.Tasty (TestTree, testGroup)
import Test.Tasty.HUnit (Assertion, assertBool, assertFailure, testCase, (@?=))

--------------------------------------------------------------------------------

import Control.Concurrent (threadDelay)
import Control.Concurrent.Async (Async)
import Control.Concurrent.Async qualified as Async
import Control.Exception (throwIO)

import Data.Text qualified as Text

import Network.MQTT.Topic (Topic)

import Relude

import System.IO.Error (userError)
import System.Timeout (timeout)

--------------------------------------------------------------------------------

import Control.Concurrent.TOrderedQueue
  ( SequenceId (SequenceId),
    Sequenced (Sequenced),
    readTOrderedQueue,
  )

import Network.GRPC.MQTT.Logging
  ( Logger (Logger),
    RemoteClientLogger (logger),
    Verbosity (Debug),
    defaultRemoteClientLogger,
  )
import Network.GRPC.MQTT.RemoteClient.Session
  ( Session,
    SessionConfig (..),
    SessionEntry (SessionClosed, SessionLive),
    SessionHandle (hdlRqtQueue, hdlThread),
    SessionTopic (SessionTopic),
    Sessions,
    closeSessions,
    lookupSession,
    newSessionsIO,
    runSessionIO,
    withSession,
  )

--------------------------------------------------------------------------------

tests :: TestTree
tests =
  testGroup
    "Network.GRPC.MQTT.RemoteClient.Session"
    [ testCase "ConcurrentCreation" testConcurrentCreation
    , testCase "Close" testClose
    , testCase "Tombstone" testTombstone
    , testCase "LogException" testLogException
    ]

-- | Concurrent packets for a new session start exactly one session, which
-- receives every packet in order.
testConcurrentCreation :: Assertion
testConcurrentCreation = do
  sessions <- newSessionsIO
  (config, _) <- newConfig sessions "sid"
  starts <- newTVarIO (0 :: Int)
  received <- newEmptyTMVarIO

  let count :: Int
      count = 100

  let payloads :: [ByteString]
      payloads = map show [0 .. count - 1]

  let body :: SessionHandle -> Session ()
      body handle = liftIO do
        atomically (modifyTVar' starts (+ 1))
        xs <- replicateM count (atomically (readTOrderedQueue (hdlRqtQueue handle)))
        atomically (putTMVar received xs)

  Async.forConcurrently_ (reverse (zip [0 ..] payloads)) \(i, x) ->
    runSessionIO (withSession (Sequenced (SequenceId i) x) body) config

  result <- timeout 5_000_000 (atomically (readTMVar received))
  result @?= Just payloads
  readTVarIO starts >>= (@?= 1)

  closeSessions sessions

-- | 'closeSessions' cancels running sessions and waits for them, and no new
-- sessions start afterwards.
testClose :: Assertion
testClose = do
  sessions <- newSessionsIO
  configA <- newConfig sessions "a"
  (configB, _) <- newConfig sessions "b"

  thread <- startSession configA \_ -> liftIO (forever (threadDelay 1_000_000))

  closeSessions sessions

  Async.poll thread >>= \case
    Just (Left e) -> fromException e @?= Just Async.AsyncCancelled
    Just (Right ()) -> assertFailure "expected the session to be cancelled, but it returned"
    Nothing -> assertFailure "expected the session to have finished"

  runSessionIO (withSession (packet 0) \_ -> pure ()) configB
  lookupSession "b" sessions >>= \entry ->
    assertBool "expected no session to start after closeSessions" (isNothing entry)

-- | Packets for a finished session are dropped instead of starting a new
-- session.
testTombstone :: Assertion
testTombstone = do
  sessions <- newSessionsIO
  config <- newConfig sessions "sid"
  starts <- newTVarIO (0 :: Int)

  let body :: SessionHandle -> Session ()
      body _ = liftIO (atomically (modifyTVar' starts (+ 1)))

  Async.wait =<< startSession config body

  runSessionIO (withSession (packet 1) body) (fst config)
  assertClosed "sid" sessions
  readTVarIO starts >>= (@?= 1)

  closeSessions sessions

-- | Exceptions thrown by a session are logged, and the session is still closed.
testLogException :: Assertion
testLogException = do
  sessions <- newSessionsIO
  config <- newConfig sessions "sid"

  Async.wait =<< startSession config \_ -> liftIO (throwIO (userError "boom"))

  logs <- readLogs config
  assertBool
    ("expected the exception to be logged, got: " <> show logs)
    (any (Text.isInfixOf "boom") logs)
  assertClosed "sid" sessions

  closeSessions sessions

--------------------------------------------------------------------------------

-- | The logs written by 'newConfig's logger, oldest first.
newtype Logs = Logs (IORef [Text])

-- | A session config for the given session id whose logger records messages.
newConfig :: Sessions -> Topic -> IO (SessionConfig, Logs)
newConfig sessions sid = do
  ref <- newIORef []
  let record msg = atomicModifyIORef' ref \xs -> (msg : xs, ())
  pure
    ( SessionConfig
        { cfgSessions = sessions
        , cfgLogger = defaultRemoteClientLogger{logger = Logger record Debug}
        , cfgTopics = SessionTopic "base" sid "svc" "rpc"
        , cfgMsgSize = 1024
        , cfgRateLimit = Nothing
        , cfgMethods = mempty
        , cfgPublisher = \_ -> pure ()
        }
    , Logs ref
    )

readLogs :: (SessionConfig, Logs) -> IO [Text]
readLogs (_, Logs ref) = reverse <$> readIORef ref

-- | Starts a new session with packet 0 and returns its thread.
startSession :: (SessionConfig, Logs) -> (SessionHandle -> Session ()) -> IO (Async ())
startSession (config, _) body = do
  started <- newEmptyTMVarIO
  let wrapped :: SessionHandle -> Session ()
      wrapped handle = do
        liftIO (atomically (putTMVar started =<< readTMVar (hdlThread handle)))
        body handle
  runSessionIO (withSession (packet 0) wrapped) config
  atomically (readTMVar started)

packet :: Natural -> Sequenced ByteString
packet i = Sequenced (SequenceId i) "x"

assertClosed :: Topic -> Sessions -> Assertion
assertClosed sid sessions =
  lookupSession sid sessions >>= \case
    Just SessionClosed{} -> pure ()
    Just SessionLive{} -> assertFailure "expected a tombstone, found a running session"
    Nothing -> assertFailure "expected a tombstone, found no session"
