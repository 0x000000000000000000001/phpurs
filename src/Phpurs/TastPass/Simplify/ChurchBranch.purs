-- | Multi-consumer fusion for `Let x (Branch ...) body` when `val` is a
-- | Church/Scott branch of lambdas (`\h -> h.<tag> payload`) and every use of
-- | `x` in `body` is a direct unconditional application to a static handler
-- | record (`x { ... }` or `(x { ... }) env`). Bundles 1..3 consumers per arm
-- | so each arm specializes directly to its selected handler with zero closure
-- | or payload allocation and zero duplication of the surrounding `body`.
module Phpurs.TastPass.Simplify.ChurchBranch
  ( tryFuseBranchConsumers
  ) where

import Prelude

import Control.Monad.State (State, runState)
import Data.Array as A
import Data.Array.NonEmpty as NEA
import Data.Foldable (foldl)
import Data.Maybe (Maybe(..))
import Data.Set (Set)
import Data.Set as Set
import Data.Traversable (traverse)
import Data.Tuple (Tuple(..))
import Phpurs.Budget as Budget
import Phpurs.TastPass.Common.NeutralExpr
  ( collectFlatApps
  , extractLetFrames
  , local
  , peel
  , qualified
  )
import Phpurs.TastPass.Common.Scope (freeLevels, hasFreeLevel, maxLevel, renameLevel)
import Phpurs.TastPass.Simplify.Freshen (freshLevel, freshenBindersM)
import PureScript.Backend.Optimizer.CoreFn
  ( ConstructorType(..)
  , Ident(..)
  , Literal(..)
  , ProperName(..)
  )
import PureScript.Backend.Optimizer.Semantics (NeutralExpr(..))
import PureScript.Backend.Optimizer.Syntax
  ( BackendAccessor(..)
  , BackendOperator(..)
  , BackendSyntax(..)
  , Level(..)
  , Pair(..)
  )

type ConsumerHit = { expr :: NeutralExpr, idx :: Int }

data CollectRes
  = CollectOk NeutralExpr (Array ConsumerHit)
  | CollectFail

tryFuseBranchConsumers
  :: Maybe Ident -> Level -> NeutralExpr -> NeutralExpr -> Maybe NeutralExpr
tryFuseBranchConsumers ident lvl val body = case peel val of
  Branch _ _
    | countBranchLeaves Budget.caseOfCaseMaxAlts val <= Budget.caseOfCaseMaxAlts
    , allLeavesAreLambdas val
    , hasFreeLevel lvl body ->
        case collectConsumers lvl Set.empty body [] of
          CollectOk bodyTemplate hits
            | not (A.null hits)
            , A.length hits <= 3
            , not (hasFreeLevel lvl bodyTemplate) ->
                Just (buildFused ident lvl val bodyTemplate (map _.expr hits))
          _ -> Nothing
  _ -> Nothing

countBranchLeaves :: Int -> NeutralExpr -> Int
countBranchLeaves cap = go
  where
  go e = case peel e of
    Branch ps d ->
      let
        sumPs = foldl (\acc (Pair _ b) -> if acc > cap then acc else acc + go b) 0 (NEA.toArray ps)
      in
        if sumPs > cap then sumPs else sumPs + go d
    Let _ _ _ b -> go b
    _ -> 1

allLeavesAreLambdas :: NeutralExpr -> Boolean
allLeavesAreLambdas = go
  where
  go e = case peel e of
    Branch ps d -> NEA.all (\(Pair _ b) -> go b) ps && go d
    Let _ _ _ b -> go b
    Abs _ _ -> true
    UncurriedAbs _ _ -> true
    Fail _ -> true
    _ -> false

