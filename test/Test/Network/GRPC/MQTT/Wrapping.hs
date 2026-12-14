{-# LANGUAGE DataKinds #-}

-- | Characterization tests for the error conversions in
-- "Network.GRPC.MQTT.Wrapping". These pin the current behaviour so that the
-- conversion tables can be refactored without changing what callers observe.
module Test.Network.GRPC.MQTT.Wrapping
  ( tests,
  )
where

--------------------------------------------------------------------------------

import Test.Tasty (TestTree, testGroup)
import Test.Tasty.HUnit (testCase, (@?=))

--------------------------------------------------------------------------------

import Relude

--------------------------------------------------------------------------------

import Network.GRPC.HighLevel
  ( GRPCIOError (..),
    StatusCode (..),
    StatusDetails (StatusDetails),
  )
import Network.GRPC.HighLevel.Client
  ( ClientError (ClientIOError),
    ClientResult (ClientErrorResponse),
    GRPCMethodType (Normal),
  )
import Network.GRPC.Unsafe (CallError (..))

import Network.GRPC.MQTT.Types (MQTTResult (GRPCResult))
import Network.GRPC.MQTT.Wrapping
  ( fromRemoteError,
    fromStatusCode,
    toGRPCIOError,
    toRemoteError,
    toStatusCode,
  )

--------------------------------------------------------------------------------

tests :: TestTree
tests =
  testGroup
    "Network.GRPC.MQTT.Wrapping"
    [ testCase "Wrapping.RoundTrip.GRPCIOError" testRoundTripGRPCIOError
    , testCase "Wrapping.Unary.ClientIOError" testUnaryClientIOError
    , testCase "Wrapping.UnknownError.Lossy" testUnknownErrorIsLossy
    , testCase "Wrapping.StatusCode.Bounds" testStatusCodeBounds
    ]

-- | Every 'GRPCIOError' that carries all of its information on the wire.
-- 'GRPCIOUnknownError' is excluded: see 'testUnknownErrorIsLossy'.
roundTripErrors :: [GRPCIOError]
roundTripErrors =
  map GRPCIOCallError callErrors
    <> [ GRPCIOTimeout
       , GRPCIOShutdown
       , GRPCIOShutdownFailure
       , GRPCIOBadStatusCode StatusUnknown (StatusDetails "details")
       , GRPCIODecodeError "decode"
       , GRPCIOInternalUnexpectedRecv "recv"
       , GRPCIOHandlerException "handler"
       ]
  where
    callErrors :: [CallError]
    callErrors =
      [ CallOk
      , CallError
      , CallErrorNotOnServer
      , CallErrorNotOnClient
      , CallErrorAlreadyAccepted
      , CallErrorAlreadyInvoked
      , CallErrorNotInvoked
      , CallErrorAlreadyFinished
      , CallErrorTooManyOperations
      , CallErrorInvalidFlags
      , CallErrorInvalidMetadata
      , CallErrorInvalidMessage
      , CallErrorNotServerCompletionQueue
      , CallErrorBatchTooBig
      , CallErrorPayloadTypeMismatch
      , CallErrorCompletionQueueShutdown
      ]

testRoundTripGRPCIOError :: IO ()
testRoundTripGRPCIOError =
  for_ roundTripErrors \err ->
    toGRPCIOError (toRemoteError err) @?= err

-- | A unary call surfaces every round-trippable error as a 'ClientIOError'.
testUnaryClientIOError :: IO ()
testUnaryClientIOError =
  for_ roundTripErrors \err ->
    clientError (fromRemoteError (toRemoteError err) :: MQTTResult 'Normal Int)
      @?= Just (ClientIOError err)
  where
    clientError :: MQTTResult 'Normal Int -> Maybe ClientError
    clientError (GRPCResult (ClientErrorResponse err)) = Just err
    clientError _ = Nothing

-- | 'GRPCIOUnknownError' loses its identity on the wire: it comes back as a
-- handler exception on the streaming path.
testUnknownErrorIsLossy :: IO ()
testUnknownErrorIsLossy =
  toGRPCIOError (toRemoteError GRPCIOUnknownError)
    @?= GRPCIOHandlerException "Unknown error: "

-- | 'toStatusCode' accepts exactly the standard gRPC status codes 0 to 16.
testStatusCodeBounds :: IO ()
testStatusCodeBounds = do
  for_ [0 .. 16 :: Int32] \n ->
    fmap fromStatusCode (toStatusCode n) @?= Just n
  toStatusCode (-1 :: Int32) @?= Nothing
  toStatusCode (17 :: Int32) @?= Nothing
