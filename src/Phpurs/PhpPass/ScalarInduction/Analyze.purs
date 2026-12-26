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
import Data.Int as Int
import Data.Int.Bits ((.&.))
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
  Just { step: -1, wrapped } -> case op of
    o | o == "===" || o == "<=" ->
      Just
        ( ExitSpec
            { iv
            , step: -1
            , ivWrapped: wrapped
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
            , ivWrapped: wrapped
            , bound
            , condGuard: PhpBinOp ">=" (PhpVar iv) bound
            , tripExpr: simplifyAdd (simplifySub (PhpVar iv) bound) (PhpInt 1)
            , ivFinal: simplifySub bound (PhpInt 1)
            , ivLast: bound
            }
        )
    _ -> Nothing
  Just { step: 1, wrapped } -> case op of
    o | o == "===" || o == ">=" ->
      Just
        ( ExitSpec
            { iv
            , step: 1
            , ivWrapped: wrapped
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
            , ivWrapped: wrapped
            , bound
            , condGuard: PhpBinOp "<=" (PhpVar iv) bound
            , tripExpr: simplifyAdd (simplifySub bound (PhpVar iv)) (PhpInt 1)
            , ivFinal: simplifyAdd bound (PhpInt 1)
            , ivLast: bound
            }
        )
    _ -> Nothing
  _ -> Nothing

unwrapInt32 :: PhpExpr -> Maybe PhpExpr
unwrapInt32 = case _ of
  PhpBinOp ">>" (PhpBinOp "<<" inner (PhpInt 32)) (PhpInt 32) -> Just inner
  _ -> Nothing

peelInt32 :: PhpExpr -> PhpExpr
peelInt32 expr = case unwrapInt32 expr of
  Just inner -> peelInt32 inner
  Nothing -> expr

matchUnitStep :: String -> PhpExpr -> Maybe { step :: Int, wrapped :: Boolean }
matchUnitStep iv rhs = case unwrapInt32 rhs of
  Just inner -> map (\s -> { step: s, wrapped: true }) (matchRawUnitStep iv inner)
  Nothing -> map (\s -> { step: s, wrapped: false }) (matchRawUnitStep iv rhs)

matchRawUnitStep :: String -> PhpExpr -> Maybe Int
matchRawUnitStep iv = case _ of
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
        rule <- classifyOne spec.iv spec.ivWrapped modified stepMap v
        Just (A.snoc acc rule)
    )
    (Just [])
    (A.filter (\v -> v /= spec.iv) (Set.toUnfoldable liveSet :: Array String))

