-- | Self-recursive static-parameter worker-wrapper specialization.
-- |
-- | When a self-recursive top-level binding passes one or more parameters
-- | unchanged on every recursive call (e.g. typeclass dictionaries or static
-- | callbacks) and a call site supplies static arguments (module-local static
-- | record dicts, closed record literals, or closed lambdas), generates a
-- | private specialized worker with those invariant parameters eliminated.
module Phpurs.TastPass.StaticSpec.RecSpec
  ( specializeModule
  ) where

import Prelude

import Control.Monad.State (State, evalState, get, modify_, runState)
import Data.Array as A
import Data.Array.NonEmpty as NEA
import Data.Foldable (all, any, foldl, foldr)
import Data.Map (Map)
import Data.Map as Map
import Data.Maybe (Maybe(..))
import Data.Newtype (unwrap)
import Data.Set (Set)
import Data.Set as Set
import Data.Traversable (traverse)
import Data.Tuple (Tuple(..))
import Phpurs.Budget as Budget
import Phpurs.TastPass.Common.Names (freshPrefixFor)
import Phpurs.TastPass.Common.NeutralExpr (Binder, bounded, collectFlatApps, local, peel)
import Phpurs.TastPass.Common.Scope (freeLevels, maxLevel, replaceLevelWithExpr)
import Phpurs.TastPass.Protocol (Result)
import Phpurs.TastPass.Simplify.Scope (freshenBindersM)
import Phpurs.TastPass.StaticSpec.Support
  ( ParamStage(..)
  , StagedFn
  , StaticDicts
  , hasEffects
  , hasLetRec
  , isStaticDictRef
  , peelStagedFn
  )
import PureScript.Backend.Optimizer.Convert (BackendBindingGroup, BackendModule)
import PureScript.Backend.Optimizer.CoreFn (Ident(..), Literal(..), ModuleName, Qualified(..))
import PureScript.Backend.Optimizer.Semantics (NeutralExpr(..))
import PureScript.Backend.Optimizer.Syntax (BackendSyntax(..))

type RecCandidate =
  { ident :: Ident
  , fn :: StagedFn
  , invariantIndices :: Array Int
  }

type SpecState =
  { workers :: Array (BackendBindingGroup Ident NeutralExpr)
  , privateNames :: Set Ident
  , count :: Int
  , cache :: Map String Ident
  , changed :: Boolean
  }

specializeModule
  :: StaticDicts
  -> BackendModule
  -> { result :: Result, changed :: Boolean }
specializeModule dicts mod =
  let
    recCands = collectRecCandidates mod
  in
    if Map.isEmpty recCands then
      { result: { module_: mod, privateNames: Set.empty }, changed: false }
    else
      let
        prefix = freshPrefixFor "__phpurs_spec_" mod
        st0 =
          { workers: []
          , privateNames: Set.empty
          , count: 0
          , cache: Map.empty
          , changed: false
          }
        Tuple rewritten st1 = runState
          (traverse (rewriteGroup mod.name prefix dicts recCands) mod.bindings)
          st0
      in
        { result:
            { module_: mod { bindings = rewritten <> st1.workers }
            , privateNames: st1.privateNames
            }
        , changed: st1.changed
        }

collectRecCandidates :: BackendModule -> Map Ident RecCandidate
collectRecCandidates mod = foldl addGroup Map.empty mod.bindings
  where
  addGroup acc g
    | not g.recursive = acc
    | [ Tuple ident expr ] <- g.bindings = case analyzeRec mod.name ident expr of
        Just cand -> Map.insert ident cand acc
        Nothing -> acc
    | otherwise = acc

analyzeRec :: ModuleName -> Ident -> NeutralExpr -> Maybe RecCandidate
analyzeRec modName ident expr =
  if not (bounded Budget.inlineBody expr) || hasEffects expr || hasLetRec expr then Nothing
  else
    let
      fn = peelStagedFn expr
      k = A.length fn.params
    in
      if k < 2 || k > Budget.letRecLiftMaxParams then Nothing
      else if any (stageMentionsVar modName ident) fn.stages then Nothing
      else case collectSelfCalls modName ident k fn.body of
        Nothing -> Nothing
        Just calls
          | A.null calls -> Nothing
          | otherwise ->
              let
                inv = A.mapMaybe identity $
                  A.mapWithIndex (checkInvariant calls) fn.params
              in
                if A.null inv then Nothing
                else Just { ident, fn, invariantIndices: inv }
  where
  checkInvariant calls idx (Tuple _ lvl) =
    if all (\callArgs -> maybeFalse (local lvl) (A.index callArgs idx)) calls then Just idx
    else Nothing

  maybeFalse p = case _ of
    Just x -> p x
    Nothing -> false

