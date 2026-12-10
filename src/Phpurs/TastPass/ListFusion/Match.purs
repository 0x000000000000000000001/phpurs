-- | Pipeline matchers for `Phpurs.TastPass.ListFusion`: classifies local
-- | `LetRec` producers/consumers and recognizes fusible list and sieve chains.
module Phpurs.TastPass.ListFusion.Match
  ( Env
  , classifyLetRec
  , matchSievePipeline
  , tryFuseListPipeline
  ) where

import Prelude

import Data.Array.NonEmpty as NEA
import Data.Map (Map)
import Data.Map as Map
import Data.Maybe (Maybe(..))
import Data.Set (Set)
import Data.Set as Set
import Data.Tuple (Tuple(..))
import Phpurs.TastPass.Common.NeutralExpr
  ( Binder
  , collectFlatApps
  , peel
  , require
  , scalarInput
  , typed
  )
import Phpurs.TastPass.ListFusion.Emit (makeFilteredLoopWorker, makeRangeLoopWorker)
import Phpurs.TastPass.ListFusion.Layout
  ( FoldCombiner(..)
  , ListLayout
  , TopFoldProof
  , isNilExpr
  , matchCombiner
  )
import Phpurs.TastPass.ListFusion.Recognize
  ( DirectFoldProof
  , FilterProof
  , RangeProof
  , proveDirectFold
  , proveFilter
  , proveRange
  )
import PureScript.Backend.Optimizer.CoreFn (ExprType(..), Ident, ModuleName, Qualified(..))
import PureScript.Backend.Optimizer.Semantics (NeutralExpr(..))
import PureScript.Backend.Optimizer.Syntax (BackendSyntax(..), Level)

type Env =
  { modName :: ModuleName
  , layouts :: Array ListLayout
  , topFolds :: Map Ident TopFoldProof
  , topSieves :: Map Ident ListLayout
  , locals :: Set Binder
  , ranges :: Map Level RangeProof
  , filters :: Map Level FilterProof
  , folds :: Map Level DirectFoldProof
  }

classifyLetRec :: Env -> Level -> NeutralExpr -> Env
classifyLetRec env l fnExpr = case proveRange env.layouts l fnExpr of
  Just rp -> env { ranges = Map.insert l rp env.ranges }
  Nothing -> case proveFilter env.layouts Set.empty l fnExpr of
    Just fp -> env { filters = Map.insert l fp env.filters }
    Nothing -> case proveDirectFold env.layouts l fnExpr of
      Just df -> env { folds = Map.insert l df env.folds }
      Nothing -> env

peelLocalLetRecs :: Env -> NeutralExpr -> Tuple Env NeutralExpr
peelLocalLetRecs env expr = case peel expr of
  LetRec l binds body -> case NEA.toArray binds of
    [ Tuple _ fnExpr ] -> peelLocalLetRecs (classifyLetRec env l fnExpr) body
    _ -> Tuple env expr
  _ -> Tuple env expr

matchRangeCall :: Env -> NeutralExpr -> Maybe { proof :: RangeProof, hiExpr :: NeutralExpr }
matchRangeCall env0 expr0 =
  let
    Tuple env expr = peelLocalLetRecs env0 expr0
    Tuple callFn callArgs = collectFlatApps expr
  in
    case peel callFn, callArgs of
      Local _ l, [ a0, a1 ] -> do
        proof <- Map.lookup l env.ranges
        let Tuple hiExpr nilArg = if proof.currFirst then Tuple a0 a1 else Tuple a1 a0
        require (isNilExpr proof.layout nilArg)
        require (scalarInput env.locals proof.loExpr && scalarInput env.locals hiExpr)
        pure { proof, hiExpr }
      _, _ -> Nothing

matchRevFilterCall
  :: Env
  -> NeutralExpr
  -> Maybe { filter :: FilterProof, range :: RangeProof, hiExpr :: NeutralExpr }
