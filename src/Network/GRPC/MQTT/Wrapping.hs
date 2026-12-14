{-# LANGUAGE OverloadedLists #-}
{-# LANGUAGE RecordWildCards #-}

-- |
-- Module      :  Network.GRPC.MQTT.Wrapping
-- Copyright   :  (c) Arista Networks, 2022-2023
-- License     :  Apache License 2.0, see COPYING
--
-- Stability   :  stable
-- Portability :  non-portable (GHC extensions)
--
-- @since 1.0.0
module Network.GRPC.MQTT.Wrapping
  ( fromLazyByteString,
    fromRemoteError,
    parseMessageOrError,
    remoteError,
    toRemoteError,
    toGRPCIOError,
    toMetadataMap,
    fromMetadataMap,
    toStatusCode,
    fromStatusCode,
    toStatusDetails,
    fromStatusDetails,
    parseErrorToRCE,
  )
where

--------------------------------------------------------------------------------

import Control.Monad.Except (MonadError, throwError)

import Relude

import Network.GRPC.MQTT.Types (MQTTResult (..))

import Proto.Mqtt as Proto
  ( MetadataMap (MetadataMap),
    MetadataMap_Entry (MetadataMap_Entry),
    RError (..),
    RemoteError (..),
    RemoteErrorExtra (..),
  )

import Data.List qualified as List
import Data.Map qualified as M
import Data.Vector qualified as V
import Network.GRPC.HighLevel as HL
  ( GRPCIOError (..),
    MetadataMap (MetadataMap),
    StatusCode,
    StatusDetails (..),
  )
import Network.GRPC.HighLevel.Client
  ( ClientError (..),
    ClientResult
      ( ClientErrorResponse
      ),
  )
import Network.GRPC.Unsafe (CallError (..))
import Proto3.Suite
  ( Enumerated (Enumerated),
    Message,
    fromByteString,
  )
import Proto3.Wire.Decode (ParseError (..))

---------------------------------------------------------------------------------

-- Utilities
remoteError :: LText -> RemoteError
remoteError errMsg =
  RemoteError
    { remoteErrorErrorType = Enumerated $ Right RErrorMQTTFailure
    , remoteErrorMessage = errMsg
    , remoteErrorExtra = Nothing
    }

parseMessageOrError ::
  forall m a.
  (MonadError RemoteError m, Message a) =>
  LByteString ->
  m a
parseMessageOrError msg =
  case fromLazyByteString @a msg of
    Right a -> pure a
    Left err ->
      case fromLazyByteString @RemoteError msg of
        Left _ -> throwError err
        Right recvErr -> throwError recvErr

fromLazyByteString :: Message a => LByteString -> Either RemoteError a
fromLazyByteString msg =
  case fromByteString (toStrict msg) of
    Left parseErr -> Left $ parseErrorToRCE parseErr
    Right x -> Right x

-- Protobuf type conversions

toMetadataMap :: Proto.MetadataMap -> HL.MetadataMap
toMetadataMap (Proto.MetadataMap m) = HL.MetadataMap $ foldMap toMap m
  where
    toMap (MetadataMap_Entry k v) = M.singleton k (V.toList v)

fromMetadataMap :: HL.MetadataMap -> Proto.MetadataMap
fromMetadataMap (HL.MetadataMap m) = Proto.MetadataMap $ foldMap toVec (M.toAscList m)
  where
    toVec (k, v) = V.singleton $ MetadataMap_Entry k (V.fromList v)

-- | The gRPC status codes are the integers 0 to 16.
toStatusCode :: Int32 -> Maybe StatusCode
toStatusCode n
  | n >= 0 && n <= maxStatusCode = Just (toEnum (fromIntegral n))
  | otherwise = Nothing
  where
    maxStatusCode :: Int32
    maxStatusCode = 16

fromStatusCode :: StatusCode -> Int32
fromStatusCode = fromIntegral . fromEnum

toStatusDetails :: LText -> StatusDetails
toStatusDetails = StatusDetails . encodeUtf8

fromStatusDetails :: StatusDetails -> LText
fromStatusDetails = decodeUtf8 . unStatusDetails

-- Error conversions
-- | The call errors, each with the 'RError' it is sent as.
callErrors :: [(CallError, RError)]
callErrors =
  [ (CallOk, RErrorIOGRPCCallOk)
  , (CallError, RErrorIOGRPCCallError)
  , (CallErrorNotOnServer, RErrorIOGRPCCallNotOnServer)
  , (CallErrorNotOnClient, RErrorIOGRPCCallNotOnClient)
  , (CallErrorAlreadyAccepted, RErrorIOGRPCCallAlreadyAccepted)
  , (CallErrorAlreadyInvoked, RErrorIOGRPCCallAlreadyInvoked)
  , (CallErrorNotInvoked, RErrorIOGRPCCallNotInvoked)
  , (CallErrorAlreadyFinished, RErrorIOGRPCCallAlreadyFinished)
  , (CallErrorTooManyOperations, RErrorIOGRPCCallTooManyOperations)
  , (CallErrorInvalidFlags, RErrorIOGRPCCallInvalidFlags)
  , (CallErrorInvalidMetadata, RErrorIOGRPCCallInvalidMetadata)
  , (CallErrorInvalidMessage, RErrorIOGRPCCallInvalidMessage)
  , (CallErrorNotServerCompletionQueue, RErrorIOGRPCCallNotServerCompletionQueue)
  , (CallErrorBatchTooBig, RErrorIOGRPCCallBatchTooBig)
  , (CallErrorPayloadTypeMismatch, RErrorIOGRPCCallPayloadTypeMismatch)
  , (CallErrorCompletionQueueShutdown, RErrorIOGRPCCallCompletionQueueShutdown)
  ]

toRemoteError :: GRPCIOError -> RemoteError
toRemoteError ge =
  case ge of
    GRPCIOCallError ce -> wrapPlainRCE (fromMaybe RErrorIOGRPCCallError (List.lookup ce callErrors))
    GRPCIOTimeout -> wrapPlainRCE RErrorIOGRPCTimeout
    GRPCIOShutdown -> wrapPlainRCE RErrorIOGRPCShutdown
    GRPCIOShutdownFailure -> wrapPlainRCE RErrorIOGRPCShutdownFailure
    GRPCIOUnknownError -> wrapPlainRCE RErrorUnknownError
    GRPCIOBadStatusCode sc sd -> wrapRCE RErrorIOGRPCBadStatusCode (fromStatusDetails sd) (Just (RemoteErrorExtraStatusCode (fromStatusCode sc)))
    GRPCIODecodeError s -> wrapRCE RErrorIOGRPCDecode (fromString s) Nothing
    GRPCIOInternalUnexpectedRecv s -> wrapRCE RErrorIOGRPCInternalUnexpectedRecv (fromString s) Nothing
    GRPCIOHandlerException s -> wrapRCE RErrorIOGRPCHandlerException (fromString s) Nothing
  where
    wrapRCE errType = RemoteError (Enumerated (Right errType))
    wrapPlainRCE errType = wrapRCE errType "" Nothing

-- | Converts a remote error to the result of a unary call. The GRPC IO failures
-- are reported as 'ClientIOError', and parse failures as 'ClientErrorNoParse'.
-- Errors that are not part of the GRPC protocol are reported as 'MQTTError'.
fromRemoteError :: RemoteError -> MQTTResult streamtype response
fromRemoteError err@(RemoteError (Enumerated errType) errMsg errExtra) =
  case errType of
    Right RErrorNoParseBinary -> wrapNoParseResult $ BinaryError errMsg
    Right RErrorNoParseWireType -> wrapNoParseResult $ WireTypeError errMsg
    Right RErrorNoParseEmbedded -> wrapNoParseResult $ EmbeddedError errMsg (handleEmbedded =<< errExtra)
    Right RErrorUnknownError -> MQTTError $ "Unknown error: " <> toStrict errMsg
    Right RErrorMQTTFailure -> MQTTError $ toStrict errMsg
    Right RErrorIOGRPCBadStatusCode
      -- A status code that is not valid is reported as an MQTT failure, not
      -- as a GRPC IO failure.
      | Just (RemoteErrorExtraStatusCode sc) <- errExtra
        , Just _ <- toStatusCode sc ->
        wrapGRPCResult (toGRPCIOError err)
      | otherwise -> MQTTError "Failed to decode BadStatusCodeError"
    Left _ -> MQTTError $ "Unknown error: " <> toStrict errMsg
    Right _ -> wrapGRPCResult (toGRPCIOError err)
  where
    wrapGRPCResult = GRPCResult . ClientErrorResponse . ClientIOError
    wrapNoParseResult = GRPCResult . ClientErrorResponse . ClientErrorNoParse

handleEmbedded :: RemoteErrorExtra -> Maybe ParseError
handleEmbedded (RemoteErrorExtraEmbeddedError (RemoteError (Enumerated (Right errType)) errMsg errExtra)) =
  case errType of
    RErrorNoParseBinary -> Just $ BinaryError errMsg
    RErrorNoParseWireType -> Just $ WireTypeError errMsg
    RErrorNoParseEmbedded -> Just $ EmbeddedError errMsg (handleEmbedded =<< errExtra)
    _ -> Nothing
handleEmbedded _ = Nothing

parseErrorToRCE :: ParseError -> RemoteError
parseErrorToRCE (WireTypeError txt) = RemoteError (Enumerated (Right RErrorNoParseWireType)) txt Nothing
parseErrorToRCE (BinaryError txt) = RemoteError (Enumerated (Right RErrorNoParseBinary)) txt Nothing
parseErrorToRCE (EmbeddedError txt m_pe) =
  RemoteError
    (Enumerated (Right RErrorNoParseEmbedded))
    txt
    (RemoteErrorExtraEmbeddedError . parseErrorToRCE <$> m_pe)

-- | Converts a remote error to the 'GRPCIOError' it was sent for. An error that
-- is not a GRPC IO failure is reported as a decode or handler exception.
toGRPCIOError :: RemoteError -> GRPCIOError
toGRPCIOError (RemoteError (Enumerated errType) errMsg errExtra) =
  case errType of
    Right RErrorIOGRPCTimeout -> GRPCIOTimeout
    Right RErrorIOGRPCShutdown -> GRPCIOShutdown
    Right RErrorIOGRPCShutdownFailure -> GRPCIOShutdownFailure
    Right RErrorIOGRPCBadStatusCode
      | Just (RemoteErrorExtraStatusCode sc) <- errExtra
        , Just statusCode <- toStatusCode sc ->
        GRPCIOBadStatusCode statusCode (toStatusDetails errMsg)
      | otherwise -> GRPCIODecodeError "Failed to decode BadStatusCodeError"
    Right RErrorIOGRPCDecode -> GRPCIODecodeError (toString errMsg)
    Right RErrorIOGRPCInternalUnexpectedRecv -> GRPCIOInternalUnexpectedRecv (toString errMsg)
    Right RErrorIOGRPCHandlerException -> GRPCIOHandlerException (toString errMsg)
    Right RErrorNoParseBinary -> GRPCIODecodeError (toString errMsg)
    Right RErrorNoParseWireType -> GRPCIODecodeError (toString errMsg)
    Right RErrorNoParseEmbedded -> GRPCIODecodeError (toString errMsg)
    Right RErrorUnknownError -> GRPCIOHandlerException ("Unknown error: " <> toString errMsg)
    Right RErrorMQTTFailure -> GRPCIOHandlerException ("Embeded MQTT error: " <> toString errMsg)
    Right errType'
      | Just (ce, _) <- find ((== errType') . snd) callErrors -> GRPCIOCallError ce
    Right _ -> GRPCIOHandlerException ("Unknown error: " <> toString errMsg)
    Left _ -> GRPCIOHandlerException ("Unknown error: " <> toString errMsg)