stageMentionsVar :: ModuleName -> Ident -> ParamStage -> Boolean
stageMentionsVar modName ident = case _ of
  StageAbs _ -> false
  StageLet _ val -> mentionsVar modName ident val

mentionsVar :: ModuleName -> Ident -> NeutralExpr -> Boolean
mentionsVar modName ident (NeutralExpr syntax) = case syntax of
  Var (Qualified (Just m) i) -> m == modName && i == ident
  other -> any (mentionsVar modName ident) other

-- | Collect argument arrays of every self-call to `ident`, returning `Nothing`
-- | if `ident` appears unsaturated (< `arity` args) or unapplied.
collectSelfCalls :: ModuleName -> Ident -> Int -> NeutralExpr -> Maybe (Array (Array NeutralExpr))
collectSelfCalls modName ident arity = go
  where
  go expr@(NeutralExpr syntax) = case syntax of
    Var (Qualified (Just m) i) | m == modName && i == ident -> Nothing
    App _ _ ->
      let
        Tuple head args = collectFlatApps expr
      in
        case peel head of
          Var (Qualified (Just m) i) | m == modName && i == ident ->
            if A.length args < arity then Nothing
            else do
              nested <- A.concat <$> traverse go args
              Just (A.cons args nested)
          _ -> do
            hCalls <- go head
            aCalls <- A.concat <$> traverse go args
            Just (hCalls <> aCalls)
    other -> A.concat <$> traverse go (A.fromFoldable other)

rewriteGroup
  :: ModuleName
  -> String
  -> StaticDicts
  -> Map Ident RecCandidate
  -> BackendBindingGroup Ident NeutralExpr
  -> State SpecState (BackendBindingGroup Ident NeutralExpr)
rewriteGroup modName prefix dicts recCands g = do
  let ownNames = Set.fromFoldable (map (\(Tuple i _) -> i) g.bindings)
  bs <- traverse (rewriteBinding modName prefix dicts recCands ownNames) g.bindings
  pure (g { bindings = bs })

rewriteBinding
  :: ModuleName
  -> String
  -> StaticDicts
  -> Map Ident RecCandidate
  -> Set Ident
  -> Tuple Ident NeutralExpr
  -> State SpecState (Tuple Ident NeutralExpr)
