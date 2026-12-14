{-# LANGUAGE RecordWildCards #-}

-- |
-- Module      :  Network.GRPC.MQTT.Core
-- Copyright   :  (c) Arista Networks, 2022-2023
-- License     :  Apache License 2.0, see COPYING
--
-- Stability   :  stable
-- Portability :  non-portable (GHC extensions)
--
-- Module defintions core components required by the library.
--
-- @since 1.0.0
module Network.GRPC.MQTT.Core
  ( -- * Configuration
    MQTTGRPCConfig (..),
    defaultMGConfig,

    -- * Connecting
    connectMQTT,
    openTransport,
    toConnectOptions,

    -- * Exceptions
    MQTTException (..),

    -- * Publishing
    Publisher,
    publishOrThrow,
    mkSequencedPublish,
    makeRateLimiter,
    readIndexFromProperties,

    -- * Subscribing
    subscribeOrThrow,
    withSubscription,

    -- * Heartbeats
    heartbeatPeriodSeconds,
  )
where

--------------------------------------------------------------------------------

import Control.Concurrent.TOrderedQueue (SequenceId (SequenceId, Unordered))

import Control.Exception (bracket_, throwIO)

import Data.Default (def)
import Data.ByteString qualified as ByteString
import Data.List qualified as List

import Data.Time.Clock (DiffTime, NominalDiffTime, diffTimeToPicoseconds)

import Network.Connection
  ( ConnectionParams
      ( ConnectionParams,
        connectionHostname,
        connectionPort,
        connectionUseSecure,
        connectionUseSocks
      ),
    ProxySettings,
    TLSSettings,
    connectTo,
    connectionClose,
    connectionGet,
    connectionPut,
    initConnectionContext,
  )

import Network.MQTT
  ( Client,
    ClientId,
    CloseReason,
    ConnectError (ConnectTimeout),
    ConnectOptions (..),
    ConnectProperties,
    KeepAlive (KeepAlive),
    LocalError,
    Message (..),
    Payload (Payload),
    ProtocolVersion (MQTT50),
    PublishResult (Rejected),
    QoS (AtLeastOnce),
    ReasonCode,
    RetainHandling (SendRetainedOnSubscribe),
    SessionPolicy (CleanSession),
    SubscribeOptions (..),
    Subscription (Subscription),
    SubscriptionFilter (PlainFilter),
    TopicFilter,
    TopicName,
    Transport (..),
    WillProperties,
    connect,
    emptyClientId,
    publish,
    reasonIsFailure,
    subscribe,
    unsubscribe,
  )
import Network.MQTT.Packet.Publish
  ( PublishProperties (propUserProperties),
    defaultPublishProperties,
  )
import Network.Socket (HostName, PortNumber)

import Network.GRPC.MQTT.RateLimit (RateLimiter, acquireRateLimit, newRateLimiter)

import Relude

import System.Timeout qualified as System

--------------------------------------------------------------------------------

-- | Configuration for the MQTT connection used by gRPC-MQTT clients and
-- remote clients.
--
-- @since 2.0.0
data MQTTGRPCConfig = MQTTGRPCConfig
  { -- | Hostname of the MQTT broker.
    brokerHost :: HostName
  , -- | Port of the MQTT broker.
    brokerPort :: PortNumber
  , -- | TLS settings for the broker connection, or 'Nothing' for plain TCP.
    brokerTLS :: Maybe TLSSettings
  , -- | Proxy to use to connect to the MQTT broker.
    brokerProxy :: Maybe ProxySettings
  , -- | Client identifier sent in CONNECT.
    clientId :: ClientId
  , -- | MQTT protocol version.
    protocolVersion :: ProtocolVersion
  , -- | Whether the broker keeps session state after the connection closes.
    sessionPolicy :: SessionPolicy
  , -- | Keep alive interval sent in CONNECT. The client sends PINGREQ when
    -- nothing else has been sent for this long.
    keepAlive :: KeepAlive
  , -- | Will message the broker publishes if the connection is lost.
    will :: Maybe (Message TopicName WillProperties)
  , -- | User name sent in CONNECT.
    userName :: Maybe Text
  , -- | Password sent in CONNECT.
    password :: Maybe ByteString
  , -- | MQTT 5.0 CONNECT properties.
    connectProps :: ConnectProperties
  , -- | How long to wait for the transport to open, and then for CONNACK.
    connectTimeout :: DiffTime
  , -- | How long to wait for PINGRESP before the connection is closed.
    pingTimeout :: DiffTime
  , -- | Maximum size for an MQTT message in bytes. This value must be greater
    -- than or equal to 16 bytes and less than 256mB, see:
    -- 'Network.GRPC.MQTT.Message.Packet.makePacketSender'.
    mqttMsgSizeLimit :: Word32
  , -- | Limit the rate of publishing data to the MQTT broker in bytes per second.
    -- The limit is shared by every publish of the connection and applies to
    -- every data message, however small. Control messages (heartbeats and
    -- terminates) are never limited. A rate of zero is rejected with
    -- 'InvalidRateLimit'. If this option is not supplied, no rate limit is applied.
    mqttPublishRateLimit :: Maybe Natural
  }

-- | The default 'MQTTGRPCConfig': MQTT 5.0 over plain TCP to port 1883, with a
-- clean session, a 30 second keep alive and a 128000 byte message size limit.
--
-- @since 1.0.0
defaultMGConfig :: MQTTGRPCConfig
defaultMGConfig =
  MQTTGRPCConfig
    { brokerHost = ""
    , brokerPort = 1883
    , brokerTLS = Nothing
    , brokerProxy = Nothing
    , clientId = emptyClientId
    , protocolVersion = MQTT50
    , sessionPolicy = CleanSession
    , keepAlive = KeepAlive 30
    , will = Nothing
    , userName = Nothing
    , password = Nothing
    , connectProps = def
    , connectTimeout = 180
    , pingTimeout = 90
    , mqttMsgSizeLimit = 128000
    , mqttPublishRateLimit = Nothing
    }

-- Connecting ------------------------------------------------------------------

-- | The 'ConnectOptions' for connecting over the given 'Transport' with the
-- settings of an 'MQTTGRPCConfig'.
--
-- @since 2.0.0
toConnectOptions :: MQTTGRPCConfig -> Transport -> ConnectOptions
toConnectOptions MQTTGRPCConfig{..} transport =
  ConnectOptions
    { optionsVersion = protocolVersion
    , optionsClientId = clientId
    , optionsKeepAlive = keepAlive
    , optionsSession = sessionPolicy
    , optionsWill = will
    , optionsUserName = userName
    , optionsPassword = password
    , optionsProperties = connectProps
    , optionsDeliveryCapacity = def
    , optionsPingTimeout = Just pingTimeout
    , optionsConnectTimeout = Just connectTimeout
    , optionsPayloadFormatCheck = False
    , optionsAuth = Nothing
    , optionsTransport = transport
    , optionsSessionStore = Nothing
    , optionsSessionFailure = const (pure ())
    }

-- | Opens a connection to the broker named by the 'MQTTGRPCConfig', using TLS
-- and a proxy if the config asks for them.
--
-- Throws 'ConnectFailed' 'ConnectTimeout' if the connection is not open
-- within the config's 'connectTimeout'.
--
-- @since 2.0.0
openTransport :: MQTTGRPCConfig -> IO Transport
openTransport MQTTGRPCConfig{..} = do
  context <- initConnectionContext
  let params :: ConnectionParams
      params =
        ConnectionParams
          { connectionHostname = brokerHost
          , connectionPort = brokerPort
          , connectionUseSecure = brokerTLS
          , connectionUseSocks = brokerProxy
          }
  opened <- timeoutDiffTime connectTimeout (connectTo context params)
  case opened of
    Nothing -> throwIO (ConnectFailed ConnectTimeout)
    Just conn ->
      pure
        Transport
          { transportSend = connectionPut conn
          , transportRecv = connectionGet conn
          , transportClose = connectionClose conn
          }

-- | Connect to an MQTT broker. Throws 'ConnectFailed' if the broker does not
-- accept the connection.
--
-- @since 1.0.0
connectMQTT :: MonadIO io => MQTTGRPCConfig -> io Client
connectMQTT cfg = liftIO do
  transport <- openTransport cfg
  connect (toConnectOptions cfg transport) >>= \case
    Left err -> throwIO (ConnectFailed err)
    Right (client, _) -> pure client

-- | Like 'System.timeout', but takes the period as a 'DiffTime'. A period of
-- zero or less means no timeout.
timeoutDiffTime :: DiffTime -> IO a -> IO (Maybe a)
timeoutDiffTime period action
  | period <= 0 = Just <$> action
  | otherwise = System.timeout micros action
  where
    micros :: Int
    micros = fromInteger (min (toInteger (maxBound :: Int)) (diffTimeToPicoseconds period `div` 1_000_000))

-- Exceptions ------------------------------------------------------------------

-- | Exceptions raised by the MQTT operations of this library.
--
-- @since 2.0.0
data MQTTException
  = -- | The broker did not accept the connection.
    ConnectFailed ConnectError
  | -- | A PUBLISH to the topic could not be sent.
    PublishFailed TopicName LocalError
  | -- | The broker answered a PUBLISH to the topic with a failure reason code.
    PublishRejected TopicName ReasonCode
  | -- | A SUBSCRIBE could not be sent.
    SubscribeFailed LocalError
  | -- | The broker refused a subscription to each of these filters.
    SubscribeRejected [(TopicFilter, ReasonCode)]
  | -- | The connection to the broker closed for a reason other than a
    -- disconnect by this client.
    ConnectionLost CloseReason
  | -- | A publish rate limit of this many bytes per second was given. The rate
    -- must be positive.
    InvalidRateLimit Natural
  deriving stock (Eq, Show)

-- | @since 2.0.0
instance Exception MQTTException

-- Publishing ------------------------------------------------------------------

-- | A type synonym representing a simplified function for publishing MQTT messages
type Publisher = ByteString -> IO ()

-- | Publishes a message at QoS 1 with the given user properties, and waits for
-- the broker's acknowledgement.
--
-- Throws 'PublishFailed' if the message could not be sent, and
-- 'PublishRejected' if the broker refused it.
--
-- @since 2.0.0
publishOrThrow :: Client -> TopicName -> ByteString -> [(Text, Text)] -> IO ()
publishOrThrow client topic payload userProperties = do
  let message :: Message TopicName PublishProperties
      message =
        Message
          { messageTopic = topic
          , messagePayload = Payload payload
          , messageQoS = AtLeastOnce
          , messageRetain = False
          , messageProperties = defaultPublishProperties{propUserProperties = userProperties}
          }
  publish client message >>= \case
    Left err -> throwIO (PublishFailed topic err)
    Right (Rejected code) -> throwIO (PublishRejected topic code)
    Right _ -> pure ()

-- | Makes a 'RateLimiter' for the given publish rate limit, or 'Nothing' if no
-- limit was given.
--
-- Throws 'InvalidRateLimit' if the rate is zero.
--
-- @since 2.0.0
makeRateLimiter :: MonadIO m => Maybe Natural -> m (Maybe RateLimiter)
makeRateLimiter = \case
  Nothing -> pure Nothing
  Just 0 -> liftIO (throwIO (InvalidRateLimit 0))
  Just rate -> Just <$> liftIO (newRateLimiter rate)

-- | Returns a MQTT `Publisher` which will annotate each MQTT message with a
-- sequence number as a user property "i". The sequence number will be incremented
-- each time a message is published.
--
-- Each message waits for its slot in the rate limiter, if one is given, before
-- it takes a sequence number.
mkSequencedPublish :: MonadIO m => Client -> Maybe RateLimiter -> TopicName -> m Publisher
mkSequencedPublish client limiter topic = do
  indexVar <- newTVarIO (0 :: Natural)

  let sequencedPublish message = do
        forM_ limiter \rl -> acquireRateLimit rl (ByteString.length message)
        index <- atomically do
          i <- readTVar indexVar
          writeTVar indexVar (i + 1)
          pure i
        publishOrThrow client topic message [("i", show index)]

  pure sequencedPublish

-- | Takes the first user property "i" as a `SequnceId`. Or returns `Unordered`
-- if no "i" property is present or the value fails to parse as a `Natural`.
readIndexFromProperties :: PublishProperties -> SequenceId
readIndexFromProperties props = maybe Unordered SequenceId do
  v <- List.lookup "i" (propUserProperties props)
  readMaybe (toString v)

-- Subscribing -----------------------------------------------------------------

-- | Subscribes to each of the filters at QoS 1.
--
-- Throws 'SubscribeFailed' if the SUBSCRIBE could not be sent, and
-- 'SubscribeRejected' if the broker refused any of the filters.
subscribeOrThrow :: Client -> NonEmpty TopicFilter -> IO ()
subscribeOrThrow client filters = do
  let subscription :: TopicFilter -> Subscription
      subscription topicFilter = Subscription (PlainFilter topicFilter) subscribeOptions
  subscribe client (subscription <$> filters) def >>= \case
    Left err -> throwIO (SubscribeFailed err)
    Right codes -> do
      let failures = filter (reasonIsFailure . snd) (zip (toList filters) codes)
      unless (null failures) (throwIO (SubscribeRejected failures))
  where
    subscribeOptions :: SubscribeOptions
    subscribeOptions =
      SubscribeOptions
        { subOptMaxQoS = AtLeastOnce
        , subOptNoLocal = False
        , subOptRetainAsPublished = False
        , subOptRetainHandling = SendRetainedOnSubscribe
        }

-- | Subscribes to the filters for the duration of the action. A failure to
-- unsubscribe afterwards is ignored.
withSubscription :: Client -> NonEmpty TopicFilter -> IO a -> IO a
withSubscription client filters =
  bracket_
    (subscribeOrThrow client filters)
    (void (unsubscribe client (PlainFilter <$> filters) def))

-- Heartbeats ------------------------------------------------------------------

-- | Period for heartbeat messages
--
-- @since 1.0.0
heartbeatPeriodSeconds :: NominalDiffTime
heartbeatPeriodSeconds = 10
