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
  ( -- * Joining Topics
    (</>),
    appendTopic,
    stripTopicPrefix,
    topicLevelTexts,

    -- * MQTT Topic Templates
    -- $mqtt-topic-templates
    makeRPCMethodTopic,
    makeControlTopic,
    makeRequestTopic,
    makeResponseTopic,

    -- * MQTT Filter Templates
    -- $mqtt-filter-templates
    makeControlFilter,
    makeRequestFilter,

    -- * Re-exports
    TopicName (..),
    TopicLevel (..),
    TopicFilter (..),
    FilterLevel (..),
    mkTopicName,
    mkTopicLevel,
    renderTopicName,
    renderTopicFilter,
    exactFilter,
    TopicNameError (..),
  )
where

---------------------------------------------------------------------------------

import Data.List (stripPrefix)

import Network.MQTT.Topic
  ( FilterLevel (AnyLevel, Literal),
    TopicFilter (TopicFilter, filterLevels, filterMultiLevel),
    TopicLevel (TopicLevel, getTopicLevel),
    TopicName (TopicName, topicLevels),
    TopicNameError (..),
    exactFilter,
    mkTopicLevel,
    mkTopicName,
    renderTopicFilter,
    renderTopicName,
  )

import Relude

-- Joining Topics ---------------------------------------------------------------

infixl 5 </>

-- | Appends a level to a topic name.
--
-- >>> "base/topic" </> TopicLevel "level"
-- "base/topic/level"
--
-- @since 2.0.0
(</>) :: TopicName -> TopicLevel -> TopicName
TopicName levels </> level = TopicName (levels <> pure level)

-- | Appends the levels of the second topic name to the first.
--
-- >>> appendTopic "base/topic" "more/levels"
-- "base/topic/more/levels"
--
-- @since 2.0.0
appendTopic :: TopicName -> TopicName -> TopicName
appendTopic (TopicName xs) (TopicName ys) = TopicName (xs <> ys)

-- | @'stripTopicPrefix' base topic@ is the levels of @topic@ that follow
-- @base@, or 'Nothing' if @topic@ does not begin with the levels of @base@.
--
-- >>> stripTopicPrefix "base" "base/grpc/session"
-- Just ["grpc","session"]
--
-- @since 2.0.0
stripTopicPrefix :: TopicName -> TopicName -> Maybe [TopicLevel]
stripTopicPrefix base topic = stripPrefix (levelsOf base) (levelsOf topic)

-- | The text of each level of a topic name.
--
-- >>> topicLevelTexts "base/grpc/session"
-- ["base","grpc","session"]
--
-- @since 2.0.0
topicLevelTexts :: TopicName -> [Text]
topicLevelTexts = map getTopicLevel . levelsOf

levelsOf :: TopicName -> [TopicLevel]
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
makeRPCMethodTopic :: TopicLevel -> TopicLevel -> TopicName
makeRPCMethodTopic svc rpc = TopicName (svc :| [rpc])

-- | Constructs a session's control topic for a given base topic and session ID.
--
-- >>> -- Using the session ID "i1X-Kk7cjUkpeEswPfP9kIid"...
-- >>> makeControlTopic "base.topic" (TopicLevel "i1X-Kk7cjUkpeEswPfP9kIid")
-- "base.topic/grpc/session/i1X-Kk7cjUkpeEswPfP9kIid/control"
--
-- @since 1.0.0
makeControlTopic :: TopicName -> TopicLevel -> TopicName
makeControlTopic base sid = makeResponseTopic base sid </> TopicLevel "control"

-- | Constructs a session's request topic for a given base topic, session ID,
-- service name, and RPC method name.
--
-- >>> -- Using the session ID "cFCQLYSWNprWkMEWsRcbl1yx"...
-- >>> makeRequestTopic "base" (TopicLevel "cFCQLYSWNprWkMEWsRcbl1yx") (TopicLevel "my.service") (TopicLevel "my.method")
-- "base/grpc/request/cFCQLYSWNprWkMEWsRcbl1yx/my.service/my.method"
--
-- @since 1.0.0
makeRequestTopic :: TopicName -> TopicLevel -> TopicLevel -> TopicLevel -> TopicName
makeRequestTopic base sid svc rpc =
  base </> TopicLevel "grpc" </> TopicLevel "request" </> sid </> svc </> rpc

-- | Constructs a session response topic from the given base topic and session
-- ID.
--
-- >>> -- Using the session ID "i1X-Kk7cjUkpeEswPfP9kIid"...
-- >>> makeResponseTopic "base.topic" (TopicLevel "i1X-Kk7cjUkpeEswPfP9kIid")
-- "base.topic/grpc/session/i1X-Kk7cjUkpeEswPfP9kIid"
--
-- @since 1.0.0
makeResponseTopic :: TopicName -> TopicLevel -> TopicName
makeResponseTopic base sid = base </> TopicLevel "grpc" </> TopicLevel "session" </> sid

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
makeControlFilter :: TopicName -> TopicFilter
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
makeRequestFilter :: TopicName -> TopicFilter
makeRequestFilter base =
  filterUnder base [literal "grpc", literal "request", AnyLevel, AnyLevel, AnyLevel]

-- | The filter whose levels are those of the topic name followed by the given
-- filter levels.
filterUnder :: TopicName -> [FilterLevel] -> TopicFilter
filterUnder base rest =
  TopicFilter
    { filterLevels = map Literal (levelsOf base) ++ rest
    , filterMultiLevel = False
    }

literal :: Text -> FilterLevel
literal = Literal . TopicLevel