rewriteBinding modName prefix dicts recCands ownNames (Tuple ident expr) =
  if not (bounded Budget.scanNodes expr) then pure (Tuple ident expr)
  else Tuple ident <$> go expr
  where
  go e@(NeutralExpr syntax) = case syntax of
    App _ _ -> rewriteApp e
    other -> NeutralExpr <$> traverse go other

  rewriteApp e = do
    let Tuple head rawArgs = collectFlatApps e
    head' <- go head
    args' <- traverse go rawArgs
    case peel head' of
      Var (Qualified (Just m) fIdent)
        | m == modName
        , not (Set.member fIdent ownNames)
        , Just cand <- Map.lookup fIdent recCands
        , A.length args' >= A.length cand.fn.params ->
            trySpecializeCall modName prefix dicts cand args' head'
      _ -> pure (rebuildApp head' args')

  rebuildApp head' args' = case NEA.fromArray args' of
    Just ne -> NeutralExpr (App head' ne)
    Nothing -> head'

trySpecializeCall
  :: ModuleName
  -> String
  -> StaticDicts
  -> RecCandidate
  -> Array NeutralExpr
  -> NeutralExpr
  -> State SpecState NeutralExpr
trySpecializeCall modName prefix dicts cand args origHead =
  let
    k = A.length cand.fn.params
    specPairs = A.mapMaybe
      ( \idx -> case A.index args idx of
          Just arg | isRecSpecArg modName dicts arg -> Just (Tuple idx arg)
          _ -> Nothing
      )
      cand.invariantIndices
    specMap = Map.fromFoldable specPairs
    keptIndices = A.filter (\i -> not (Map.member i specMap)) (A.range 0 (k - 1))
  in
    if A.null specPairs || A.null keptIndices then pure (rebuild origHead args)
    else do
      st <- get
      let mbKey = cacheKey modName cand.ident specPairs
      case mbKey >>= (\key -> Map.lookup key st.cache) of
        Just existingWorker -> do
          modify_ \s -> s { changed = true }
          pure (callWorker modName existingWorker keptIndices k args)
        Nothing ->
          if st.count >= Budget.workerLimit then pure (rebuild origHead args)
          else do
            let workerIdent = Ident (prefix <> unwrap cand.ident <> "_" <> show st.count)
            let workerExpr = buildWorker modName cand.ident workerIdent cand.fn specMap keptIndices
            let workerGroup = { recursive: true, bindings: [ Tuple workerIdent workerExpr ] }
            modify_ \s -> s
              { workers = A.snoc s.workers workerGroup
              , privateNames = Set.insert workerIdent s.privateNames
              , count = s.count + 1
              , cache = case mbKey of
                  Just key -> Map.insert key workerIdent s.cache
                  Nothing -> s.cache
              , changed = true
              }
            pure (callWorker modName workerIdent keptIndices k args)
  where
  rebuild h as = case NEA.fromArray as of
    Just ne -> NeutralExpr (App h ne)
    Nothing -> h

callWorker :: ModuleName -> Ident -> Array Int -> Int -> Array NeutralExpr -> NeutralExpr
callWorker modName workerIdent keptIndices arity allArgs =
  let
    keptArgs = A.mapMaybe (A.index allArgs) keptIndices
    extraArgs = A.drop arity allArgs
    callArgs = keptArgs <> extraArgs
    head = NeutralExpr (Var (Qualified (Just modName) workerIdent))
  in
    case NEA.fromArray callArgs of
      Just ne -> NeutralExpr (App head ne)
      Nothing -> head

cacheKey :: ModuleName -> Ident -> Array (Tuple Int NeutralExpr) -> Maybe String
cacheKey modName fIdent pairs =
  let
    part (Tuple idx arg) = case peel arg of
      Var (Qualified (Just m) d) | m == modName -> Just (show idx <> ":" <> unwrap d)
      _ -> Nothing
  in
    map (\ps -> unwrap fIdent <> "|" <> A.intercalate "," ps) (traverse part pairs)

isRecSpecArg :: ModuleName -> StaticDicts -> NeutralExpr -> Boolean
isRecSpecArg modName dicts expr =
  isStaticDictRef modName dicts expr
    ||
      ( Set.isEmpty (freeLevels expr)
          && bounded Budget.inputNodes expr
          && not (hasEffects expr)
          && not (hasLetRec expr)
          && case peel expr of
            Lit (LitRecord _) -> true
            Abs _ _ -> true
            UncurriedAbs _ _ -> true
            _ -> false
      )

buildWorker
  :: ModuleName
  -> Ident
  -> Ident
  -> StagedFn
  -> Map Int NeutralExpr
  -> Array Int
  -> NeutralExpr
buildWorker modName origIdent workerIdent fn specMap keptIndices =
  let
    arity = A.length fn.params
    rewrittenBody = rewriteSelfCalls modName origIdent workerIdent keptIndices arity fn.body
    stageLets = A.mapMaybe extractStageLet fn.stages
    withStageLets = foldr
      (\(Tuple (Tuple mbId l) v) acc -> NeutralExpr (Let mbId l v acc))
      rewrittenBody
      stageLets
    nextLvl0 = maxLevel withStageLets + 1
    Tuple subbedBody _ = runState (applyStaticArgs fn.params specMap withStageLets) nextLvl0
    keptParams = A.mapMaybe (A.index fn.params) keptIndices
    wrapped = case NEA.fromArray keptParams of
      Just ne -> NeutralExpr (Abs ne subbedBody)
      Nothing -> subbedBody
  in
    evalState (freshenBindersM wrapped) 0
  where
  extractStageLet = case _ of
    StageLet b v -> Just (Tuple b v)
    StageAbs _ -> Nothing

applyStaticArgs
  :: Array Binder -> Map Int NeutralExpr -> NeutralExpr -> State Int NeutralExpr
applyStaticArgs params specMap body0 = foldl step (pure body0) (A.mapWithIndex Tuple params)
  where
  step accM (Tuple idx (Tuple mbId lvl)) = do
    cur <- accM
    case Map.lookup idx specMap of
      Nothing -> pure cur
      Just arg -> case peel arg of
        Var _ -> pure (replaceLevelWithExpr lvl arg cur)
        _ -> do
          freshArg <- freshenBindersM arg
          pure (NeutralExpr (Let mbId lvl freshArg cur))

rewriteSelfCalls
  :: ModuleName -> Ident -> Ident -> Array Int -> Int -> NeutralExpr -> NeutralExpr
rewriteSelfCalls modName origIdent workerIdent keptIndices arity = go
  where
  go expr@(NeutralExpr syntax) = case syntax of
    App _ _ ->
      let
        Tuple head rawArgs = collectFlatApps expr
        head' = go head
        args' = map go rawArgs
      in
        case peel head' of
          Var (Qualified (Just m) i)
            | m == modName && i == origIdent && A.length args' >= arity ->
                callWorker modName workerIdent keptIndices arity args'
          _ -> case NEA.fromArray args' of
            Just ne -> NeutralExpr (App head' ne)
            Nothing -> head'
    other -> NeutralExpr (map go other)
