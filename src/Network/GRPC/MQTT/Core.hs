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
    readSequenced,
    readIndexFromProperties,

    -- * MQTT 5.0
    isMQTT5,
    serverMaxPacketSize,
    publishOverhead,
    effectivePacketLimit,
    expiringAfter,

    -- * Subscribing
    subscribeOrThrow,
    withSubscription,

    -- * Heartbeats
    heartbeatPeriodSeconds,
  )
where

--------------------------------------------------------------------------------

import Control.Concurrent.TOrderedQueue (SequenceId (SequenceId, Unordered), Sequenced (Sequenced, idx))

import Control.Exception (bracket_, throwIO)

import Data.Default (def)
import Data.ByteString qualified as ByteString
import Data.List qualified as List
import Data.Text qualified as Text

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
    ConnAck (connAckProperties),
    KeepAlive (KeepAlive),
    LocalError,
    Message (..),
    MessageExpiryInterval (MessageExpiryInterval),
    Payload (Payload),
    ProtocolVersion (MQTT311, MQTT50),
    PublishResult (Rejected),
    QoS (AtLeastOnce),
    ReasonCode,
    RetainHandling (SendRetainedOnSubscribe),
    SessionPolicy (CleanSession),
    SubscribeOptions (..),
    Subscription (Subscription),
    SubscriptionFilter (PlainFilter),
    TopicAliasMaximum (TopicAliasMaximum),
    TopicFilter,
    Topic,
    Transport (..),
    WillProperties,
    clientVersion,
    connect,
    emptyClientId,
    packetSizeToWord32,
    publish,
    reasonIsFailure,
    serverConnAck,
    subscribe,
    unsubscribe,
  )
import Network.MQTT.Codec (encodedLength)
import Network.MQTT.Core (PacketId (PacketId))
import Network.MQTT.Packet (Packet (PublishPacket))
import Network.MQTT.Packet.ConnAck qualified as ConnAck
import Network.MQTT.Packet.Connect qualified as Connect
import Network.MQTT.Packet.Publish
  ( Publish (Publish),
    PublishProperties (propMessageExpiryInterval, propUserProperties),
    PublishTopic (Named),
    defaultPublishProperties,
  )
import Network.Socket (HostName, PortNumber)

import Network.GRPC.MQTT.Message.Sequenced (wireUnwrapSequenced, wireWrapSequenced)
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
  , -- | Will message the broker publishes if the connection is lost. Its
    -- properties are not sent with MQTT 3.1.1, which has none.
    will :: Maybe (Message Topic WillProperties)
  , -- | User name sent in CONNECT.
    userName :: Maybe Text
  , -- | Password sent in CONNECT. MQTT 3.1.1 has no password without a user
    -- name, so with 'MQTT311' a password needs a 'userName', or 'connectMQTT'
    -- throws 'ConnectFailed'.
    password :: Maybe ByteString
  , -- | MQTT 5.0 CONNECT properties. Not sent with MQTT 3.1.1, which has none.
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
-- The CONNECT properties offer the broker a Topic Alias Maximum of 16, so
-- that it may shorten the topics of the messages it sends to this client.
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
    , connectProps = def{Connect.propTopicAliasMaximum = TopicAliasMaximum 16}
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
    , optionsWill = if protocolVersion == MQTT50 then will else withoutProperties <$> will
    , optionsUserName = userName
    , optionsPassword = password
    , optionsProperties = if protocolVersion == MQTT50 then connectProps else def
    , optionsDeliveryCapacity = def
    , optionsPingTimeout = Just pingTimeout
    , optionsConnectTimeout = Just connectTimeout
    , optionsPayloadFormatCheck = False
    , optionsAuth = Nothing
    , optionsTransport = transport
    , optionsSessionStore = Nothing
    , optionsSessionFailure = const (pure ())
    }
  where
    withoutProperties :: Message Topic WillProperties -> Message Topic WillProperties
    withoutProperties message = message{messageProperties = def}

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
    PublishFailed Topic LocalError
  | -- | The broker answered a PUBLISH to the topic with a failure reason code.
    PublishRejected Topic ReasonCode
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

