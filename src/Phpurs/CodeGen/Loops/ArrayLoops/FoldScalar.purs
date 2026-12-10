-- | Scalar record accumulator lowering and in-place COW `Data.Array.snoc`
-- | lowering for `Data.Foldable.foldlArray`.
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
import Phpurs.CodeGen.Loops.ArrayLoops.Support (incStmt, matchCall2, pushStmt)
import Phpurs.CodeGen.Loops.Common
  ( TwoArgAbs
  , countTcoLevel
  , failedPatternMatchStmt
  , isLocalTco
  , peelTco
  )
import Phpurs.CodeGen.Loops.PureLoops.State (emitScalarInit)
import Phpurs.CodeGen.Loops.PureLoops.Support (matchRecordProps)
import Phpurs.PhpAst (PhpExpr(..))
import Phpurs.PhpAst.Names (safeName)
import PureScript.Backend.Optimizer.Codegen.Tco (TcoExpr(..))
import PureScript.Backend.Optimizer.CoreFn (Prop(..))
import PureScript.Backend.Optimizer.FreeVars (localId)
import PureScript.Backend.Optimizer.Syntax (BackendAccessor(..), BackendSyntax(..), Level, Pair(..))
import PureScript.Backend.Optimizer.Syntax as Syn

type StepOut = { stmts :: Array PhpExpr, nextId :: Int }
type LeafEmitter = TranslationContext -> Int -> TcoExpr -> StepOut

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
    Nothing ->
      if hasTailSnoc foldAbs.p1Lvl foldAbs.body then
        Just (emitSnocFold translate ctx nextId foldAbs initArg xs)
      else Nothing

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

recordKeySet :: TcoExpr -> Maybe (Set String)
recordKeySet expr = do
  props <- matchRecordProps expr
  let ks = Set.fromFoldable (map (\(Prop k _) -> k) props)
  if Set.size ks == Array.length props then Just ks else Nothing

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

collectTailLeaves :: TcoExpr -> Array TcoExpr
collectTailLeaves expr = case peelTco expr of
  Let _ _ _ inner -> collectTailLeaves inner
  Branch pairs def ->
    Array.concatMap (\(Pair _ b) -> collectTailLeaves b) (NEA.toArray pairs)
      <> collectTailLeaves def
  Fail _ -> []
  _ -> [ expr ]

