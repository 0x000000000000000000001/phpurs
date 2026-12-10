-- | Guarded closed-form scalar induction (SCEV-style) lowering for pure
-- | straight-line constant-step integer TCO loops. Falls back cleanly to the
-- | original loop on non-integer inputs, wrong signs, or 64-bit int overflow.
module Phpurs.PhpPass.ScalarInduction
  ( optimize
  ) where

import Prelude

import Data.Array as A
import Data.Foldable (foldl)
import Data.Map (Map)
import Data.Map as Map
import Data.Maybe (Maybe(..))
import Data.Set (Set)
import Data.Set as Set
import Phpurs.PhpAst (PhpDecl, PhpExpr(..), PhpFile)
import Phpurs.PhpAst.Traversal (localChildren, mapChildren)
import Phpurs.PhpPass.ScalarInduction.Emit (ExitSpec(..), VarRule(..), emitClosedForm)
import Phpurs.PhpPass.StArrayHoist.Analyze
  ( allMentionedVars
  , collectLabels
  , containsGoto
  , hasGotoTo
  , isExitOnlyBlock
  , isTcoLoopLabel
  )
import Phpurs.PhpPass.StArrayHoist.Fold (isPureScalarExpr)

optimize :: PhpFile -> PhpFile
optimize file = file { decls = map transformDecl file.decls }

transformDecl :: PhpDecl -> PhpDecl
transformDecl decl = decl { expression = transformTop decl.expression }

transformTop :: PhpExpr -> PhpExpr
transformTop = case _ of
  PhpNativeFunction name args ret body -> PhpNativeFunction name args ret (processBody body)
  PhpPrivateFunction name args ret body -> PhpPrivateFunction name args ret (processBody body)
  PhpUncurriedFunction name args ret body -> PhpUncurriedFunction name args ret (processBody body)
  PhpCompactLoop name args ret body -> PhpCompactLoop name args ret (processBody body)
  PhpGlobalAssign name rhs -> PhpGlobalAssign name (transformNested rhs)
  other -> transformNested other

transformNested :: PhpExpr -> PhpExpr
transformNested = case _ of
  PhpFunction caps args ret body -> PhpFunction caps args ret (processBody body)
  PhpCompactFunction caps args ret body -> PhpCompactFunction caps args ret (processBody body)
  other -> mapChildren transformNested other

processBody :: Array PhpExpr -> Array PhpExpr
processBody stmts0 =
  let
    recursed = map transformNested stmts0
  in
    rewriteBlock (allMentionedVars recursed) recursed

rewriteBlock :: Set String -> Array PhpExpr -> Array PhpExpr
rewriteBlock existing0 = go existing0 []
  where
  go existing before remaining = case A.uncons remaining of
    Nothing -> before
    Just { head, tail } -> case head of
      PhpLabel lbl | isTcoLoopLabel lbl ->
        case tryCloseLoop existing before lbl tail of
          Just res -> go res.existing (before <> res.emitted) res.afterLoop
          Nothing -> go existing (A.snoc before head) tail
      other -> go existing (A.snoc before (mapSubBlocks (rewriteBlock existing) other)) tail

tryCloseLoop
  :: Set String
  -> Array PhpExpr
  -> String
  -> Array PhpExpr
  -> Maybe { existing :: Set String, emitted :: Array PhpExpr, afterLoop :: Array PhpExpr }
tryCloseLoop existing before lbl tail = do
  lastBackIdx <- A.findLastIndex (containsGoto lbl) tail
  let
    loopBody = A.take (lastBackIdx + 1) tail
    afterLoop = A.drop (lastBackIdx + 1) tail
    internalLabels = collectLabels loopBody
    protected = Set.insert lbl internalLabels
  if hasGotoTo protected before || hasGotoTo protected afterLoop then Nothing
  else case A.uncons loopBody of
    Just { head: exitIf@(PhpIf exitCond exitBody []), tail: rest1 }
      | isExitOnlyBlock lbl internalLabels exitBody -> do
          stepMap <- buildLoopStepMap lbl rest1
          let
            modified = Set.fromFoldable (Map.keys stepMap)
            liveSet = computeLiveVars modified stepMap exitCond exitBody afterLoop
          exitSpec <- matchExitSpec modified stepMap exitCond
          rules <- classifyLiveVars exitSpec modified liveSet stepMap
          Just (emitClosedForm existing lbl exitIf exitSpec rules loopBody afterLoop)
    _ -> Nothing

