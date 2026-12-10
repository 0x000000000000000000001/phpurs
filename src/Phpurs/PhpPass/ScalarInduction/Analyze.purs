-- | Symbolic step-map construction, liveness fixpoint, exit-condition matching,
-- | and recurrence classification for `Phpurs.PhpPass.ScalarInduction`.
module Phpurs.PhpPass.ScalarInduction.Analyze
  ( buildLoopStepMap
  , classifyLiveVars
  , computeLiveVars
  , matchExitSpec
  ) where

import Prelude

import Data.Array as A
import Data.Foldable (foldl)
import Data.Map (Map)
import Data.Map as Map
import Data.Maybe (Maybe(..))
import Data.Set (Set)
import Data.Set as Set
import Phpurs.PhpAst (PhpExpr(..))
import Phpurs.PhpAst.Analysis (allMentionedVars)
import Phpurs.PhpAst.Traversal (mapChildren)
import Phpurs.PhpPass.ScalarInduction.Emit (ExitSpec(..), VarRule(..))

pureScalarOps :: Set String
pureScalarOps = Set.fromFoldable
  [ "+", "-", "*", "&", "|", "^", "<<", ">>", "===", "!==", "<", "<=", ">", ">=", "&&", "||", "." ]

isPureUnaryOp :: String -> Boolean
isPureUnaryOp op = op == "!" || op == "-" || op == "~" || op == "(int)" || op == "(float)"

isPureScalarExpr :: PhpExpr -> Boolean
isPureScalarExpr = case _ of
  PhpVar _ -> true
  PhpInt _ -> true
  PhpNumber _ -> true
  PhpString _ -> true
  PhpBoolean _ -> true
  PhpNull -> true
  PhpBinOp op a b -> Set.member op pureScalarOps && isPureScalarExpr a && isPureScalarExpr b
  PhpUnaryOp op e -> isPureUnaryOp op && isPureScalarExpr e
  PhpTernary c t e -> isPureScalarExpr c && isPureScalarExpr t && isPureScalarExpr e
  _ -> false

isPureCondExpr :: PhpExpr -> Boolean
isPureCondExpr = case _ of
  PhpBinOp "%" l (PhpInt k) | k /= 0 -> isPureCondExpr l
  PhpBinOp op l r | Set.member op pureScalarOps -> isPureCondExpr l && isPureCondExpr r
  PhpUnaryOp "!" x -> isPureCondExpr x
  other -> isPureScalarExpr other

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
    PhpIf _ thenStmts [] -> case A.last thenStmts of
      Just (PhpGoto bLbl) -> bLbl == lbl
      _ -> false
    _ -> false

buildStepMap :: Map String PhpExpr -> Array PhpExpr -> Maybe (Map String PhpExpr)
buildStepMap initEnv stmts = foldl step (Just initEnv) stmts
  where
  step mbEnv stmt = do
    env <- mbEnv
    case stmt of
      PhpAssign v rhs | isPureScalarExpr rhs -> Just (Map.insert v (substEnv env rhs) env)
      _ -> Nothing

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
        ( Set.unions
            [ allMentionedVars [ exitCond ]
            , allMentionedVars exitBody
            , allMentionedVars afterLoop
            ]
        )
    )
  where
  fixpoint cur =
    let
      next = foldl
        ( \acc v -> case Map.lookup v stepMap of
            Just rhs -> Set.union acc (Set.intersection modified (allMentionedVars [ rhs ]))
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
        deps = Set.intersection modified (allMentionedVars [ rhs ])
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
