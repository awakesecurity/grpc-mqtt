#!/usr/bin/env bash
#
# Applies the mechanical renames for upgrading code that uses grpc-mqtt 1.x
# (net-mqtt) to grpc-mqtt 2.0 (mqtt-haskell). See docs/upgrading-to-2.0.md.
#
# Usage: scripts/upgrade-to-2.0.sh DIR...
#
# Rewrites every *.hs file under each DIR in place, so run it on a clean
# working tree and review the diff. The renames are by whole identifier and do
# not check what the identifier refers to: revert any that hit a name of your
# own (the likely ones are `_port`, `_password`, `_protocol` and `toFilter`).
# The code will not compile until the manual steps in the guide are also done.

set -euo pipefail

if [ "$#" -eq 0 ]; then
  echo "usage: $0 DIR..." >&2
  exit 2
fi

find "$@" -name '*.hs' -print0 | xargs -0 perl -pi -e '
  # 1. Modules: net-mqtt Network.MQTT.Client and Network.MQTT.Types are both
  #    covered by mqtt-haskell Network.MQTT. Network.MQTT.Topic keeps its name.
  s/\bNetwork\.MQTT\.(Client|Types)\b/Network.MQTT/g;

  # 2. Connections and messages.
  s/\bMQTTClient\b/Client/g;
  s/\bProtocolLevel\b/ProtocolVersion/g;
  s/\bProtocol311\b/MQTT311/g;
  s/\bProtocol50\b/MQTT50/g;
  s/\bnormalDisconnect\b/disconnect/g;
  s/\bQoS0\b/AtMostOnce/g;
  s/\bQoS1\b/AtLeastOnce/g;
  s/\bQoS2\b/ExactlyOnce/g;

  # 3. Topics. The import-list forms go first, so that the field names they
  #    mention are dropped rather than renamed.
  s/\bTopic \(unTopic\)/Topic/g;
  s/\bFilter \(unFilter\)/TopicFilter/g;
  s/\bunTopic\b/renderTopicName/g;
  s/\bunFilter\b/renderTopicFilter/g;
  s/\btoFilter\b/exactFilter/g;
  s/\bmkTopic\b/mkTopicName/g;
  s/\bmkFilter\b/mkTopicFilter/g;

  # 4. MQTTGRPCConfig fields. `_cleanSession = True` goes before the plain
  #    rename of `_cleanSession`.
  s/\b_cleanSession(\s*)=(\s*)True\b/sessionPolicy$1=$2CleanSession/g;
  s/\b_cleanSession\b/sessionPolicy/g;
  s/\b_hostname\b/brokerHost/g;
  s/\b_port\b/brokerPort/g;
  s/\b_tlsSettings\b/brokerTLS/g;
  s/\b_connID\b/clientId/g;
  s/\b_protocol\b/protocolVersion/g;
  s/\b_lwt\b/will/g;
  s/\b_username\b/userName/g;
  s/\b_password\b/password/g;
  s/\b_connProps\b/connectProps/g;
  s/\b_connectTimeout\b/connectTimeout/g;
  s/\b_pingPeriod\b/keepAlive/g;
  s/\b_pingPatience\b/pingTimeout/g;
'