-- | Match a self-contained handler consumer `Let* ... (App (Local lvl) [LitRecord ...])`
-- | or `Let* ... (App (App (Local lvl) [LitRecord ...]) extraArgs)` whose free
-- | variables (other than `lvl`) are disjoint from `boundInBody`.
isHandlerConsumer :: Level -> Set Level -> NeutralExpr -> Boolean
isHandlerConsumer target boundInBody expr =
  let
    Tuple frames inner = extractLetFrames expr
    frameLvls = Set.fromFoldable (map _.level frames)
    innerFvs = Set.delete target (freeLevels expr)
  in
    Set.isEmpty (Set.intersection innerFvs boundInBody)
      && A.all (\f -> not (hasFreeLevel target f.value)) frames
      && matchInner inner frameLvls
  where
  matchInner inner _ =
    let
      Tuple head args = collectFlatApps inner
    in
      local target head
        && case A.uncons args of
          Just { head: firstArg, tail: restArgs } ->
            case peel firstArg of
              Lit (LitRecord props)
                | not (A.null props)
                , not (hasFreeLevel target firstArg)
                , A.all (not <<< hasFreeLevel target) restArgs -> true
              _ -> false
          Nothing -> false

-- | Walk unconditional expression/spine positions of `body`, collecting all
-- | handler consumer sites of `target` and replacing site `i` with a placeholder
-- | `Local Nothing (Level (-(i + 1)))`. Fails if `target` escapes or appears
-- | inside a branch arm, lambda, `LetRec`, or `EffectDefer`.
collectConsumers
  :: Level -> Set Level -> NeutralExpr -> Array ConsumerHit -> CollectRes