buildLoopStepMap :: String -> Array PhpExpr -> Maybe (Map String PhpExpr)
buildLoopStepMap lbl rest1 = case A.unsnoc rest1 of
  Just { init: bodyStmts, last: PhpGoto backLbl } | backLbl == lbl ->
    case buildStepMap Map.empty bodyStmts of
      Just m -> Just m
      Nothing -> buildBranchedStepMap lbl bodyStmts
  _ -> Nothing

buildBranchedStepMap :: String -> Array PhpExpr -> Maybe (Map String PhpExpr)
buildBranchedStepMap lbl stmts = do
  ifIdx <- A.findIndex isTailBackIf stmts
  let
    pre = A.take ifIdx stmts
    post = A.drop (ifIdx + 1) stmts
  case A.index stmts ifIdx of
    Just (PhpIf cond thenStmts []) | isPureCondExpr cond -> case A.unsnoc thenStmts of
      Just { init: thenAssigns, last: PhpGoto bLbl } | bLbl == lbl -> do
        preEnv <- buildStepMap Map.empty pre
        let cond' = substEnv preEnv cond
        thenEnv <- buildStepMap preEnv thenAssigns
        elseEnv <- buildStepMap preEnv post
        let
          allKeys = Set.union (Set.fromFoldable (Map.keys thenEnv))
            (Set.fromFoldable (Map.keys elseEnv))
        Just
          ( foldl
              ( \acc k ->
                  let
                    tv = case Map.lookup k thenEnv of
                      Just e -> e
                      Nothing -> PhpVar k
                    ev = case Map.lookup k elseEnv of
                      Just e -> e
                      Nothing -> PhpVar k
                  in
                    Map.insert k (if tv == ev then tv else PhpTernary cond' tv ev) acc
              )
              Map.empty
              (Set.toUnfoldable allKeys :: Array String)
          )
      _ -> Nothing
    _ -> Nothing
  where
  isTailBackIf = case _ of
    PhpIf _ _ [] -> true
    _ -> false

buildStepMap :: Map String PhpExpr -> Array PhpExpr -> Maybe (Map String PhpExpr)
buildStepMap initEnv stmts = foldl step (Just initEnv) stmts
  where
  step mbEnv stmt = do
    env <- mbEnv
    case stmt of
      PhpAssign v rhs | isPureScalarExpr rhs -> Just (Map.insert v (substEnv env rhs) env)
      _ -> Nothing

isPureCondExpr :: PhpExpr -> Boolean
isPureCondExpr = case _ of
  PhpBinOp "%" l (PhpInt k) | k /= 0 -> isPureCondExpr l
  PhpBinOp op l r | op /= "/" && op /= "%" -> isPureCondExpr l && isPureCondExpr r
  PhpUnaryOp "!" x -> isPureCondExpr x
  other -> isPureScalarExpr other

substEnv :: Map String PhpExpr -> PhpExpr -> PhpExpr
substEnv env = go
  where
  go = case _ of
    PhpVar v -> case Map.lookup v env of
      Just e -> e
      Nothing -> PhpVar v
    other -> mapChildren go other

computeLiveVars
  :: Set String
  -> Map String PhpExpr
  -> PhpExpr
  -> Array PhpExpr
  -> Array PhpExpr
  -> Set String
computeLiveVars modified stepMap exitCond exitBody afterLoop =
  fixpoint
    ( Set.intersection modified
        (Set.unions [ varsInExpr exitCond, varsInStmts exitBody, varsInStmts afterLoop ])
    )
  where
  fixpoint cur =
    let
      next = foldl
        ( \acc v -> case Map.lookup v stepMap of
            Just rhs -> Set.union acc (Set.intersection modified (varsInExpr rhs))
            Nothing -> acc
        )
        cur
        (Set.toUnfoldable cur :: Array String)
    in
      if next == cur then cur else fixpoint next

matchExitSpec :: Set String -> Map String PhpExpr -> PhpExpr -> Maybe ExitSpec
matchExitSpec modified stepMap = case _ of
  PhpBinOp op (PhpVar iv) bound | isInvariantScalar modified bound ->
    case Map.lookup iv stepMap of
      Just rhs -> matchStepAndExit iv bound op rhs
      Nothing -> Nothing
  _ -> Nothing

isInvariantScalar :: Set String -> PhpExpr -> Boolean
isInvariantScalar modified = case _ of
  PhpInt _ -> true
  PhpVar v -> not (Set.member v modified)
  _ -> false

matchStepAndExit :: String -> PhpExpr -> String -> PhpExpr -> Maybe ExitSpec
matchStepAndExit iv bound op rhs = case matchUnitStep iv rhs of
  Just (-1) -> case op of
    o | o == "===" || o == "<=" ->
      Just
        ( ExitSpec
            { iv
            , step: -1
            , bound
            , condGuard: PhpBinOp ">" (PhpVar iv) bound
            , tripExpr: simplifySub (PhpVar iv) bound
            , ivFinal: bound
            , ivLast: simplifyAdd bound (PhpInt 1)
            }
        )
    "<" ->
      Just
        ( ExitSpec
            { iv
            , step: -1
            , bound
            , condGuard: PhpBinOp ">=" (PhpVar iv) bound
            , tripExpr: simplifyAdd (simplifySub (PhpVar iv) bound) (PhpInt 1)
            , ivFinal: simplifySub bound (PhpInt 1)
            , ivLast: bound
            }
        )
    _ -> Nothing
  Just 1 -> case op of
    o | o == "===" || o == ">=" ->
      Just
        ( ExitSpec
            { iv
            , step: 1
            , bound
            , condGuard: PhpBinOp "<" (PhpVar iv) bound
            , tripExpr: simplifySub bound (PhpVar iv)
            , ivFinal: bound
            , ivLast: simplifySub bound (PhpInt 1)
            }
        )
    ">" ->
      Just
        ( ExitSpec
            { iv
            , step: 1
            , bound
            , condGuard: PhpBinOp "<=" (PhpVar iv) bound
            , tripExpr: simplifyAdd (simplifySub bound (PhpVar iv)) (PhpInt 1)
            , ivFinal: simplifyAdd bound (PhpInt 1)
            , ivLast: bound
            }
        )
    _ -> Nothing
  _ -> Nothing

matchUnitStep :: String -> PhpExpr -> Maybe Int
matchUnitStep iv = case _ of
  PhpBinOp "+" (PhpVar v) (PhpInt 1) | v == iv -> Just 1
  PhpBinOp "+" (PhpInt 1) (PhpVar v) | v == iv -> Just 1
  PhpBinOp "-" (PhpVar v) (PhpInt 1) | v == iv -> Just (-1)
  PhpBinOp "+" (PhpVar v) (PhpInt (-1)) | v == iv -> Just (-1)
  _ -> Nothing

classifyLiveVars
  :: ExitSpec -> Set String -> Set String -> Map String PhpExpr -> Maybe (Array VarRule)
classifyLiveVars (ExitSpec spec) modified liveSet stepMap =
  foldl
    ( \mbAcc v -> do
        acc <- mbAcc
        rule <- classifyOne spec.iv modified stepMap v
        Just (A.snoc acc rule)
    )
    (Just [])
    (A.filter (\v -> v /= spec.iv) (Set.toUnfoldable liveSet :: Array String))

classifyOne :: String -> Set String -> Map String PhpExpr -> String -> Maybe VarRule
classifyOne iv modified stepMap v = do
  rhs <- Map.lookup v stepMap
  case rhs of
    PhpBinOp "+" (PhpVar v') delta | v' == v && isInvariantScalar modified delta ->
      Just (LinearAdd v delta)
    PhpBinOp "+" delta (PhpVar v') | v' == v && isInvariantScalar modified delta ->
      Just (LinearAdd v delta)
    PhpBinOp "-" (PhpVar v') delta | v' == v && isInvariantScalar modified delta ->
      Just (LinearSub v delta)
    PhpBinOp "+" (PhpVar v') (PhpVar iv') | v' == v && iv' == iv -> Just (ArithSeries v true)
    PhpBinOp "+" (PhpVar iv') (PhpVar v') | v' == v && iv' == iv -> Just (ArithSeries v true)
    PhpBinOp "-" (PhpVar v') (PhpVar iv') | v' == v && iv' == iv -> Just (ArithSeries v false)
    PhpTernary cond thenE (PhpVar v') | v' == v -> case matchModEq iv cond of
      Just { modulus, residue } -> case thenE of
        PhpBinOp "+" (PhpVar v2) (PhpVar iv') | v2 == v && iv' == iv ->
          Just (FilteredSeries v true modulus residue)
        PhpBinOp "+" (PhpVar iv') (PhpVar v2) | v2 == v && iv' == iv ->
          Just (FilteredSeries v true modulus residue)
        PhpBinOp "-" (PhpVar v2) (PhpVar iv') | v2 == v && iv' == iv ->
          Just (FilteredSeries v false modulus residue)
        _ -> Nothing
      Nothing -> Nothing
    _ ->
      let
        deps = Set.intersection modified (varsInExpr rhs)
      in
        if isPureScalarExpr rhs && Set.subset deps (Set.singleton iv) then Just (LastWrite v rhs)
        else Nothing

matchModEq :: String -> PhpExpr -> Maybe { modulus :: Int, residue :: Int }
matchModEq iv = case _ of
  PhpBinOp "===" (PhpBinOp "%" (PhpVar v) (PhpInt m)) (PhpInt r)
    | v == iv && m > 0 && r >= 0 && r < m -> Just { modulus: m, residue: r }
  PhpBinOp "===" (PhpInt r) (PhpBinOp "%" (PhpVar v) (PhpInt m))
    | v == iv && m > 0 && r >= 0 && r < m -> Just { modulus: m, residue: r }
  _ -> Nothing

simplifyAdd :: PhpExpr -> PhpExpr -> PhpExpr
simplifyAdd a b = case a, b of
  PhpInt x, PhpInt y -> PhpInt (x + y)
  PhpInt 0, x -> x
  x, PhpInt 0 -> x
  _, _ -> PhpBinOp "+" a b

simplifySub :: PhpExpr -> PhpExpr -> PhpExpr
simplifySub a b = case a, b of
  PhpInt x, PhpInt y -> PhpInt (x - y)
  x, PhpInt 0 -> x
  _, _ -> PhpBinOp "-" a b

varsInExpr :: PhpExpr -> Set String
varsInExpr = go Set.empty
  where
  go acc = case _ of
    PhpVar v -> Set.insert v acc
    other -> foldl go acc (localChildren other)

varsInStmts :: Array PhpExpr -> Set String
varsInStmts = foldl (\acc s -> Set.union acc (varsInExpr s)) Set.empty

mapSubBlocks :: (Array PhpExpr -> Array PhpExpr) -> PhpExpr -> PhpExpr
mapSubBlocks f = case _ of
  PhpIf cond t e -> PhpIf cond (f t) (f e)
  PhpWhile cond body -> PhpWhile cond (f body)
  PhpTryCatch tryB errVar catchB -> PhpTryCatch (f tryB) errVar (f catchB)
  PhpSwitch subj cases mbDef ->
    PhpSwitch subj (map (\c -> c { stmts = f c.stmts }) cases) (map f mbDef)
  other -> other
