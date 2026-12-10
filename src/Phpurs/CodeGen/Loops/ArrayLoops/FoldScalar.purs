-- | Scalar record accumulator replacement for `Data.Foldable.foldlArray` (with
-- | parallel temp-var commits and in-place COW self-field `snoc` pushes), plus
-- | dispatch to `FoldSnoc` when the accumulator is a plain array.
module Phpurs.CodeGen.Loops.ArrayLoops.FoldScalar
  ( tryLowerOptimizedFoldl
  ) where

import Prelude

import Data.Array as Array
import Data.Array.NonEmpty as NEA
import Data.Foldable (all, any, foldl)
import Data.Map (Map)
import Data.Map as Map
import Data.Maybe (Maybe(..))
import Data.Set (Set)
import Data.Set as Set
import Data.Tuple (Tuple(..))
import Phpurs.CodeGen.Context (TranslationContext, TranslationResult, valueContext)
import Phpurs.CodeGen.Expr.Support (Translate, translateValue)
import Phpurs.CodeGen.Loops.ArrayLoops.FoldSnoc
  ( buildFoldWhile
  , collectTailLeaves
  , tryLowerSnocFold
  )
import Phpurs.CodeGen.Loops.ArrayLoops.Support (matchCall2)
import Phpurs.CodeGen.Loops.Common
  ( StepOut
  , TwoArgAbs
  , bindLoopVar
  , bindScalarLoopVar
  , isLocalTco
  , peelTco
  , pushStmt
  , translatePureStepWith
  )
import Phpurs.CodeGen.Loops.ScalarRecord
  ( collectRecordPropAccesses
  , emitScalarInit
  , matchRecordProps
  , recordKeySet
  )
import Phpurs.PhpAst (PhpExpr(..))
import PureScript.Backend.Optimizer.Codegen.Tco (TcoExpr)
import PureScript.Backend.Optimizer.CoreFn (Literal(..), Prop(..))
import PureScript.Backend.Optimizer.FreeVars (localId)
import PureScript.Backend.Optimizer.Syntax (BackendAccessor(..), BackendSyntax(..), Level, Pair(..))

-- | Attempt specialized `foldlArray` lowering: first scalar record accumulator
-- | replacement, then in-place COW `Data.Array.snoc` lowering.
tryLowerOptimizedFoldl
  :: Translate
  -> TranslationContext
  -> Int
  -> TwoArgAbs
  -> TcoExpr
  -> TcoExpr
  -> Maybe TranslationResult
tryLowerOptimizedFoldl translate ctx nextId foldAbs initArg xs =
  case findFoldScalarKeys foldAbs.p1Lvl initArg foldAbs.body of
    Just keys -> Just (emitScalarRecordFold translate ctx nextId foldAbs keys initArg xs)
    Nothing -> tryLowerSnocFold translate ctx nextId foldAbs initArg xs

-- | Prove that `accLvl` never escapes `body` (read only via `GetProp`, or
-- | returned unchanged / updated via `LitRecord` / `Update` in tail
-- | position) and extract the common unique key set (1..8 fields).
findFoldScalarKeys :: Level -> TcoExpr -> TcoExpr -> Maybe (Array String)
findFoldScalarKeys accLvl initArg body = do
  let leaves = collectTailLeaves body
  if Array.null leaves then Nothing
  else do
    keySet <- inferRecordKeySet accLvl initArg leaves
    if Set.isEmpty keySet || Set.size keySet > 8 then Nothing
    else if not (all (validScalarLeaf accLvl keySet) leaves) then Nothing
    else if not (any (isUpdateOrLit accLvl) leaves) then Nothing
    else do
      accessed <- collectNonTailAccProps accLvl body
      if all (\k -> Set.member k keySet) accessed then Just (Array.fromFoldable keySet)
      else Nothing

inferRecordKeySet :: Level -> TcoExpr -> Array TcoExpr -> Maybe (Set String)
inferRecordKeySet accLvl initArg leaves = case recordKeySet initArg of
  Just ks -> Just ks
  Nothing -> Array.findMap recordKeySet (Array.filter (not <<< isLocalTco accLvl) leaves)

isUpdateOrLit :: Level -> TcoExpr -> Boolean
isUpdateOrLit accLvl expr = case peelTco expr of
  Lit _ | Just _ <- matchRecordProps expr -> true
  Update base _ | isLocalTco accLvl base -> true
  _ -> false

validScalarLeaf :: Level -> Set String -> TcoExpr -> Boolean
validScalarLeaf accLvl keySet expr = case peelTco expr of
  Local _ l | l == accLvl -> true
  Update base props | isLocalTco accLvl base ->
    all (\(Prop k _) -> Set.member k keySet) props
  _ -> recordKeySet expr == Just keySet