matchRevFilterCall env0 expr0 =
  let
    Tuple env expr = peelLocalLetRecs env0 expr0
    Tuple callFn callArgs = collectFlatApps expr
  in
    case peel callFn, callArgs of
      Local _ l, [ listArg, nilArg ] -> do
        fp <- Map.lookup l env.filters
        require (not fp.stable)
        require (isNilExpr fp.layout nilArg)
        { proof: rp, hiExpr } <- matchRangeCall env listArg
        require (rp.layout.cons == fp.layout.cons)
        pure { filter: fp, range: rp, hiExpr }
      _, _ -> Nothing

matchFoldCall
  :: Env
  -> NeutralExpr
  -> Maybe
       { layout :: ListLayout
       , combiner :: FoldCombiner
       , seed :: NeutralExpr
       , listExpr :: NeutralExpr
       }
matchFoldCall env expr =
  let
    Tuple callFn callArgs = collectFlatApps expr
  in
    case peel callFn, callArgs of
      Var (Qualified (Just mn) ident), [ cb, seed, listExpr ] | mn == env.modName -> do
        tf <- Map.lookup ident env.topFolds
        combiner <- matchCombiner cb
        require (scalarInput env.locals seed)
        pure { layout: tf.layout, combiner, seed, listExpr }
      Local _ l, [ listExpr, seed ] -> do
        df <- Map.lookup l env.folds
        require (scalarInput env.locals seed)
        let
          combiner = FoldCombiner
            { accLvl: df.accLvl
            , elemLvl: df.elemLvl
            , stepBody: df.stepBody
            , isPureIntAdd: df.isPureIntAdd
            }
        pure { layout: df.layout, combiner, seed, listExpr }
      _, _ -> Nothing

matchSievePipeline
  :: Env
  -> NeutralExpr
  -> Maybe { loExpr :: NeutralExpr, hiExpr :: NeutralExpr, seed :: NeutralExpr }
matchSievePipeline env0 expr = do
  fc <- matchFoldCall env0 expr
  let FoldCombiner comb = fc.combiner
  require comb.isPureIntAdd
  let Tuple env listExpr = peelLocalLetRecs env0 fc.listExpr
  let Tuple sieveFn sieveArgs = collectFlatApps listExpr
  case peel sieveFn, sieveArgs of
    Var (Qualified (Just mn) sIdent), [ rangeArg ] | mn == env.modName -> do
      sLayout <- Map.lookup sIdent env.topSieves
      require (sLayout.cons == fc.layout.cons)
      { proof: rp, hiExpr } <- matchRangeCall env rangeArg
      require (rp.layout.cons == fc.layout.cons)
      pure { loExpr: rp.loExpr, hiExpr, seed: fc.seed }
    _, _ -> Nothing

tryFuseListPipeline
  :: Env
  -> NeutralExpr
  -> Maybe { worker :: Ident -> NeutralExpr, callExpr :: Ident -> NeutralExpr }
tryFuseListPipeline env expr = do
  fc <- matchFoldCall env expr
  let FoldCombiner comb = fc.combiner
  case matchRevFilterCall env fc.listExpr of
    Just { filter, range, hiExpr } | range.layout.cons == fc.layout.cons ->
      Just
        { worker: \wName -> makeFilteredLoopWorker (Qualified (Just env.modName) wName)
            filter.elemLvl
            filter.predExpr
            comb.accLvl
            comb.elemLvl
            comb.stepBody
        , callExpr: \wName -> typed Int
            ( NeutralExpr
                ( App (NeutralExpr (Var (Qualified (Just env.modName) wName)))
                    (NEA.cons' range.loExpr [ hiExpr, fc.seed ])
                )
            )
        }
    _ -> case matchRangeCall env fc.listExpr of
      Just { proof: range, hiExpr } | range.layout.cons == fc.layout.cons ->
        Just
          { worker: \wName -> makeRangeLoopWorker (Qualified (Just env.modName) wName)
              comb.accLvl
              comb.elemLvl
              comb.stepBody
          , callExpr: \wName -> typed Int
              ( NeutralExpr
                  ( App (NeutralExpr (Var (Qualified (Just env.modName) wName)))
                      (NEA.cons' hiExpr [ range.loExpr, fc.seed ])
                  )
              )
          }
      _ -> Nothing