classifyOne :: String -> Boolean -> Set String -> Map String PhpExpr -> String -> Maybe VarRule
classifyOne iv ivWrapped modified stepMap v = do
  rhs <- Map.lookup v stepMap
  case matchLinearOrSeries iv modified v rhs of
    Just rule -> Just rule
    Nothing -> case rhs of
      PhpTernary cond thenE (PhpVar v') | v' == v -> case matchModEq iv ivWrapped cond of
        Just { modulus, residue } -> matchFilteredSeries iv v modulus residue thenE
        Nothing -> Nothing
      _ ->
        let
          deps = Set.intersection modified (allMentionedVars [ rhs ])
        in
          if isPureScalarExpr rhs && Set.subset deps (Set.singleton iv) then Just (LastWrite v rhs)
          else Nothing

matchLinearOrSeries :: String -> Set String -> String -> PhpExpr -> Maybe VarRule
matchLinearOrSeries iv modified v rhs = case unwrapInt32 rhs of
  Just inner -> matchRawLinearOrSeries iv modified v true inner
  Nothing -> matchRawLinearOrSeries iv modified v false rhs

matchRawLinearOrSeries :: String -> Set String -> String -> Boolean -> PhpExpr -> Maybe VarRule
matchRawLinearOrSeries iv modified v wrapped = case _ of
  PhpBinOp "+" (PhpVar v') delta | v' == v && isInvariantScalar modified delta ->
    Just (LinearAdd v delta wrapped)
  PhpBinOp "+" delta (PhpVar v') | v' == v && isInvariantScalar modified delta ->
    Just (LinearAdd v delta wrapped)
  PhpBinOp "-" (PhpVar v') delta | v' == v && isInvariantScalar modified delta ->
    Just (LinearSub v delta wrapped)
  PhpBinOp "+" (PhpVar v') (PhpVar iv') | v' == v && iv' == iv -> Just (ArithSeries v true wrapped)
  PhpBinOp "+" (PhpVar iv') (PhpVar v') | v' == v && iv' == iv -> Just (ArithSeries v true wrapped)
  PhpBinOp "-" (PhpVar v') (PhpVar iv') | v' == v && iv' == iv -> Just (ArithSeries v false wrapped)
  _ -> Nothing

matchFilteredSeries :: String -> String -> Int -> Int -> PhpExpr -> Maybe VarRule
matchFilteredSeries iv v modulus residue thenE = case unwrapInt32 thenE of
  Just inner -> matchRaw true inner
  Nothing -> matchRaw false thenE
  where
  matchRaw wrapped = case _ of
    PhpBinOp "+" (PhpVar v2) (PhpVar iv') | v2 == v && iv' == iv ->
      Just (FilteredSeries v true modulus residue wrapped)
    PhpBinOp "+" (PhpVar iv') (PhpVar v2) | v2 == v && iv' == iv ->
      Just (FilteredSeries v true modulus residue wrapped)
    PhpBinOp "-" (PhpVar v2) (PhpVar iv') | v2 == v && iv' == iv ->
      Just (FilteredSeries v false modulus residue wrapped)
    _ -> Nothing

matchModEq :: String -> Boolean -> PhpExpr -> Maybe { modulus :: Int, residue :: Int }
matchModEq iv ivWrapped = case _ of
  PhpBinOp "===" lhs (PhpInt r) -> matchModResidue iv ivWrapped lhs r
  PhpBinOp "===" (PhpInt r) rhs -> matchModResidue iv ivWrapped rhs r
  _ -> Nothing

matchModResidue :: String -> Boolean -> PhpExpr -> Int -> Maybe { modulus :: Int, residue :: Int }
matchModResidue iv ivWrapped expr r = case matchModDivisor iv ivWrapped expr of
  Just m | m > 0 && r >= 0 && r < m -> Just { modulus: m, residue: r }
  _ -> Nothing

matchModDivisor :: String -> Boolean -> PhpExpr -> Maybe Int
matchModDivisor iv ivWrapped = case _ of
  PhpBinOp "%" lhs (PhpInt m)
    | m > 0 -> case peel lhs of
        PhpVar v | v == iv -> Just m
        PhpBinOp "+" (PhpBinOp "%" inner (PhpInt m1)) (PhpInt m2)
          | m1 == m && m2 == m -> case peel inner of
              PhpVar v | v == iv -> Just m
              _ -> Nothing
        _ -> Nothing
  PhpBinOp "&" lhs (PhpInt mask)
    | mask > 0 && mask < top && ((mask + 1) .&. mask) == 0 -> case peel lhs of
        PhpVar v | v == iv -> Just (mask + 1)
        _ -> Nothing
  _ -> Nothing
  where
  peel = if ivWrapped then peelInt32 else identity

simplifyAdd :: PhpExpr -> PhpExpr -> PhpExpr
simplifyAdd a b = case a, b of
  PhpInt 0, x -> x
  x, PhpInt 0 -> x
  PhpInt x, PhpInt y | Just s <- Int.fromNumber (Int.toNumber x + Int.toNumber y) -> PhpInt s
  _, _ -> PhpBinOp "+" a b

simplifySub :: PhpExpr -> PhpExpr -> PhpExpr
simplifySub a b = case a, b of
  x, PhpInt 0 -> x
  PhpInt x, PhpInt y | Just d <- Int.fromNumber (Int.toNumber x - Int.toNumber y) -> PhpInt d
  _, _ -> PhpBinOp "-" a b
