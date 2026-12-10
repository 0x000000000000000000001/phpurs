-- | Producer discovery for `Phpurs.TastPass.CountedEndoFusion`: proves
-- | recursive base builders and additive/multiplicative compositions.
module Phpurs.TastPass.CountedEndoFusion.Discover
  ( Binder
  , Context
  , builderType
  , callArgs
  , chain
  , discoverProducers
  , level
  , oneAbs
  , sameModuleVar
  , unary
  ) where

import Prelude

import Data.Array as A
import Data.Array.NonEmpty as NEA
import Data.Foldable (all, foldl)
import Data.Map (Map)
import Data.Map as Map
import Data.Maybe (Maybe(..))
import Data.Tuple (Tuple(..))
import Phpurs.Budget as Budget
import Phpurs.TastPass.Common.NeutralExpr
  ( bounded
  , hasType
  , integer
  , local
  , peel
  , require
  , signature
  )
import Phpurs.TastPass.CountedEndoFusion.Emit (CountExpr(..), mkMul)
import PureScript.Backend.Optimizer.Convert (BackendModule)
import PureScript.Backend.Optimizer.CoreFn (ExprType(..), Ident, ModuleName, Qualified(..))
import PureScript.Backend.Optimizer.Semantics (NeutralExpr)
import PureScript.Backend.Optimizer.Syntax
  ( BackendOperator(..)
  , BackendOperator2(..)
  , BackendOperatorNum(..)
  , BackendOperatorOrd(..)
  , BackendSyntax(..)
  , Level
  , Pair(..)
  )

type Binder = Tuple (Maybe Ident) Level
type Context = { name :: ModuleName, originals :: Map Ident NeutralExpr }

unary :: ExprType
unary = Func [ Int ] Int

chain :: ExprType
chain = Func [ unary, Int ] Int

builderType :: ExprType
builderType = Func [ Int, unary, Int ] Int

privateBuilderType :: ExprType
privateBuilderType = Func [ Int ] chain

hasProducerType :: NeutralExpr -> Boolean
hasProducerType e = hasType builderType e || hasType privateBuilderType e

oneAbs :: NeutralExpr -> Maybe { binder :: Binder, body :: NeutralExpr }
oneAbs expr = case peel expr of
  Abs args body | NEA.length args == 1 -> Just { binder: NEA.head args, body }
  _ -> Nothing

level :: Binder -> Level
level (Tuple _ l) = l

callArgs :: NeutralExpr -> Maybe { fn :: NeutralExpr, args :: Array NeutralExpr }
callArgs expr = case peel expr of
  App fn args -> Just { fn, args: NEA.toArray args }
  _ -> Nothing

localCall :: Level -> Array Level -> NeutralExpr -> Boolean
localCall fn levels expr = case callArgs expr of
  Just c -> local fn c.fn && A.length levels == A.length c.args && all identity
    (A.zipWith local levels c.args)
  _ -> false

sameModuleVar :: Context -> NeutralExpr -> Maybe Ident
sameModuleVar ctx expr = case peel expr of
  Var (Qualified (Just mn) name) | mn == ctx.name -> Just name
  _ -> Nothing

isZeroLambda :: NeutralExpr -> Boolean
isZeroLambda expr = case oneAbs expr of
  Just first -> case oneAbs first.body of
    Just second ->
      level first.binder /= level second.binder && local (level second.binder) second.body
    Nothing -> false
  Nothing -> false

isNeutral :: Context -> NeutralExpr -> Boolean
isNeutral ctx expr = isZeroLambda expr || case sameModuleVar ctx expr of
  Nothing -> false
  Just name -> case Map.lookup name ctx.originals of
    Nothing -> false
    Just orig -> bounded Budget.inputNodes orig && case signature orig of
      Just sig | sig.args == [ Func [ sig.ret ] sig.ret, sig.ret ] -> isZeroLambda orig
      _ -> false

proveSuccessor :: Context -> Ident -> NeutralExpr -> Maybe CountExpr
proveSuccessor ctx name expr = do
  require (bounded Budget.successorNodes expr && hasProducerType expr)
  outer <- oneAbs expr
  case peel outer.body of
    Branch branches fallback | NEA.length branches == 1 -> do
      let Pair cond base = NEA.head branches
      case peel cond of
        PrimOp (Op2 (OpIntOrd OpEq) a b) -> require
          (local (level outer.binder) a && integer b == Just 0)
        _ -> Nothing
      require (isNeutral ctx base)
      case peel fallback of
        Let _ accLevel recurse rest -> do
          c <- callArgs recurse
          target <- sameModuleVar ctx c.fn
          require (target == name)
          case c.args of
            [ next ] -> case peel next of
              PrimOp (Op2 (OpIntNum OpSubtract) a b) -> require
                (local (level outer.binder) a && integer b == Just 1)
              _ -> Nothing
            _ -> Nothing
          require (matchSuccClosure (level outer.binder) accLevel rest)
          pure CVar
        _ -> Nothing
    _ -> Nothing