-- | Collect all `GetProp` accesses on `accLvl` in non-tail positions and
-- | inside leaf value expressions; returns `Nothing` if `accLvl` escapes.
collectNonTailAccProps :: Level -> TcoExpr -> Maybe (Set String)
collectNonTailAccProps accLvl expr = case peelTco expr of
  Let _ l val inner -> do
    s1 <- collectRecordPropAccesses accLvl val
    if l == accLvl then Just s1
    else Set.union s1 <$> collectNonTailAccProps accLvl inner
  Branch pairs def -> do
    sPairs <- foldl
      ( \mbAcc (Pair c b) -> do
          acc <- mbAcc
          sc <- collectRecordPropAccesses accLvl c
          sb <- collectNonTailAccProps accLvl b
          pure (Set.union acc (Set.union sc sb))
      )
      (Just Set.empty)
      (NEA.toArray pairs)
    sd <- collectNonTailAccProps accLvl def
    pure (Set.union sPairs sd)
  Fail _ -> Just Set.empty
  Local _ l | l == accLvl -> Just Set.empty
  _ ->
    let
      propList = case peelTco expr of
        Update base ps | isLocalTco accLvl base -> Just (Array.fromFoldable ps)
        _ -> matchRecordProps expr
    in
      case propList of
        Just props ->
          foldl
            (\mbAcc (Prop _ v) -> Set.union <$> mbAcc <*> collectRecordPropAccesses accLvl v)
            (Just Set.empty)
            props
        Nothing -> Nothing

-- | Lower a record-accumulator `foldlArray` into index-named PHP scalar locals
-- | (`__al_fs_<baseId>_<idx>`, safe for arbitrary quoted PureScript labels),
-- | evaluating `initArg` before `xs` and rebuilding the record once on exit.
emitScalarRecordFold
  :: Translate
  -> TranslationContext
  -> Int
  -> TwoArgAbs
  -> Array String
  -> TcoExpr
  -> TcoExpr
  -> TranslationResult
emitScalarRecordFold translate ctx nextId foldAbs keys initArg xs =
  let
    baseId = nextId
    stepLbl = "al_fs_next_" <> show baseId
    fields = Array.mapWithIndex
      (\idx key -> { key, var: "__al_fs_" <> show baseId <> "_" <> show idx })
      keys
    fieldMap = Map.fromFoldable (map (\f -> Tuple f.key f.var) fields)
    initRes = emitScalarInit translate ctx (baseId + 1) fields fieldMap initArg
    resXs = translateValue translate ctx initRes.nextId xs
    oldAcc = localId foldAbs.p1Id foldAbs.p1Lvl
    oldX = localId foldAbs.p2Id foldAbs.p2Lvl
    xVar = oldX <> "_" <> show resXs.nextId
    bodyCtx = bindLoopVar oldX xVar (bindScalarLoopVar oldAcc fieldMap (valueContext ctx))
    stepRes = translatePureStepWith translate bodyCtx [ PhpGoto stepLbl ] (resXs.nextId + 1)
      (emitScalarLeaf translate foldAbs.p1Lvl fieldMap)
      foldAbs.body
    outExpr = PhpAssocArray (map (\f -> { key: f.key, value: PhpVar f.var }) fields)
  in
    buildFoldWhile (initRes.stmts <> resXs.stmts) resXs.expr baseId xVar stepLbl stepRes.stmts
      outExpr
      stepRes.nextId

-- | Emit updates for a leaf verified by `validScalarLeaf` (`Update`, `LitRecord`,
-- | or unchanged `Local accLvl` which is a no-op).
emitScalarLeaf
  :: Translate -> Level -> Map String String -> TranslationContext -> Int -> TcoExpr -> StepOut
emitScalarLeaf translate accLvl fieldMap ctx nextId leaf = case peelTco leaf of
  Update base props | isLocalTco accLvl base ->
    emitPropUpdates translate accLvl fieldMap ctx nextId (Array.fromFoldable props)
  Lit (LitRecord props) ->
    emitPropUpdates translate accLvl fieldMap ctx nextId props
  _ -> { stmts: [], nextId }

emitPropUpdates
  :: Translate
  -> Level
  -> Map String String
  -> TranslationContext
  -> Int
  -> Array (Prop TcoExpr)
  -> StepOut
emitPropUpdates translate accLvl fieldMap ctx nextId props =
  let
    step acc (Prop k v) = case Map.lookup k fieldMap of
      Nothing -> acc
      Just targetVar -> case peelTco v of
        Accessor base (GetProp k') | isLocalTco accLvl base && k' == k -> acc
        _ -> case matchSelfFieldSnoc accLvl k v of
          Just elemExpr ->
            let
              resE = translateValue translate ctx acc.nextId elemExpr
              tmpVar = "__al_fs_sn_" <> show resE.nextId
            in
              { stmts: acc.stmts <> resE.stmts <> [ PhpAssign tmpVar resE.expr ]
              , commits: Array.snoc acc.commits (pushStmt targetVar (PhpVar tmpVar))
              , nextId: resE.nextId + 1
              }
          Nothing ->
            let
              resV = translateValue translate ctx acc.nextId v
              tmpVar = "__al_fs_nv_" <> show resV.nextId
            in
              { stmts: acc.stmts <> resV.stmts <> [ PhpAssign tmpVar resV.expr ]
              , commits: Array.snoc acc.commits (PhpAssign targetVar (PhpVar tmpVar))
              , nextId: resV.nextId + 1
              }
    res = foldl step { stmts: [], commits: [], nextId } props
  in
    { stmts: res.stmts <> res.commits, nextId: res.nextId }

matchSelfFieldSnoc :: Level -> String -> TcoExpr -> Maybe TcoExpr
matchSelfFieldSnoc accLvl propName expr = case matchCall2 "Data.Array" "snoc" expr of
  Just { a: arrExpr, b: elemExpr } -> case peelTco arrExpr of
    Accessor base (GetProp p) | isLocalTco accLvl base && p == propName -> Just elemExpr
    _ -> Nothing
  Nothing -> Nothing
