-- | Peel one-time `if (!$__owned_*) { $obj = clone $rec; $__owned_* = true; }`
-- | guards emitted by `TcoRecordOpt.InPlace` out of TCO loops after peeling the
-- | leading 0-trip exit check.
module Phpurs.PhpPass.PropPromote.PeelClones
  ( peelClonesInBlock
  ) where

import Prelude

import Data.Array as A
import Data.Foldable (any)
import Data.Maybe (Maybe(..), isJust)
import Data.String as String
import Data.String.Pattern (Pattern(..))
import Phpurs.PhpAst (PhpExpr(..))
import Phpurs.PhpAst.Analysis
  ( SingleEntryLoop
  , isAssignedIn
  , isExitOnlyBlock
  , mentionsVar
  , sliceSingleEntryTcoLoop
  , substLocalVar
  )
import Phpurs.PhpAst.Traversal (localChildren, mapBlocks)

-- | Peel one-time `TcoRecordOpt.InPlace` clone guards out of TCO loops.
peelClonesInBlock :: Array PhpExpr -> Array PhpExpr
peelClonesInBlock stmts0 = go [] 0 stmts0
  where
  go before i stmts
    | i >= A.length stmts = before
    | Just loop <- sliceSingleEntryTcoLoop i stmts
    , Just res <- tryPeelOwnedClone before loop =
        go (res.before' <> res.emitted) 0 loop.suffix
    | otherwise = case A.index stmts i of
        Just stmt -> go (A.snoc before (mapBlocks peelClonesInBlock stmt)) (i + 1) stmts
        Nothing -> before

type PeelResult = { before' :: Array PhpExpr, emitted :: Array PhpExpr }

tryPeelOwnedClone :: Array PhpExpr -> SingleEntryLoop -> Maybe PeelResult
tryPeelOwnedClone before loop = case A.unsnoc before of
  Just { init: beforeInit, last: PhpAssign ownedVar (PhpBoolean false) }
    | isJust (String.stripPrefix (Pattern "__owned_") ownedVar) ->
        if
          any (mentionsVar ownedVar) beforeInit
            || any (mentionsVar ownedVar) loop.suffix then Nothing
        else matchOwnedLoopBody beforeInit ownedVar loop
  _ -> Nothing

matchOwnedLoopBody :: Array PhpExpr -> String -> SingleEntryLoop -> Maybe PeelResult
matchOwnedLoopBody beforeInit ownedVar loop = do
  { head: exitIf, tail: rest1 } <- A.uncons loop.body
  { head: cloneIf, tail: restBody } <- A.uncons rest1
  case exitIf, cloneIf of
    PhpIf _ exitBody [],
    PhpIf (PhpUnaryOp "!" (PhpVar ov1))
      [ PhpAssign objVar (PhpClone (PhpVar recVar)), PhpAssign ov2 (PhpBoolean true) ]
      [ PhpAssign objVar2 (PhpVar recVar2) ]
      | isExitOnlyBlock loop.label loop.internalLabels exitBody
      , ov1 == ownedVar && ov2 == ownedVar
      , objVar == objVar2 && recVar == recVar2 && objVar /= recVar
      , not (mentionsVar ownedVar exitIf) && not (mentionsVar objVar exitIf)
      , not (any (mentionsVar ownedVar) restBody)
      , not (any (isAssignedIn objVar) restBody)
      , not (any (mentionsVar objVar) loop.suffix)
      , not (any (recReassignedOther recVar objVar) restBody) ->
          let
            restBody' = dropSelfAssign recVar (map (substLocalVar objVar (PhpVar recVar)) restBody)
            emitted =
              [ exitIf
              , PhpAssign recVar (PhpClone (PhpVar recVar))
              , PhpLabel loop.label
              , exitIf
              ] <> restBody'
          in
            Just { before': beforeInit, emitted }
    _, _ -> Nothing

recReassignedOther :: String -> String -> PhpExpr -> Boolean
recReassignedOther recVar objVar = go
  where
  go = case _ of
    PhpAssign v (PhpVar rhs) | v == recVar && rhs == objVar -> false
    PhpAssign v rhs -> v == recVar || go rhs
    PhpAssignExpr (PhpVar v) rhs -> v == recVar || go rhs
    PhpUnset v -> v == recVar
    other -> any go (localChildren other)

dropSelfAssign :: String -> Array PhpExpr -> Array PhpExpr
dropSelfAssign recVar = A.mapMaybe keep
  where
  keep = case _ of
    PhpAssign v (PhpVar rhs) | v == recVar && rhs == recVar -> Nothing
    other -> Just (mapBlocks (dropSelfAssign recVar) other)
