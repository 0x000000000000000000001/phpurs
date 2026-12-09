-- | Projection-only use checks, variable substitution, and unboxed call-site
-- | pattern emission for `Phpurs.PhpPass.ReturnUnbox`.
module Phpurs.PhpPass.ReturnUnbox.Project
  ( FieldVars
  , RewrittenArgs
  , StepOut
  , emitPatternA
  , emitPatternB1
  , emitPatternB2
  , emitReturnProj
  , hasProjectedRead
  , isOnlyProjectedIn
  , substProjectedVar
  ) where

import Prelude

import Data.Array as A
import Data.Foldable (all, any)
import Data.Maybe (Maybe(..), fromMaybe)
import Data.Set (Set)
import Data.Set as Set
import Phpurs.PhpAst (PhpExpr(..))
import Phpurs.PhpAst.Traversal (children, mapChildren)
import Phpurs.PhpPass.ReturnUnbox.Support (UnboxTarget, parseValueFieldIndex, stripRef)

type FieldVars =
  { allVars :: Array String
  , f0 :: String
  , outVars :: Array PhpExpr
  }

type RewrittenArgs =
  { args :: Array PhpExpr
  , nextId :: Int
  , used :: Set String
  }

type StepOut =
  { stmts :: Array PhpExpr
  , rest :: Array PhpExpr
  , nextId :: Int
  , used :: Set String
  }

makeFieldVars :: Int -> Int -> FieldVars
makeFieldVars uid numFields =
  let
    allVars = map (\i -> "__phpurs_ru_" <> show uid <> "_" <> show i) (A.range 0 (numFields - 1))
    f0 = case A.head allVars of
      Just x -> x
      Nothing -> "__phpurs_ru_" <> show uid <> "_0"
    outVars = map PhpVar (A.drop 1 allVars)
  in
    { allVars, f0, outVars }

emitPatternA :: String -> UnboxTarget -> RewrittenArgs -> Array PhpExpr -> StepOut
emitPatternA v target rArgs rest =
  let
    uid = rArgs.nextId
    fv = makeFieldVars uid target.sig.numFields
    callStmt = PhpAssign fv.f0 (PhpNamedCall target.unboxedPhpName (rArgs.args <> fv.outVars))
  in
    { stmts: [ callStmt ]
    , rest: substProjectedVar v fv.allVars rest
    , nextId: uid + 1
    , used: Set.insert target.declId rArgs.used
    }

emitPatternB1 :: String -> UnboxTarget -> Int -> RewrittenArgs -> Array PhpExpr -> StepOut
emitPatternB1 v target idx rArgs rest =
  let
    uid = rArgs.nextId
    fv = makeFieldVars uid target.sig.numFields
    fIdx = fromMaybe fv.f0 (A.index fv.allVars idx)
    callExpr = PhpNamedCall target.unboxedPhpName (rArgs.args <> fv.outVars)
    newStmts =
      if idx == 0 then [ PhpAssign v callExpr ]
      else [ PhpAssign fv.f0 callExpr, PhpAssign v (PhpVar fIdx) ]
  in
    { stmts: newStmts, rest, nextId: uid + 1, used: Set.insert target.declId rArgs.used }

emitPatternB2
  :: String
  -> PhpExpr
  -> UnboxTarget
  -> Int
  -> RewrittenArgs
  -> RewrittenArgs
  -> Array PhpExpr
  -> StepOut
emitPatternB2 v callee target idx rArgs rOther rest =
  let
    uid = rOther.nextId
    fv = makeFieldVars uid target.sig.numFields
    fIdx = fromMaybe fv.f0 (A.index fv.allVars idx)
    callStmt = PhpAssign fv.f0 (PhpNamedCall target.unboxedPhpName (rArgs.args <> fv.outVars))
    rebuilt = PhpAssign v (PhpCall callee (A.cons (PhpVar fIdx) rOther.args))
  in
    { stmts: [ callStmt, rebuilt ]
    , rest
    , nextId: uid + 1
    , used: Set.insert target.declId (Set.union rArgs.used rOther.used)
    }

emitReturnProj :: UnboxTarget -> Int -> RewrittenArgs -> Array PhpExpr -> StepOut
emitReturnProj target idx rArgs rest =
  let
    uid = rArgs.nextId
    fv = makeFieldVars uid target.sig.numFields
    fIdx = fromMaybe fv.f0 (A.index fv.allVars idx)
    callExpr = PhpNamedCall target.unboxedPhpName (rArgs.args <> fv.outVars)
    newStmts =
      if idx == 0 then [ PhpReturn callExpr ]
      else [ PhpAssign fv.f0 callExpr, PhpReturn (PhpVar fIdx) ]
  in
    { stmts: newStmts, rest, nextId: uid + 1, used: Set.insert target.declId rArgs.used }

-- | True iff `target` is read via `->valueI` at least once in `stmts`.
hasProjectedRead :: String -> Int -> Array PhpExpr -> Boolean
hasProjectedRead target numFields = any go
  where
  go = case _ of
    PhpPropertyAccess (PhpVar v) prop | v == target ->
      case parseValueFieldIndex prop numFields of
        Just _ -> true
        Nothing -> false
    PhpFunction _ _ _ _ -> false
    PhpCompactFunction _ _ _ _ -> false
    other -> any go (children other)

-- | True iff `target` is never reassigned, never captured by any nested closure,
-- | and every single read of `target` in `stmts` is `PhpPropertyAccess (PhpVar target) "valueI"`
-- | with `0 <= I < numFields`.
isOnlyProjectedIn :: String -> Int -> Array PhpExpr -> Boolean
isOnlyProjectedIn target numFields = all goStmt
  where
  goStmt = case _ of
    PhpAssign v rhs -> v /= target && goExpr rhs
    PhpAssignExpr (PhpVar v) _ | v == target -> false
    PhpAssignExpr lhs rhs -> goExpr lhs && goExpr rhs
    PhpIf cond t e -> goExpr cond && all goStmt t && all goStmt e
    PhpWhile cond b -> goExpr cond && all goStmt b
    PhpTryCatch t errVar c -> errVar /= target && all goStmt t && all goStmt c
    PhpSwitch subj cases def ->
      goExpr subj
        && all (\c -> all goExpr c.matchCases && all goStmt c.stmts) cases
        && case def of
          Just d -> all goStmt d
          Nothing -> true
    other -> goExpr other

  goExpr = case _ of
    PhpPropertyAccess (PhpVar v) prop | v == target ->
      case parseValueFieldIndex prop numFields of
        Just _ -> true
        Nothing -> false
    PhpVar v -> v /= target
    PhpFunction caps _ _ _ -> not (any (\c -> stripRef c == target) caps)
    PhpCompactFunction caps _ _ _ -> not (any (\c -> stripRef c == target) caps)
    other -> all goExpr (children other)

substProjectedVar :: String -> Array String -> Array PhpExpr -> Array PhpExpr
substProjectedVar target fieldVars = map go
  where
  numFields = A.length fieldVars
  go expr = case expr of
    PhpPropertyAccess (PhpVar v) prop
      | v == target
      , Just idx <- parseValueFieldIndex prop numFields
      , Just fv <- A.index fieldVars idx -> PhpVar fv
    PhpFunction _ _ _ _ -> expr
    PhpCompactFunction _ _ _ _ -> expr
    PhpCompactLoop _ _ _ _ -> expr
    PhpNativeFunction _ _ _ _ -> expr
    PhpUncurriedFunction _ _ _ _ -> expr
    PhpPrivateFunction _ _ _ _ -> expr
    PhpGlobalAssign _ _ -> expr
    _ -> mapChildren go expr
