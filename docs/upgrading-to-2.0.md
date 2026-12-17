# Upgrading from grpc-mqtt 1.0 to 2.0

grpc-mqtt 2.0 replaces [net-mqtt](https://hackage.haskell.org/package/net-mqtt) with
[mqtt-haskell](https://github.com/riz0id/mqtt-haskell). Every net-mqtt type in the public API is replaced by its
mqtt-haskell counterpart, and `MQTTGRPCConfig` has new fields. The `.proto` files, the generated client functions and
method maps, `mqttRequest`, `withMQTTGRPCClient`, `runRemoteClient` and the wire format are unchanged.

Apply the steps in order. Steps 1 and 2 are replacements a tool can make. Step 3 is replacements that depend on the
code around them; after step 2 the compiler reports each place that needs one. Step 4 is not a code change, but decide
it before you deploy.

## 1. Build configuration

| File | Replace | With |
| --- | --- | --- |
| `*.cabal` | `grpc-mqtt` bound that admits only 1.x | `grpc-mqtt >= 2.0 && < 2.1` |
| `*.cabal` | `net-mqtt …` (if you depend on it directly) | `mqtt-haskell >= 1.0 && < 1.1` |
| `*.cabal` | a `base` bound below 4.21 | `base >= 4.21 && < 4.22` |
| compiler | GHC 9.6, 9.8 or 9.10 | GHC 9.12 (the only version 2.0 builds with) |

mqtt-haskell is not on Hackage. Pin the revision grpc-mqtt is built against.

With cabal, add to `cabal.project`:

```
source-repository-package
  type: git
  location: https://github.com/riz0id/mqtt-haskell.git
  tag: 1c4406128ddcfec1e590d7357f9205763ea8cbe0
```

With Nix, copy [`nix/packages/mqtt-haskell.nix`](../nix/packages/mqtt-haskell.nix) and add it to your Haskell
overrides in place of the `net-mqtt` override:

```nix
mqtt-haskell = final.haskell.lib.dontCheck (hfinal.callPackage ./mqtt-haskell.nix { });
```

The flake's `with-ghc96`, `with-ghc98` and `with-ghc910` package sets are gone; use `with-ghc912` or `default`.

## 2. Renames

Run the script on your source directories, from a clean working tree, and review the diff:

```sh
scripts/upgrade-to-2.0.sh src app test
```

It makes these replacements, in this order, to whole identifiers in every `*.hs` file. It does not check what an
identifier refers to, so revert any that hit a name of your own.

| # | Replace | With |
| --- | --- | --- |
| 1 | `Network.MQTT.Client`, `Network.MQTT.Types` | `Network.MQTT` |
| 2 | `MQTTClient` | `Client` |
| 3 | `ProtocolLevel` | `ProtocolVersion` |
| 4 | `Protocol311` | `MQTT311` |
| 5 | `Protocol50` | `MQTT50` |
| 6 | `normalDisconnect` | `disconnect` |
| 7 | `QoS0`, `QoS1`, `QoS2` | `AtMostOnce`, `AtLeastOnce`, `ExactlyOnce` |
| 8 | `Topic (unTopic)` | `Topic` |
| 9 | `Filter (unFilter)` | `TopicFilter` |
| 10 | `unTopic` | `renderTopicName` |
| 11 | `unFilter` | `renderTopicFilter` |
| 12 | `toFilter` | `exactFilter` |
| 13 | `mkTopic` | `mkTopicName` |
| 14 | `mkFilter` | `mkTopicFilter` |
| 15 | `_cleanSession = True` | `sessionPolicy = CleanSession` |
| 16 | `_cleanSession` | `sessionPolicy` |
| 17 | `_hostname` | `brokerHost` |
| 18 | `_port` | `brokerPort` |
| 19 | `_tlsSettings` | `brokerTLS` |
| 20 | `_connID` | `clientId` |
| 21 | `_protocol` | `protocolVersion` |
| 22 | `_lwt` | `will` |
| 23 | `_username` | `userName` |
| 24 | `_password` | `password` |
| 25 | `_connProps` | `connectProps` |
| 26 | `_connectTimeout` | `connectTimeout` |
| 27 | `_pingPeriod` | `keepAlive` |
| 28 | `_pingPatience` | `pingTimeout` |

The type `Filter` is not renamed by the script, because the word is too common. Rename it to `TopicFilter` where it
means the net-mqtt type.

## 3. Replacements that depend on the code

### 3.1 `MQTTGRPCConfig` field values

The renamed fields have new types. Replace each value as follows.

| Field | 1.0 value | 2.0 value |
| --- | --- | --- |
| `brokerHost` | `String` | unchanged |
| `brokerPort` | `Int` | `PortNumber`: a literal is unchanged; wrap a variable in `fromIntegral` |
| `brokerTLS` | `_tlsSettings = s` with `useTLS = True` | `brokerTLS = Just s`, and delete the `useTLS` field |
| `brokerTLS` | `useTLS = False` | `brokerTLS = Nothing` (the default), and delete the `useTLS` field |
| `clientId` | `String` | `ClientId`: a literal is unchanged with `OverloadedStrings`; for a variable use `fromString` or `mkClientId` |
| `protocolVersion` | `Protocol311`, `Protocol50` | `MQTT311`, `MQTT50` (done in step 2) |
| `sessionPolicy` | `False` | `PersistentSession seconds`, the time the broker keeps the session after a disconnect |
| `userName` | `Maybe String` | `Maybe Text` |
| `password` | `Maybe String` | `Maybe ByteString` |
| `connectTimeout` | microseconds, `Int` | seconds, `DiffTime`: `180000000` becomes `180` |
| `pingTimeout` | microseconds, `Int` | seconds, `DiffTime`: `90000000` becomes `90` |
| `keepAlive` | microseconds, `Int` | `KeepAlive seconds`, a `Word16`: `30000000` becomes `KeepAlive 30` |
| `will` | `Maybe LastWill` | `Maybe (Message Topic WillProperties)`, see below |
| `connectProps` | `[Property]` | `ConnectProperties`, see below |
| `_msgCB` | `MessageCallback` | delete the field; grpc-mqtt always replaced it |

`brokerProxy`, `mqttMsgSizeLimit` and `mqttPublishRateLimit` are unchanged.

A last will is now a message:

```haskell
-- 1.0
_lwt = Just LastWill{_willRetain = False, _willQoS = QoS1, _willTopic = "a/b", _willMsg = "gone", _willProps = []}

-- 2.0
will = Just Message
  { messageTopic = "a/b"
  , messagePayload = Payload "gone"
  , messageQoS = AtLeastOnce
  , messageRetain = False
  , messageProperties = def
  }
```

CONNECT properties are now a record instead of a list. Update the default's record, not `def`, to keep the Topic
Alias Maximum of 16 that `defaultMGConfig` now sets:

```haskell
-- 1.0
_connProps = [PropUserProperty "k" "v"]

-- 2.0, with: import Network.MQTT.Packet.Connect qualified as Connect
connectProps = (connectProps defaultMGConfig){Connect.propUserProperties = [("k", "v")]}
```

### 3.2 Topics

`Topic` is still an instance of `IsString` and `Semigroup`, so literals (`"my/base/topic"`) and `base <> "level"`
are unchanged. A literal that is not a valid topic name is now a runtime error rather than a wrong topic.

| Replace | With |
| --- | --- |
| `mkTopicName t :: Maybe Topic` (was `mkTopic`) | `mkTopicName t :: Either TopicNameError Topic`; for a `Maybe`, `rightToMaybe (mkTopicName t)` |
| `mkTopicFilter t :: Maybe Filter` (was `mkFilter`) | `mkTopicFilter t :: Either TopicFilterError TopicFilter` |
| `split topic` | `toList (topicLevels topic)`, a list of `TopicLevel` |
| a session ID, service name or method name held as a `Topic` | a `TopicLevel`: `TopicLevel text`, or `textToTopicLevel text` to validate |

The last row applies to these functions of `Network.GRPC.MQTT.Topic` and `Network.GRPC.MQTT.Client`, whose session,
service and method arguments changed from `Topic` to `TopicLevel`:

```haskell
makeRPCMethodTopic     :: TopicLevel -> TopicLevel -> Topic
makeControlTopic       :: Topic -> TopicLevel -> Topic
makeRequestTopic       :: Topic -> TopicLevel -> TopicLevel -> TopicLevel -> Topic
makeResponseTopic      :: Topic -> TopicLevel -> Topic
makeMethodRequestTopic :: Topic -> TopicLevel -> MethodName -> IO Topic
makeSessionIdTopic     :: Nonce.Generator -> IO TopicLevel
makeControlFilter      :: Topic -> TopicFilter
makeRequestFilter      :: Topic -> TopicFilter
```

### 3.3 `Network.GRPC.MQTT` re-exports

The module no longer re-exports net-mqtt's `LastWill (..)`, `Property (..)`, `ProtocolLevel (..)` and `mkTopic`.
It exports `Client`, `ClientId (..)`, `mkClientId`, `emptyClientId`, `ProtocolVersion (..)`, `SessionPolicy (..)`,
`KeepAlive (..)`, `ConnectProperties`, `WillProperties`, `Message (..)`, `Payload (..)`, `QoS (..)`, `Topic (..)`,
`TopicLevel (..)`, `TopicFilter (..)`, `FilterLevel (..)`, `mkTopicName`, `textToTopicLevel`, `renderTopicName`,
`renderTopicFilter` and `MQTTException (..)`. Import anything else from `Network.MQTT`.

### 3.4 Exceptions

`MQTTException` is now grpc-mqtt's own type, from `Network.GRPC.MQTT.Core`, not net-mqtt's. Replace patterns on the
old constructors:

| Replace | With |
| --- | --- |
| `MQTTException msg` | one of `ConnectFailed e`, `PublishFailed topic e`, `PublishRejected topic code`, `SubscribeFailed e`, `SubscribeRejected failures`, `ConnectionLost reason`, `InvalidRateLimit rate`; or catch the type and `show` it |
| `Timeout`, `BadData`, `Discod _` | `ConnectFailed _` while connecting, `ConnectionLost _` afterwards |

`mqttRequest` still catches `MQTTException` and returns `MQTTError`.

### 3.5 Using the MQTT client directly

This applies if you use `mqttClient`, `connectMQTT` or `runRemoteClientWithConnect`.

| Replace | With |
| --- | --- |
| `publishq client topic lazyBytes False QoS1 props` | `publishOrThrow client topic strictBytes defaultPublishProperties` (from `Network.GRPC.MQTT.Core` and `Network.MQTT.Packet.Publish`) |
| `subscribeOrThrow client [f1, f2]` | `subscribeOrThrow client (f1 :| [f2])` |
| `withSubscription client [f] action` | `withSubscription client (f :| []) action` |
| a `MessageCallback` set as `_msgCB` | a thread that loops on `receive client`, which returns a `Message Topic PublishProperties` and throws `ConnectionClosed` when the connection ends |
| `waitForClient client` | that same loop: there is nothing else to wait on |
| `runRemoteClientWithConnect connect disconnect …` with net-mqtt functions | functions of type `MQTTGRPCConfig -> IO Client` and `Client -> IO ()`. Build a custom connect from `openTransport`, `toConnectOptions` and `Network.MQTT.connect`; it must not call `receive`, which the remote client does itself |
| `mkSequencedPublish client topic` | `mkSequencedPublish client Nothing topic defaultPublishProperties` |
| `readIndexFromProperties (props :: [Property])` | `idx (readSequenced (messageProperties message) (getPayload (messagePayload message)))`. The sequence number is now in the payload (see `Network.GRPC.MQTT.Message.Sequenced`), where MQTT 3.1.1 can carry it; the `"i"` user property is still sent with MQTT 5.0 and read from 1.x peers |

### 3.6 Internal modules

These modules are exposed but are internal to the Client and RemoteClient. Skip this section unless you import them.

- `Network.GRPC.MQTT.Message.Packet`, `.Request`, `.Response`, `.Stream`: delete the `Maybe Natural` rate-limit
  argument, the one after the packet size limit, from `makePacketSender`, `makeRequestSender`, `makeResponseSender`,
  `makeErrorResponseSender`, `makeStreamBatchSender`, `makeStreamChunkSender` and `makeStreamFinalSender`. To limit
  the rate, call `acquireRateLimit` from `Network.GRPC.MQTT.RateLimit` in the publish function.
- `Network.GRPC.MQTT.Message.Packet`: `PacketSet` and its functions are removed.
- `Network.GRPC.MQTT.RemoteClient.Session`: `withSession` is replaced by `deliverToSession`; `SessionHandle` loses
  `hdlThread` (end a session with `terminateSession`) and gains `hdlTerminate` and `hdlClosed`; `SessionConfig` loses
  `cfgRateLimit`, gains `cfgShutdown`, and keys `cfgSessions` by response topic in a `StmContainers.Map`;
  `topicSid`, `topicSvc` and `topicRpc` are `TopicLevel`s.
- `Network.GRPC.MQTT.RemoteClient`: `makeClientStreamSender` takes `WireEncodeOptions` and `WireDecodeOptions`
  instead of `ProtoOptions`.
- `Network.GRPC.MQTT.Client`: `MQTTGRPCClient` loses `publishRateLimit` and keys `responseQueues` by session ID
  (`Text`) instead of by topic.

## 4. Behaviour to check before deploying

**Upgrade RemoteClients before Clients.** The default protocol is still MQTT 5.0, but a 2.0 Client on MQTT 5.0 now
receives every response on one topic, `<base>/grpc/response/<client>`, which it names as the Response Topic of each
request. Only a 2.0 RemoteClient on MQTT 5.0 answers there. A 1.x RemoteClient, or a 2.0 one on MQTT 3.1.1, answers
on the old per-session topic and the Client times out.

| Client | RemoteClient | Works |
| --- | --- | --- |
| 1.x, or 2.0 with `MQTT311` | 1.x, or 2.0 with either version | yes |
| 2.0 with `MQTT50` | 2.0 with `MQTT50` | yes |
| 2.0 with `MQTT50` | 1.x, or 2.0 with `MQTT311` | no |

So either upgrade every RemoteClient first, or set `protocolVersion = MQTT311` on upgraded Clients until the
RemoteClients are upgraded.

**Broker ACLs.** If the broker restricts topics, allow Clients to subscribe to, and RemoteClients to publish to,
`<base>/grpc/response/+`, in addition to the existing `<base>/grpc/session/…` and `<base>/grpc/request/…` topics.

**Rate limit.** `mqttPublishRateLimit = Just 0` now throws `InvalidRateLimit` on connect. The limit is shared by all
requests of a connection and also applies to messages that fit in one packet; 1.0 limited each multi-packet message
separately.

**Connection loss.** Requests in flight return `MQTTError` as soon as the connection closes instead of waiting for
their timeouts. `runRemoteClient` returns when its own client disconnects and throws `ConnectionLost` otherwise.

**Handler failures.** An exception thrown by a RemoteClient handler is sent to the Client as a remote error, so the
call fails at once instead of timing out.

**Packet size.** On MQTT 5.0, messages are split to fit the broker's Maximum Packet Size when that is smaller than
`mqttMsgSizeLimit`.