-- | Publishes a message at QoS 1 with the given properties, and waits for the
-- broker's acknowledgement.
--
-- MQTT 3.1.1 has no properties, so on a 3.1.1 connection the message is
-- published without them.
--
-- Throws 'PublishFailed' if the message could not be sent, and
-- 'PublishRejected' if the broker refused it.
--
-- @since 2.0.0
publishOrThrow :: Client -> Topic -> ByteString -> PublishProperties -> IO ()
publishOrThrow client topic payload properties = do
  let message :: Message Topic PublishProperties
      message =
        Message
          { messageTopic = topic
          , messagePayload = Payload payload
          , messageQoS = AtLeastOnce
          , messageRetain = False
          , messageProperties = if isMQTT5 client then properties else defaultPublishProperties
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
-- sequence number. The sequence number will be incremented each time a message
-- is published.
--
-- Each message must be a serialized 'Network.GRPC.MQTT.Message.Packet.Packet'.
-- It is published as a 'Sequenced' message, see 'wireWrapSequenced', so that
-- the sequence number is in the payload and reaches the subscriber whatever
-- version of MQTT is used: MQTT 3.1.1 has no properties to carry it. The
-- subscriber reads it with 'readSequenced'.
--
-- With MQTT 5.0 the sequence number is also the first user property "i", which
-- is where grpc-mqtt 1.x reads it.
--
-- Each message waits for its slot in the rate limiter, if one is given, before
-- it takes a sequence number, and is published with the given properties.
mkSequencedPublish :: MonadIO m => Client -> Maybe RateLimiter -> Topic -> PublishProperties -> m Publisher
mkSequencedPublish client limiter topic properties = do
  indexVar <- newTVarIO (0 :: Natural)

  let sequencedPublish message = do
        forM_ limiter \rl -> acquireRateLimit rl (ByteString.length message)
        index <- atomically do
          i <- readTVar indexVar
          writeTVar indexVar (i + 1)
          pure i
        publishOrThrow
          client
          topic
          (wireWrapSequenced (Sequenced (SequenceId index) message))
          (withIndex (show index) properties)

  pure sequencedPublish

-- | The first stage of decoding a message published by 'mkSequencedPublish',
-- given the message's properties and payload: reads the sequence number, and
-- leaves the payload serialized, see 'wireUnwrapSequenced'.
--
-- A message of grpc-mqtt 1.x has no sequence number in its payload, so the
-- user property "i" is used instead, see 'readIndexFromProperties'. The
-- message is 'Unordered' if it has neither.
--
-- @since 2.0.0
readSequenced :: PublishProperties -> ByteString -> Sequenced ByteString
readSequenced properties payload =
  case wireUnwrapSequenced payload of
    message@(Sequenced Unordered _) -> message{idx = readIndexFromProperties properties}
    message -> message

-- | Takes the first user property "i" as a `SequnceId`. Or returns `Unordered`
-- if no "i" property is present or the value fails to parse as a `Natural`.
readIndexFromProperties :: PublishProperties -> SequenceId
readIndexFromProperties props = maybe Unordered SequenceId do
  v <- List.lookup "i" (propUserProperties props)
  readMaybe (toString v)

-- | Adds the sequence number, as text, as the first user property "i".
withIndex :: Text -> PublishProperties -> PublishProperties
withIndex index properties =
  properties{propUserProperties = ("i", index) : propUserProperties properties}

-- MQTT 5.0 ---------------------------------------------------------------------

-- | Whether the client's connection uses MQTT 5.0. The features of this
-- section apply only to such a connection.
--
-- @since 2.0.0
isMQTT5 :: Client -> Bool
isMQTT5 client = case clientVersion client of
  MQTT50 -> True
  MQTT311 -> False

-- | The Maximum Packet Size the broker set in its CONNACK: the largest MQTT
-- packet, in bytes, that it accepts. 'Nothing' if the broker set no maximum,
-- or the connection uses MQTT 3.1.1, which has none.
--
-- @since 2.0.0
serverMaxPacketSize :: Client -> IO (Maybe Word32)
serverMaxPacketSize client
  | isMQTT5 client = (>>= packetSizeToWord32 . ConnAck.propMaximumPacketSize . connAckProperties) <$> serverConnAck client
  | otherwise = pure Nothing

-- | An upper bound on the size in bytes of an MQTT 5.0 PUBLISH packet made by
-- 'mkSequencedPublish' for the topic and properties, less its payload: the
-- packet's header, topic, packet identifier and properties.
--
-- The bound assumes the full topic is sent, without a Topic Alias, and leaves
-- room for a sequence number of 20 digits.
--
-- @since 2.0.0
publishOverhead :: Topic -> PublishProperties -> Word32
publishOverhead topic properties =
  -- An empty payload has the shortest Remaining Length field. It is one byte
  -- when everything else is under 128 bytes, and at most 4 bytes.
  either (const 0) fromIntegral (encodedLength MQTT50 (PublishPacket draft)) + 3
  where
    draft :: Publish
    draft =
      Publish
        False
        (Just (PacketId 1))
        Message
          { messageTopic = Named topic
          , messagePayload = Payload mempty
          , messageQoS = AtLeastOnce
          , messageRetain = False
          , messageProperties = withIndex (Text.replicate 20 "9") properties
          }

-- | The message size limit to split messages by, given the broker's Maximum
-- Packet Size (see 'serverMaxPacketSize'), the configured 'mqttMsgSizeLimit',
-- and the topic and properties the messages are published with.
--
-- With no maximum from the broker this is the configured limit. Otherwise
-- it is the smaller of the configured limit and the payload that fits in a
-- packet of the broker's maximum size. A broker whose maximum leaves less than
-- the smallest limit that 'Network.GRPC.MQTT.Message.Packet.makePacketSender'
-- accepts gives a limit that it rejects.
--
-- @since 2.0.0
effectivePacketLimit :: Maybe Word32 -> Word32 -> Topic -> PublishProperties -> Word32
effectivePacketLimit Nothing configured _ _ = configured
effectivePacketLimit (Just serverMax) configured topic properties =
  min configured (serverMax - min serverMax (publishOverhead topic properties))

-- | Sets the Message Expiry Interval to the given number of seconds, so that
-- the broker drops a message it has not delivered by then. Leaves the
-- properties unchanged if the number is not positive.
--
-- @since 2.0.0
expiringAfter :: Int -> PublishProperties -> PublishProperties
expiringAfter secs properties
  | secs <= 0 = properties
  | otherwise = properties{propMessageExpiryInterval = MessageExpiryInterval (fromIntegral (min secs (fromIntegral (maxBound :: Word32))))}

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