collectConsumers target boundInBody expr hits
  | not (hasFreeLevel target expr) = CollectOk expr hits
  | isHandlerConsumer target boundInBody expr =
      let
        idx = A.length hits
        placeholder = NeutralExpr (Local Nothing (Level (-(idx + 1))))
      in
        CollectOk placeholder (A.snoc hits { expr, idx })
  | otherwise = case expr of
      NeutralExpr (Typed ty inner) -> mapRes (NeutralExpr <<< Typed ty)
        (collectConsumers target boundInBody inner hits)
      NeutralExpr (TypeApp inner ty) -> mapRes (\e' -> NeutralExpr (TypeApp e' ty))
        (collectConsumers target boundInBody inner hits)
      NeutralExpr (Let mbId l v b) -> case collectConsumers target boundInBody v hits of
        CollectFail -> CollectFail
        CollectOk v' hits1 ->
          if l == target then CollectOk (NeutralExpr (Let mbId l v' b)) hits1
          else mapRes (\b' -> NeutralExpr (Let mbId l v' b'))
            (collectConsumers target (Set.insert l boundInBody) b hits1)
      NeutralExpr (App fn args) -> case collectConsumers target boundInBody fn hits of
        CollectFail -> CollectFail
        CollectOk fn' hits1 -> case collectArr target boundInBody (NEA.toArray args) hits1 of
          CollectArrFail -> CollectFail
          CollectArrOk args' hits2 -> case NEA.fromArray args' of
            Just ne -> CollectOk (NeutralExpr (App fn' ne)) hits2
            Nothing -> CollectFail
      NeutralExpr (UncurriedApp fn args) -> case collectConsumers target boundInBody fn hits of
        CollectFail -> CollectFail
        CollectOk fn' hits1 -> case collectArr target boundInBody args hits1 of
          CollectArrFail -> CollectFail
          CollectArrOk args' hits2 -> CollectOk (NeutralExpr (UncurriedApp fn' args')) hits2
      NeutralExpr (PrimOp op) -> case op of
        Op1 tag a ->
          mapRes (\a' -> NeutralExpr (PrimOp (Op1 tag a')))
            (collectConsumers target boundInBody a hits)
        Op2 tag a b ->
          case collectConsumers target boundInBody a hits of
            CollectFail -> CollectFail
            CollectOk a' hits1 ->
              mapRes (\b' -> NeutralExpr (PrimOp (Op2 tag a' b')))
                (collectConsumers target boundInBody b hits1)
      NeutralExpr (Accessor t acc) ->
        mapRes (\t' -> NeutralExpr (Accessor t' acc))
          (collectConsumers target boundInBody t hits)
      NeutralExpr (CtorSaturated q ct ty tag fields) ->
        case collectArr target boundInBody (map (\(Tuple _ v) -> v) fields) hits of
          CollectArrFail -> CollectFail
          CollectArrOk vs' hits1 ->
            let
              fields' = A.zipWith (\(Tuple k _) v -> Tuple k v) fields vs'
            in
              CollectOk (NeutralExpr (CtorSaturated q ct ty tag fields')) hits1
      _ -> CollectFail

collectArr
  :: Level
  -> Set Level
  -> Array NeutralExpr
  -> Array ConsumerHit
  -> CollectArrRes
collectArr target boundInBody = go []
  where
  go acc arr hits = case A.uncons arr of
    Nothing -> CollectArrOk acc hits
    Just { head, tail } -> case collectConsumers target boundInBody head hits of
      CollectFail -> CollectArrFail
      CollectOk h' hits1 -> go (A.snoc acc h') tail hits1

data CollectArrRes
  = CollectArrOk (Array NeutralExpr) (Array ConsumerHit)
  | CollectArrFail

mapRes :: (NeutralExpr -> NeutralExpr) -> CollectRes -> CollectRes
mapRes f = case _ of
  CollectOk e hs -> CollectOk (f e) hs
  CollectFail -> CollectFail

buildFused
  :: Maybe Ident
  -> Level
  -> NeutralExpr
  -> NeutralExpr
  -> Array NeutralExpr
  -> NeutralExpr
buildFused ident lvl val bodyTemplate consumers =
  let
    startLvl =
      max (maxLevel val)
        (max (maxLevel bodyTemplate) (foldl (\m c -> max m (maxLevel c)) 0 consumers)) + 1
    fusedLvl = Level startLvl
    Tuple fusedBranch _ = runState (rewriteBranchLeaves ident lvl consumers val) (startLvl + 1)
    fusedRef = NeutralExpr (Local Nothing fusedLvl)
    replacements = case A.length consumers of
      1 -> [ fusedRef ]
      2 -> [ projTuple fusedRef 0, projTuple fusedRef 1 ]
      _ ->
        [ projTuple fusedRef 0
        , projTuple (projTuple fusedRef 1) 0
        , projTuple (projTuple fusedRef 1) 1
        ]
    body' = substitutePlaceholders replacements bodyTemplate
  in
    NeutralExpr (Let Nothing fusedLvl fusedBranch body')

rewriteBranchLeaves
  :: Maybe Ident -> Level -> Array NeutralExpr -> NeutralExpr -> State Int NeutralExpr
rewriteBranchLeaves ident lvl consumers = go
  where
  go e = case peel e of
    Branch ps d -> do
      ps' <- traverse (\(Pair c b) -> Pair c <$> go b) ps
      d' <- go d
      pure (NeutralExpr (Branch ps' d'))
    Let id2 l2 v2 b2 -> do
      b2' <- go b2
      pure (NeutralExpr (Let id2 l2 v2 b2'))
    Fail _ -> pure e
    _ -> do
      lvl' <- freshLevel
      evals <- traverse (\c -> freshenBindersM (renameLevel lvl lvl' c)) consumers
      let packed = packConsumers evals
      pure (NeutralExpr (Let ident lvl' e packed))

packConsumers :: Array NeutralExpr -> NeutralExpr
packConsumers = case _ of
  [ a ] -> a
  [ a, b ] -> mkTuple a b
  [ a, b, c ] -> mkTuple a (mkTuple b c)
  arr -> case A.head arr of
    Just a -> a
    Nothing -> NeutralExpr PrimUndefined

mkTuple :: NeutralExpr -> NeutralExpr -> NeutralExpr
mkTuple a b = NeutralExpr
  ( CtorSaturated (qualified "Data.Tuple" "Tuple") ProductType (ProperName "Tuple") (Ident "Tuple")
      [ Tuple "value0" a, Tuple "value1" b ]
  )

projTuple :: NeutralExpr -> Int -> NeutralExpr
projTuple target idx = NeutralExpr
  ( Accessor target
      ( GetCtorField (qualified "Data.Tuple" "Tuple") ProductType (ProperName "Tuple")
          (Ident "Tuple")
          ("value" <> show idx)
          idx
      )
  )

substitutePlaceholders :: Array NeutralExpr -> NeutralExpr -> NeutralExpr
substitutePlaceholders reps = go
  where
  go expr@(NeutralExpr syntax) = case syntax of
    Local _ (Level k) | k < 0 -> case A.index reps (-(k + 1)) of
      Just rep -> rep
      Nothing -> expr
    other -> NeutralExpr (map go other)