-- | Collect all `GetProp` accesses on `accLvl` in non-tail positions and
-- | inside leaf value expressions; returns `Nothing` if `accLvl` escapes.
collectNonTailAccProps :: Level -> TcoExpr -> Maybe (Set String)
collectNonTailAccProps accLvl expr = case peelTco expr of
  Let _ l val inner -> do
    s1 <- collectExprProps accLvl val
    if l == accLvl then Just s1
    else Set.union s1 <$> collectNonTailAccProps accLvl inner
  Branch pairs def -> do
    sPairs <- foldl
      ( \mbAcc (Pair c b) -> do
          acc <- mbAcc
          sc <- collectExprProps accLvl c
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
            (\mbAcc (Prop _ v) -> Set.union <$> mbAcc <*> collectExprProps accLvl v)
            (Just Set.empty)
            props
        Nothing -> Nothing

collectExprProps :: Level -> TcoExpr -> Maybe (Set String)
collectExprProps target expr@(TcoExpr _ syntax) = case syntax of
  Typed _ inner -> collectExprProps target inner
  Syn.TypeApp inner _ -> collectExprProps target inner
  Accessor base (GetProp prop) | isLocalTco target base -> Just (Set.singleton prop)
  Local _ l | l == target -> Nothing
  Let _ l val body -> do
    s1 <- collectExprProps target val
    if l == target then Just s1
    else Set.union s1 <$> collectExprProps target body
  EffectBind _ l val body -> do
    s1 <- collectExprProps target val
    if l == target then Just s1
    else Set.union s1 <$> collectExprProps target body
  Abs _ _ -> if countTcoLevel target expr == 0 then Just Set.empty else Nothing
  UncurriedAbs _ _ -> if countTcoLevel target expr == 0 then Just Set.empty else Nothing
  UncurriedEffectAbs _ _ -> if countTcoLevel target expr == 0 then Just Set.empty else Nothing
  EffectDefer _ -> if countTcoLevel target expr == 0 then Just Set.empty else Nothing
  LetRec l binds body ->
    if l == target then Just Set.empty
    else if all (\(Tuple _ rhs) -> countTcoLevel target rhs == 0) (NEA.toArray binds) then
      collectExprProps target body
    else Nothing
  other ->
    foldl
      (\mbAcc child -> Set.union <$> mbAcc <*> collectExprProps target child)
      (Just Set.empty)
      other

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
    resXs = translateValue translate ctx nextId xs
    baseId = resXs.nextId
    stepLbl = "al_fs_next_" <> show baseId
    fields = map (\k -> { key: k, var: "__al_fs_" <> safeName k <> "_" <> show baseId }) keys
    fieldMap = Map.fromFoldable (map (\f -> Tuple f.key f.var) fields)
    initRes = emitScalarInit translate ctx (baseId + 1) fields fieldMap initArg
    oldAcc = localId foldAbs.p1Id foldAbs.p1Lvl
    oldX = localId foldAbs.p2Id foldAbs.p2Lvl
    xVar = oldX <> "_" <> show initRes.nextId
    bodyCtx = (valueContext ctx)
      { boundVars = Map.insert oldX xVar (Map.delete oldAcc ctx.boundVars)
      , scalarRecordVars = Map.insert oldAcc fieldMap (Map.delete oldX ctx.scalarRecordVars)
      }
    stepRes = emitStep translate bodyCtx (initRes.nextId + 1) stepLbl
      (emitScalarLeaf translate foldAbs.p1Lvl fieldMap)
      foldAbs.body
    outExpr = PhpAssocArray (map (\f -> { key: f.key, value: PhpVar f.var }) fields)
  in
    buildFoldWhile (resXs.stmts <> initRes.stmts) resXs.expr baseId xVar stepLbl stepRes.stmts
      outExpr
      stepRes.nextId

buildFoldWhile
  :: Array PhpExpr
  -> PhpExpr
  -> Int
  -> String
  -> String
  -> Array PhpExpr
  -> PhpExpr
  -> Int
  -> TranslationResult
buildFoldWhile preStmts xsExpr baseId xVar stepLbl stepStmts outExpr nextId =
  let
    srcVar = "__al_src_" <> show baseId
    lenVar = "__al_len_" <> show baseId
    iVar = "__al_i_" <> show baseId
  in
    { stmts:
        preStmts <>
          [ PhpAssign srcVar xsExpr
          , PhpAssign lenVar (PhpNamedCall "\\count" [ PhpVar srcVar ])
          , PhpAssign iVar (PhpInt 0)
          , PhpWhile (PhpBinOp "<" (PhpVar iVar) (PhpVar lenVar))
              ( [ PhpAssign xVar (PhpArrayIndex (PhpVar srcVar) (PhpVar iVar)) ]
                  <> stepStmts
                  <> [ PhpLabel stepLbl, incStmt iVar ]
              )
          ]
    , expr: outExpr
    , nextId
    }

emitScalarLeaf :: Translate -> Level -> Map String String -> LeafEmitter
emitScalarLeaf translate accLvl fieldMap ctx nextId leaf = case peelTco leaf of
  Local _ l | l == accLvl -> { stmts: [], nextId }
  Update base props | isLocalTco accLvl base ->
    emitPropUpdates translate accLvl fieldMap ctx nextId (Array.fromFoldable props)
  _ -> case matchRecordProps leaf of
    Just props -> emitPropUpdates translate accLvl fieldMap ctx nextId props
    Nothing -> { stmts: [], nextId }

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

hasTailSnoc :: Level -> TcoExpr -> Boolean
hasTailSnoc accLvl body = any isAccSnoc (collectTailLeaves body)
  where
  isAccSnoc expr = case matchCall2 "Data.Array" "snoc" expr of
    Just { a } -> isLocalTco accLvl a
    Nothing -> false

emitSnocFold
  :: Translate -> TranslationContext -> Int -> TwoArgAbs -> TcoExpr -> TcoExpr -> TranslationResult
emitSnocFold translate ctx nextId foldAbs initArg xs =
  let
    resInit = translateValue translate ctx nextId initArg
    resXs = translateValue translate ctx resInit.nextId xs
    baseId = resXs.nextId
    accVar = "__al_acc_" <> show baseId
    stepLbl = "al_sn_next_" <> show baseId
    oldAcc = localId foldAbs.p1Id foldAbs.p1Lvl
    oldX = localId foldAbs.p2Id foldAbs.p2Lvl
    xVar = oldX <> "_" <> show (baseId + 1)
    bodyCtx = (valueContext ctx)
      { boundVars = Map.insert oldX xVar (Map.insert oldAcc accVar ctx.boundVars)
      , scalarRecordVars = Map.delete oldX (Map.delete oldAcc ctx.scalarRecordVars)
      }
    stepRes = emitStep translate bodyCtx (baseId + 2) stepLbl
      (emitSnocLeaf translate foldAbs.p1Lvl accVar)
      foldAbs.body
  in
    buildFoldWhile (resInit.stmts <> resXs.stmts <> [ PhpAssign accVar resInit.expr ])
      resXs.expr
      baseId
      xVar
      stepLbl
      stepRes.stmts
      (PhpVar accVar)
      stepRes.nextId

emitSnocLeaf :: Translate -> Level -> String -> LeafEmitter
emitSnocLeaf translate accLvl accVar ctx nextId leaf = case peelTco leaf of
  Local _ l | l == accLvl -> { stmts: [], nextId }
  _ -> case matchCall2 "Data.Array" "snoc" leaf of
    Just { a, b: elemExpr } | isLocalTco accLvl a ->
      let
        resE = translateValue translate ctx nextId elemExpr
      in
        if countTcoLevel accLvl elemExpr > 0 then
          let
            tmpVar = "__al_sn_v_" <> show resE.nextId
          in
            { stmts: resE.stmts <> [ PhpAssign tmpVar resE.expr, pushStmt accVar (PhpVar tmpVar) ]
            , nextId: resE.nextId + 1
            }
        else
          { stmts: resE.stmts <> [ pushStmt accVar resE.expr ], nextId: resE.nextId }
    _ ->
      let
        resL = translateValue translate ctx nextId leaf
      in
        { stmts: resL.stmts <> [ PhpAssign accVar resL.expr ], nextId: resL.nextId }

emitStep :: Translate -> TranslationContext -> Int -> String -> LeafEmitter -> TcoExpr -> StepOut
emitStep translate ctx nextId stepLbl emitLeaf expr = case peelTco expr of
  Let mbId lvl val inner ->
    let
      resVal = translateValue translate ctx nextId val
      oldKey = localId mbId lvl
      phpVar = oldKey <> "_" <> show resVal.nextId
      innerCtx = ctx
        { boundVars = Map.insert oldKey phpVar ctx.boundVars
        , scalarRecordVars = Map.delete oldKey ctx.scalarRecordVars
        , nullableMaybeVars = Map.delete oldKey ctx.nullableMaybeVars
        }
      resInner = emitStep translate innerCtx (resVal.nextId + 1) stepLbl emitLeaf inner
    in
      { stmts: resVal.stmts <> [ PhpAssign phpVar resVal.expr ] <> resInner.stmts
      , nextId: resInner.nextId
      }
  Branch pairs def ->
    let
      armStep acc (Pair cond arm) =
        let
          resC = translateValue translate ctx acc.nextId cond
          resA = emitStep translate ctx resC.nextId stepLbl emitLeaf arm
        in
          { stmts: acc.stmts <> resC.stmts
              <> [ PhpIf resC.expr (resA.stmts <> [ PhpGoto stepLbl ]) [] ]
          , nextId: resA.nextId
          }
      resPairs = foldl armStep { stmts: [], nextId } (NEA.toArray pairs)
      resDef = emitStep translate ctx resPairs.nextId stepLbl emitLeaf def
    in
      { stmts: resPairs.stmts <> resDef.stmts, nextId: resDef.nextId }
  Fail _ -> { stmts: [ failedPatternMatchStmt ], nextId }
  _ -> emitLeaf ctx nextId expr