-- | Accept both raw `\f x -> f (acc f x)` and `PartialBindings` hoisted
-- | `\f -> let b = acc f in \x -> f (b x)`.
matchSuccClosure :: Level -> Level -> NeutralExpr -> Boolean
matchSuccClosure nLvl accLvl rest = case oneAbs rest of
  Nothing -> false
  Just fn ->
    let
      fLvl = level fn.binder
    in
      case peel fn.body of
        Let _ bLvl boundExpr inner -> case oneAbs inner of
          Just val ->
            let
              xLvl = level val.binder
              distinct = A.length (A.nub [ nLvl, accLvl, fLvl, bLvl, xLvl ]) == 5
            in
              distinct && localCall accLvl [ fLvl ] boundExpr && case callArgs val.body of
                Just outer -> local fLvl outer.fn && case outer.args of
                  [ innerApp ] -> localCall bLvl [ xLvl ] innerApp
                  _ -> false
                Nothing -> false
          Nothing -> false
        _ -> case oneAbs fn.body of
          Just val ->
            let
              xLvl = level val.binder
              distinct = A.length (A.nub [ nLvl, accLvl, fLvl, xLvl ]) == 4
            in
              distinct && case callArgs val.body of
                Just outer -> local fLvl outer.fn && case outer.args of
                  [ innerApp ] -> localCall accLvl [ fLvl, xLvl ] innerApp
                  _ -> false
                Nothing -> false
          Nothing -> false

proveNonRec :: Context -> Map Ident CountExpr -> NeutralExpr -> Maybe CountExpr
proveNonRec ctx known expr = do
  require (bounded Budget.compositionNodes expr && hasProducerType expr)
  outer <- oneAbs expr
  let nLvl = level outer.binder
  if isZeroLambda outer.body then pure (CConst 0)
  else case peel outer.body of
    Let _ lLvl lCall rest -> case peel rest of
      Let _ rLvl rCall inner -> do
        lc <- depCount ctx known nLvl lCall
        rc <- depCount ctx known nLvl rCall
        matchBinCompose nLvl lLvl rLvl lc rc inner
      _ -> do
        lc <- depCount ctx known nLvl lCall
        require (matchSuccClosure nLvl lLvl rest)
        pure (CAdd lc (CConst 1))
    _ -> depCount ctx known nLvl outer.body

depCount :: Context -> Map Ident CountExpr -> Level -> NeutralExpr -> Maybe CountExpr
depCount ctx known nLvl expr = do
  c <- callArgs expr
  target <- sameModuleVar ctx c.fn
  cnt <- Map.lookup target known
  case c.args of
    [ arg ] -> require (local nLvl arg && hasType Int arg)
    _ -> Nothing
  pure cnt

matchBinCompose
  :: Level -> Level -> Level -> CountExpr -> CountExpr -> NeutralExpr -> Maybe CountExpr
matchBinCompose nLvl lLvl rLvl lc rc inner = do
  fn <- oneAbs inner
  val <- oneAbs fn.body
  let
    fLvl = level fn.binder
    xLvl = level val.binder
  require (A.length (A.nub [ nLvl, lLvl, rLvl, fLvl, xLvl ]) == 5)
  require (hasType chain inner && hasType unary fn.body && hasType Int val.body)
  c <- callArgs val.body
  require (local lLvl c.fn)
  case c.args of
    [ a0, a1 ]
      | local xLvl a1 && localCall rLvl [ fLvl ] a0 -> pure (mkMul lc rc)
      | local fLvl a0 && localCall rLvl [ fLvl, xLvl ] a1 -> pure (CAdd lc rc)
    _ -> Nothing

discoverProducers :: Context -> BackendModule -> Map Ident CountExpr
discoverProducers ctx mod = fixpoint 16 bases
  where
  bases = Map.fromFoldable
    ( A.mapMaybe
        ( \g -> case g.recursive, g.bindings of
            true, [ Tuple ident expr ] -> Tuple ident <$> proveSuccessor ctx ident expr
            _, _ -> Nothing
        )
        mod.bindings
    )
  nonRecs = A.concatMap (\g -> if g.recursive then [] else g.bindings) mod.bindings
  fixpoint fuel known
    | fuel <= 0 = known
    | otherwise =
        let
          step acc (Tuple ident expr)
            | Map.member ident acc || Map.size acc >= Budget.workerLimit = acc
            | otherwise = case proveNonRec ctx acc expr of
                Just cnt -> Map.insert ident cnt acc
                Nothing -> acc
          next = foldl step known nonRecs
        in
          if Map.size next == Map.size known then known else fixpoint (fuel - 1) next
