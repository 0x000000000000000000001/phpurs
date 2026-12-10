-- | Progression-sieve recognizer for `Phpurs.TastPass.ListFusion`: proves
-- | recursive `sieve (Cons p xs) = Cons p (sieve (filter (\x -> mod x p /= 0) xs))`.
module Phpurs.TastPass.ListFusion.Sieve (proveSieve) where

import Prelude

import Data.Array as A
import Data.Array.NonEmpty as NEA
import Data.Maybe (Maybe(..))
import Data.Set as Set
import Data.Tuple (Tuple(..))
import Phpurs.Budget as Budget
import Phpurs.TastPass.Common.NeutralExpr (bounded, collectFlatApps, integer, local, peel, require)
import Phpurs.TastPass.ListFusion.Layout
  ( ListLayout
  , bLvl
  , collectAbs
  , isField
  , isNilExpr
  , matchConsExpr
  , matchListBranch
  )
import Phpurs.TastPass.ListFusion.Recognize (proveFilter)
import PureScript.Backend.Optimizer.CoreFn (Ident, ModuleName, Qualified(..))
import PureScript.Backend.Optimizer.Semantics (NeutralExpr)
import PureScript.Backend.Optimizer.Syntax
  ( BackendOperator(..)
  , BackendOperator1(..)
  , BackendOperator2(..)
  , BackendOperatorNum(..)
  , BackendOperatorOrd(..)
  , BackendSyntax(..)
  , Level
  )

proveSieve :: ModuleName -> Array ListLayout -> Ident -> NeutralExpr -> Maybe ListLayout
proveSieve mn layouts ident expr = do
  require (bounded Budget.proofNodes expr)
  let fn = collectAbs expr
  case fn.params of
    [ lst ] -> A.findMap (matchSieveBody mn ident (bLvl lst) fn.body) layouts
    _ -> Nothing

matchSieveBody :: ModuleName -> Ident -> Level -> NeutralExpr -> ListLayout -> Maybe ListLayout
matchSieveBody mn ident lstLvl body layout = do
  { nilArm, consArm } <- matchListBranch layout lstLvl body
  require (isNilExpr layout nilArm || local lstLvl nilArm)
  case peel consArm of
    Let _ pLvl pVal rest | isField layout lstLvl layout.head pVal ->
      matchSieveCons mn ident layout lstLvl pLvl rest
    _ -> Nothing

matchSieveCons
  :: ModuleName -> Ident -> ListLayout -> Level -> Level -> NeutralExpr -> Maybe ListLayout
matchSieveCons mn ident layout lstLvl pLvl expr = case peel expr of
  LetRec filtLvl binds inner -> do
    verifySieveFilter layout pLvl filtLvl binds
    arg <- matchSieveConsRecurse mn ident layout pLvl inner
    verifyFilterCall layout lstLvl filtLvl arg
    Just layout
  _ -> do
    arg <- matchSieveConsRecurse mn ident layout pLvl expr
    case peel arg of
      LetRec filtLvl binds inner -> do
        verifySieveFilter layout pLvl filtLvl binds
        verifyFilterCall layout lstLvl filtLvl inner
        Just layout
      _ -> Nothing

matchSieveConsRecurse
  :: ModuleName -> Ident -> ListLayout -> Level -> NeutralExpr -> Maybe NeutralExpr
matchSieveConsRecurse mn ident layout pLvl expr = do
  cons <- matchConsExpr layout expr
  require (local pLvl cons.head)
  let Tuple sieveFn sieveArgs = collectFlatApps cons.tail
  case peel sieveFn, sieveArgs of
    Var (Qualified (Just qm) qi), [ arg ] | qm == mn && qi == ident -> Just arg
    _, _ -> Nothing

-- | Verify a local stable filter with divisor `pLvl` (safe because
-- | `makeSieveGuardExpr` enforces `lo >= 2`).
verifySieveFilter
  :: ListLayout -> Level -> Level -> NEA.NonEmptyArray (Tuple Ident NeutralExpr) -> Maybe Unit
verifySieveFilter layout pLvl filtLvl binds = case NEA.toArray binds of
  [ Tuple _ filtFn ] -> do
    fp <- proveFilter [ layout ] (Set.singleton pLvl) filtLvl filtFn
    require (fp.stable && isNotDivisiblePred fp.elemLvl pLvl fp.predExpr)
  _ -> Nothing

verifyFilterCall :: ListLayout -> Level -> Level -> NeutralExpr -> Maybe Unit
verifyFilterCall layout lstLvl filtLvl expr = do
  let Tuple callFn callArgs = collectFlatApps expr
  require (local filtLvl callFn)
  case callArgs of
    [ f0, f1 ] -> require (isField layout lstLvl layout.tail f0 && isNilExpr layout f1)
    _ -> Nothing

isNotDivisiblePred :: Level -> Level -> NeutralExpr -> Boolean
isNotDivisiblePred elemLvl pLvl expr = case peel expr of
  PrimOp (Op1 OpBooleanNot inner) -> isModEqZero elemLvl pLvl inner
  PrimOp (Op2 (OpIntOrd OpNotEq) a b) -> isModPair elemLvl pLvl a b
  _ -> false
  where
  isModEqZero e p x = case peel x of
    PrimOp (Op2 (OpIntOrd OpEq) a b) -> isModPair e p a b
    _ -> false
  isModPair e p a b = (isMod e p a && integer b == Just 0) || (integer a == Just 0 && isMod e p b)
  isMod e p x = case peel x of
    PrimOp (Op2 (OpIntNum OpMod) l r) -> local e l && local p r
    _ -> false
