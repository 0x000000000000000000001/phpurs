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
      case peel rest of
        Let _ tLvl tVal rest2 | isField layout lstLvl layout.tail tVal ->
          matchSieveCons mn ident layout lstLvl pLvl (Just tLvl) rest2
        _ -> matchSieveCons mn ident layout lstLvl pLvl Nothing rest
    Let _ tLvl tVal rest | isField layout lstLvl layout.tail tVal ->
      case peel rest of
        Let _ pLvl pVal rest2 | isField layout lstLvl layout.head pVal ->
          matchSieveCons mn ident layout lstLvl pLvl (Just tLvl) rest2
        _ -> Nothing
    _ -> Nothing

matchSieveCons
  :: ModuleName
  -> Ident
  -> ListLayout
  -> Level
  -> Level
  -> Maybe Level
  -> NeutralExpr
  -> Maybe ListLayout
matchSieveCons mn ident layout lstLvl pLvl mbTailLvl expr =
  case
    matchFilterAround layout lstLvl pLvl mbTailLvl (matchSieveConsRecurse mn ident layout pLvl) expr
    of
    Just _ -> Just layout
    Nothing -> do
      cons <- matchConsExpr layout expr
      require (local pLvl cons.head)
      matchFilterAround layout lstLvl pLvl mbTailLvl (matchSieveCallExpr mn ident) cons.tail
      Just layout

matchFilterAround
  :: ListLayout
  -> Level
  -> Level
  -> Maybe Level
  -> (NeutralExpr -> Maybe NeutralExpr)
  -> NeutralExpr
  -> Maybe Unit
matchFilterAround layout lstLvl pLvl mbTailLvl matchTarget expr = case peel expr of
  LetRec filtLvl binds inner -> do
    verifySieveFilter layout pLvl filtLvl binds
    case peel inner of
      Let _ resLvl filtCall inner2 -> do
        verifyFilterCall layout lstLvl mbTailLvl filtLvl filtCall
        arg <- matchTarget inner2
        require (local resLvl arg)
      _ -> do
        arg <- matchTarget inner
        verifyFilterCall layout lstLvl mbTailLvl filtLvl arg
  Let _ resLvl rhs inner2 -> case peel rhs of
    LetRec filtLvl binds filtCall -> do
      verifySieveFilter layout pLvl filtLvl binds
      verifyFilterCall layout lstLvl mbTailLvl filtLvl filtCall
      arg <- matchTarget inner2
      require (local resLvl arg)
    _ -> Nothing
  _ -> do
    arg <- matchTarget expr
    case peel arg of
      LetRec filtLvl binds inner -> do
        verifySieveFilter layout pLvl filtLvl binds
        verifyFilterCall layout lstLvl mbTailLvl filtLvl inner
      _ -> Nothing

matchSieveConsRecurse
  :: ModuleName -> Ident -> ListLayout -> Level -> NeutralExpr -> Maybe NeutralExpr
matchSieveConsRecurse mn ident layout pLvl expr = do
  cons <- matchConsExpr layout expr
  require (local pLvl cons.head)
  matchSieveCallExpr mn ident cons.tail

matchSieveCallExpr :: ModuleName -> Ident -> NeutralExpr -> Maybe NeutralExpr
matchSieveCallExpr mn ident expr =
  let
    Tuple sieveFn sieveArgs = collectFlatApps expr
  in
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

verifyFilterCall :: ListLayout -> Level -> Maybe Level -> Level -> NeutralExpr -> Maybe Unit
verifyFilterCall layout lstLvl mbTailLvl filtLvl expr = do
  let Tuple callFn callArgs = collectFlatApps expr
  require (local filtLvl callFn)
  case callArgs of
    [ f0, f1 ] ->
      let
        isTail = isField layout lstLvl layout.tail f0
          || case mbTailLvl of
            Just tl -> local tl f0
            Nothing -> false
      in
        require (isTail && isNilExpr layout f1)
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
