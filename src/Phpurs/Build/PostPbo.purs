-- | Whole-program Post-PBO `Purlog.Demand` solving and incremental wake-up
-- | helpers shared between the JS and native 3-stage Release pipelines.
module Phpurs.Build.PostPbo
  ( PostPboSolveInput
  , PostPboSolveResult
  , cachedStateOf
  , extractFreshDeclRefs
  , findWokenModules
  , solvePostPboAndWoken
  ) where

import Prelude

import Data.Array as Array
import Data.Map (Map)
import Data.Map as Map
import Data.Maybe (Maybe(..), fromMaybe)
import Data.Set (Set)
import Data.Set as Set
import Data.Tuple (Tuple(..))
import Effect (Effect)
import Phpurs.Analysis.PurlogDemand
  ( CachedPostPboState
  , computePhpPostPboDemand
  , extractPhpPostPboDeclRefs
  , findWokenCachedModules
  )
import Phpurs.Build.Parallel as Parallel
import PureScript.Backend.Optimizer.Convert (BackendModule)
import PureScript.Backend.Optimizer.CoreFn (ModuleName)
import Purlog.Demand (DeclRef, DemandResult, ModuleFacts)

type PostPboSolveInput =
  { mbMain :: Maybe String
  , orderedNames :: Array String
  , baseFacts :: Map String ModuleFacts
  , foreignSources :: Map ModuleName String
  , freshRefs :: Map String (Map String (Array DeclRef))
  , restoredRefs :: Map String (Map String (Array DeclRef))
  , restoredStates :: Map String CachedPostPboState
  }

type PostPboSolveResult =
  { demand :: DemandResult
  , wokenNames :: Array String
  }

-- | Project the cached post-PBO state fields from a `ModuleState` or `CachedMeta`.
cachedStateOf
  :: forall r
   . { postPboWhole :: Boolean
     , postPboLiveDecls :: Set String
     , postPboExtDecls :: Set String
     | r
     }
  -> CachedPostPboState
cachedStateOf rec =
  { postPboWhole: rec.postPboWhole
  , postPboLiveDecls: rec.postPboLiveDecls
  , postPboExtDecls: rec.postPboExtDecls
  }

-- | Extract exact unpruned post-PBO declaration references in parallel.
extractFreshDeclRefs
  :: Int
  -> Array (Tuple String BackendModule)
  -> Effect (Map String (Map String (Array DeclRef)))
extractFreshDeclRefs jobs items = do
  pairs <-
    if Array.length items <= 1 then
      pure (map (\(Tuple name bm) -> Tuple name (extractPhpPostPboDeclRefs bm)) items)
    else
      Parallel.parMapEffect (min (max 1 jobs) (Array.length items))
        (\(Tuple name bm) -> pure (Tuple name (extractPhpPostPboDeclRefs bm)))
        items
  pure (Map.fromFoldable pairs)

-- | Detect cached modules whose post-PBO demand grew via shared
-- | `PPD.findWokenCachedModules`. When at least one module wakes up and may
-- | drop previously emitted bindings, also wake any restored non-whole module
-- | whose live or external set shrank so eager PHP CAF initializers never
-- | reference a dropped binding and cached output stays identical to `--no-cache`.
findWokenModules :: DemandResult -> Map String CachedPostPboState -> Array String
findWokenModules demand restoredStates =
  let
    grown = findWokenCachedModules demand restoredStates
  in
    if Array.null grown then []
    else
      let
        grownSet = Set.fromFoldable grown
        shrunk = Array.mapMaybe
          ( \(Tuple name st) ->
              if Set.member name grownSet || st.postPboWhole then Nothing
              else
                let
                  needLive = fromMaybe Set.empty (Map.lookup name demand.reachableDeclsByMod)
                  needExt = fromMaybe Set.empty (Map.lookup name demand.extDemandedByMod)
                in
                  if needLive == st.postPboLiveDecls && needExt == st.postPboExtDecls then Nothing
                  else Just name
          )
          (Map.toUnfoldable restoredStates :: Array _)
      in
        grown <> shrunk

-- | Solve whole-program post-PBO demand over fresh and restored unpruned
-- | declaration graphs and report any cached modules that must wake up.
solvePostPboAndWoken :: PostPboSolveInput -> PostPboSolveResult
solvePostPboAndWoken input =
  let
    allRefs = Map.union input.freshRefs input.restoredRefs
    demand = computePhpPostPboDemand input.mbMain input.orderedNames input.baseFacts
      input.foreignSources
      allRefs
    wokenNames = findWokenModules demand input.restoredStates
  in
    { demand, wokenNames }
