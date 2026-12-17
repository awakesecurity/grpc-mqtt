{-# LANGUAGE QuasiQuotes #-}

-- |
-- Module      :  Network.GRPC.MQTT.Topic
-- Copyright   :  (c) Arista Networks, 2022-2023
-- License     :  Apache License 2.0, see COPYING
--
-- Stability   :  stable
-- Portability :  non-portable (GHC extensions)
--
-- This module exports templates for constructing frequently MQTT topics and
-- filters that are frequently needed by clients and remote clients.
--
-- @since 1.0.0
module Network.GRPC.MQTT.Topic
  ( -- * Matching Topics
    topicUnder,

    -- * MQTT Topic Templates
    -- $mqtt-topic-templates
    makeRPCMethodTopic,
    makeControlTopic,
    makeRequestTopic,
    makeResponseTopic,
    makeClientResponseTopic,
    isClientResponseTopic,

    -- * MQTT Filter Templates
    -- $mqtt-filter-templates
    makeControlFilter,
    makeRequestFilter,

    -- * Re-exports
    Topic (..),
    TopicLevel (..),
    TopicFilter (..),
    FilterLevel (..),
    mkTopicName,
    textToTopicLevel,
    renderTopicName,
    renderTopicFilter,
    exactFilter,
    topicLast,
    TopicNameError (..),
  )
where

---------------------------------------------------------------------------------

import Network.MQTT.Topic
  ( FilterLevel (AnyLevel, Literal),
    TopicFilter (TopicFilter, filterLevels, filterMultiLevel),
    TopicLevel (TopicLevel, getTopicLevel),
    Topic (Topic, topicLevels),
    TopicNameError (..),
    exactFilter,
    textToTopicLevel,
    mkTopicName,
    renderTopicFilter,
    renderTopicName,
    stripTopicPrefix,
    topicLast,
  )
import Network.MQTT.Topic.TH qualified as MQTT

import Relude

-- Matching Topics ---------------------------------------------------------------

-- | @'topicUnder' base name@ is the part of @name@ after the levels of @base@,
-- or 'Nothing' if @name@ does not begin with @base@ or has no levels after it.
-- Match the result with a @[MQTT.topic|…|]@ pattern to bind its levels.
--
-- >>> topicUnder "base" "base/grpc/session/sid/control"
-- Just "grpc/session/sid/control"
--
-- @since 2.0.0
topicUnder :: Topic -> Topic -> Maybe Topic
topicUnder base name = Topic <$> (nonEmpty =<< stripTopicPrefix base name)

levelsOf :: Topic -> [TopicLevel]
levelsOf = toList . topicLevels

-- MQTT Topics ------------------------------------------------------------------

-- $mqtt-topic-templates
--
-- Functions for constructing frequently needed MQTT topics used by clients and
-- remote client.

-- | Constructs a topic from the given service name and RPC method name.
--
-- >>> makeRPCMethodTopic (TopicLevel "service.Name") (TopicLevel "rpc.Method")
-- "service.Name/rpc.Method"
--
-- @since 1.0.0
makeRPCMethodTopic :: TopicLevel -> TopicLevel -> Topic
makeRPCMethodTopic svc rpc = [MQTT.topic|+svc/+rpc|]

-- | Constructs a session's control topic for a given base topic and session ID.
--
-- >>> -- Using the session ID "i1X-Kk7cjUkpeEswPfP9kIid"...
-- >>> makeControlTopic "base.topic" (TopicLevel "i1X-Kk7cjUkpeEswPfP9kIid")
-- "base.topic/grpc/session/i1X-Kk7cjUkpeEswPfP9kIid/control"
--
-- @since 1.0.0
makeControlTopic :: Topic -> TopicLevel -> Topic
makeControlTopic base sid = base <> [MQTT.topic|grpc/session/+sid/control|]

-- | Constructs a session's request topic for a given base topic, session ID,
-- service name, and RPC method name.
--
-- >>> -- Using the session ID "cFCQLYSWNprWkMEWsRcbl1yx"...
-- >>> makeRequestTopic "base" (TopicLevel "cFCQLYSWNprWkMEWsRcbl1yx") (TopicLevel "my.service") (TopicLevel "my.method")
-- "base/grpc/request/cFCQLYSWNprWkMEWsRcbl1yx/my.service/my.method"
--
-- @since 1.0.0
makeRequestTopic :: Topic -> TopicLevel -> TopicLevel -> TopicLevel -> Topic
makeRequestTopic base sid svc rpc = base <> [MQTT.topic|grpc/request/+sid/+svc/+rpc|]

-- | Constructs a session response topic from the given base topic and session
-- ID.
--
-- >>> -- Using the session ID "i1X-Kk7cjUkpeEswPfP9kIid"...
-- >>> makeResponseTopic "base.topic" (TopicLevel "i1X-Kk7cjUkpeEswPfP9kIid")
-- "base.topic/grpc/session/i1X-Kk7cjUkpeEswPfP9kIid"
--
-- @since 1.0.0
makeResponseTopic :: Topic -> TopicLevel -> Topic
makeResponseTopic base sid = base <> [MQTT.topic|grpc/session/+sid|]

-- | Constructs the topic that an MQTT 5.0 client receives the responses of all
-- its sessions on, from the given base topic and the client's own level. The
-- client names it as the Response Topic of each request, and tells the
-- sessions apart by their Correlation Data.
--
-- >>> makeClientResponseTopic "base.topic" (TopicLevel "fA6L7xKY6_-qa7k3g3J7DZ-e")
-- "base.topic/grpc/response/fA6L7xKY6_-qa7k3g3J7DZ-e"
--
-- @since 2.0.0
makeClientResponseTopic :: Topic -> TopicLevel -> Topic
makeClientResponseTopic base cid = base <> [MQTT.topic|grpc/response/+cid|]

-- | @'isClientResponseTopic' base name@ tests if @name@ is a topic that
-- 'makeClientResponseTopic' makes for @base@.
--
-- >>> isClientResponseTopic "base" "base/grpc/response/fA6L7xKY6_-qa7k3g3J7DZ-e"
-- True
--
-- >>> isClientResponseTopic "base" "other/grpc/response/fA6L7xKY6_-qa7k3g3J7DZ-e"
-- False
--
-- @since 2.0.0
isClientResponseTopic :: Topic -> Topic -> Bool
isClientResponseTopic base name =
  case levelsOf <$> topicUnder base name of
    Just [TopicLevel "grpc", TopicLevel "response", _] -> True
    _ -> False

-- MQTT Filters -----------------------------------------------------------------

-- $mqtt-filter-templates
--
-- Functions for constructing frequently needed MQTT filters used by clients and
-- remote client.

-- | Constructs a MQTT filter used to filter a session's auxiliary control
-- messages for a given base topic.
--
-- >>> makeControlFilter "base.topic"
-- "base.topic/grpc/session/+/control"
--
-- >>> makeControlFilter "two/levels"
-- "two/levels/grpc/session/+/control"
--
-- @since 1.0.0
makeControlFilter :: Topic -> TopicFilter
makeControlFilter base =
  filterUnder base [literal "grpc", literal "session", AnyLevel, literal "control"]

-- | Constructs a MQTT filter used to filter a session's request messages for a
-- given base topic.
--
-- >>> makeRequestFilter "base.topic"
-- "base.topic/grpc/request/+/+/+"
--
-- >>> makeRequestFilter "two/levels"
-- "two/levels/grpc/request/+/+/+"
--
-- @since 1.0.0
makeRequestFilter :: Topic -> TopicFilter
makeRequestFilter base =
  filterUnder base [literal "grpc", literal "request", AnyLevel, AnyLevel, AnyLevel]

-- | The filter whose levels are those of the topic name followed by the given
-- filter levels.
filterUnder :: Topic -> [FilterLevel] -> TopicFilter
filterUnder base rest =
  TopicFilter
    { filterLevels = map Literal (levelsOf base) ++ rest
    , filterMultiLevel = False
    }

literal :: Text -> FilterLevel
literal = Literal . TopicLevel
