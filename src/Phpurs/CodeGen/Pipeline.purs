-- | Ordered typed-AST pass table, single-source TAST pipeline runner and
-- | per-module pass statistics.
module Phpurs.CodeGen.Pipeline
  ( Pass
  , PassStats
  , TastPipelineResult
  , aggregate
  , passes
  , run
  , runTastPipeline
  ) where

import Prelude

import Data.Array as Array
import Data.Foldable (foldl)
import Data.Map (Map)
import Data.Map as Map
import Data.Set (Set)
import Data.Set as Set
import Phpurs.Foreign.NativeCallbacks (Callbacks)
import Phpurs.Foreign.Traversals (Traversals)
import Phpurs.PhpAst (PhpDecl)
import Phpurs.TastPass.ArrayCallbacks as ArrayCallbacks
import Phpurs.TastPass.CallbackSpecialization as CallbackSpecialization
import Phpurs.TastPass.CountedEndoFusion as CountedEndoFusion
import Phpurs.TastPass.EnumRegions as EnumRegions
import Phpurs.TastPass.GenericDeforest as GenericDeforest
import Phpurs.TastPass.LetRecLift as LetRecLift
import Phpurs.TastPass.ListFusion as ListFusion
import Phpurs.TastPass.PartialBindings as PartialBindings
import Phpurs.TastPass.Simplify as Simplify
import Phpurs.TastPass.StateFusion as StateFusion
import Phpurs.TastPass.StaticSpec as StaticSpec
import Phpurs.TastPass.ThunkFusion as ThunkFusion
import PureScript.Backend.Optimizer.Convert (BackendModule)
import PureScript.Backend.Optimizer.CoreFn (Ident)

foreign import refEq :: forall a. a -> a -> Boolean

-- | `run` is pure; the descriptor records the contract checked by the pass.
type Pass =
  { name :: String
  , precondition :: String
  , budget :: String
  , fallback :: String
  , run :: BackendModule -> BackendModule
  }

type PassResult = { name :: String, changed :: Boolean }

type PassStats =
  { proved :: Int
  , refusedBudget :: Int
  , refusedProof :: Int
  , unchanged :: Int
  }

type TastPipelineResult =
  { mod :: BackendModule
  , privateNames :: Set Ident
  , checkedNames :: Set Ident
  , regionPrivateNames :: Set Ident
  , privateConstructors :: Set String
  , nullableConstructors :: Map String Boolean
  , arrayLayouts :: Set String
  , arrayWorkers :: Array PhpDecl
  , arrayArities :: Map String Int
  , passStats :: PassStats
  }

type TastAcc =
  { mod :: BackendModule
  , privateNames :: Set Ident
  , checkedNames :: Set Ident
  , regionPrivateNames :: Set Ident
  , privateConstructors :: Set String
  , nullableConstructors :: Map String Boolean
  , arrayLayouts :: Set String
  , arrayWorkers :: Array PhpDecl
  , arrayArities :: Map String Int
  }

type TrackedPass =
  { name :: String
  , precondition :: String
  , budget :: String
  , fallback :: String
  , apply :: TastAcc -> TastAcc
  }

emptyTastAcc :: BackendModule -> TastAcc
emptyTastAcc mod =
  { mod
  , privateNames: Set.empty
  , checkedNames: Set.empty
  , regionPrivateNames: Set.empty
  , privateConstructors: Set.empty
  , nullableConstructors: Map.empty
  , arrayLayouts: Set.empty
  , arrayWorkers: []
  , arrayArities: Map.empty
  }

mkPass :: String -> String -> String -> (TastAcc -> TastAcc) -> TrackedPass
mkPass name precondition budget apply =
  { name, precondition, budget, fallback: "unchanged", apply }

-- | Single source of truth for the eight protocol typed-AST passes in
-- | evaluation order. Later PHP passes consume the private layouts and names
-- | accumulated here.
trackedPasses :: Callbacks -> Traversals -> Array TrackedPass
trackedPasses callbacks traversals =
  [ mkPass "PartialBindings" "smallModule" "moduleBindings, groupBindings, scanNodes"
      \acc -> addPrivate acc (PartialBindings.optimize acc.mod)
  , mkPass "CountedEndoFusion" "smallModule" "stateFuel, workerLimit"
      \acc -> addCheckedPrivate acc (CountedEndoFusion.optimize acc.mod)
  , mkPass "ThunkFusion" "smallModule" "moduleBindings, groupBindings, scanNodes"
      \acc -> addPrivate acc (ThunkFusion.optimize acc.mod)
  , mkPass "StateFusion" "smallModule" "stateFuel, workerLimit"
      \acc -> addCheckedPrivate acc (StateFusion.optimize acc.mod)
  , mkPass "ListFusion" "smallModule, dataDecls" "stateFuel, workerLimit" applyListFusion
  , mkPass "CallbackSpecialization" "callbacks" "moduleBindings, groupBindings"
      (applyCallbackSpec callbacks)
  , mkPass "ArrayCallbacks" "traversals" "moduleBindings, groupBindings"
      (applyArrayCallbacks traversals callbacks)
  , mkPass "EnumRegions" "smallModule, dataDecls" "regionNodes, workerLimit" applyEnumRegions
  ]

addPrivate
  :: forall r. TastAcc -> { module_ :: BackendModule, privateNames :: Set Ident | r } -> TastAcc
addPrivate acc res =
  acc { mod = res.module_, privateNames = Set.union acc.privateNames res.privateNames }

addCheckedPrivate
  :: forall r
   . TastAcc
  -> { module_ :: BackendModule, privateNames :: Set Ident, checkedDepths :: Set Ident | r }
  -> TastAcc
addCheckedPrivate acc res = acc
  { mod = res.module_
  , privateNames = Set.union acc.privateNames res.privateNames
  , checkedNames = Set.union acc.checkedNames res.checkedDepths
  }

applyListFusion :: TastAcc -> TastAcc
applyListFusion acc =
  let
    res = ListFusion.optimize acc.mod
  in
    acc
      { mod = res.module_
      , privateNames = Set.union acc.privateNames res.privateNames
      , arrayWorkers = acc.arrayWorkers <> res.phpWorkers
      , arrayArities = Map.union res.phpArities acc.arrayArities
      }

applyCallbackSpec :: Callbacks -> TastAcc -> TastAcc
applyCallbackSpec callbacks acc =
  let
    res = CallbackSpecialization.optimize callbacks acc.mod
  in
    acc
      { mod = res.module_
      , privateNames = Set.union acc.privateNames res.privateNames
      , checkedNames = Set.union acc.checkedNames res.privateNames
      }

applyArrayCallbacks :: Traversals -> Callbacks -> TastAcc -> TastAcc
applyArrayCallbacks traversals callbacks acc =
  let
    res = ArrayCallbacks.optimize traversals callbacks acc.mod
  in
    acc
      { mod = res.module_
      , arrayWorkers = res.workers <> acc.arrayWorkers
      , arrayArities = Map.union res.arities acc.arrayArities
      }

applyEnumRegions :: TastAcc -> TastAcc
applyEnumRegions acc =
  let
    res = EnumRegions.optimize acc.mod
  in
    acc
      { mod = res.module_
      , privateNames = Set.union acc.privateNames res.privateNames
      , regionPrivateNames = res.privateNames
      , privateConstructors = res.privateConstructors
      , nullableConstructors = res.nullableConstructors
      , arrayLayouts = res.arrayLayouts
      }

-- | The eight typed-AST passes projected to pure module-to-module runners.
passes :: Callbacks -> Traversals -> Array Pass
passes callbacks traversals = map project (trackedPasses callbacks traversals)
  where
  project p =
    { name: p.name
    , precondition: p.precondition
    , budget: p.budget
    , fallback: p.fallback
    , run: \mod -> (p.apply (emptyTastAcc mod)).mod
    }

run
  :: Array Pass
  -> BackendModule
  -> { module_ :: BackendModule, results :: Array PassResult }
run ordered mod = foldl step { module_: mod, results: [] } ordered
  where
  step acc pass =
    let
      next = pass.run acc.module_
    in
      { module_: next
      , results: Array.snoc acc.results { name: pass.name, changed: not (refEq next acc.module_) }
      }

-- | Run the eight tracked protocol passes followed by generic deforestation,
-- | simplification, static specialization (up to two rounds with interleaved
-- | simplification), and local `LetRec` lifting (with a final simplify pass
-- | whenever lifting creates new private workers).
runTastPipeline :: Callbacks -> Traversals -> BackendModule -> TastPipelineResult
runTastPipeline callbacks traversals input =
  let
    tracked = foldl step { acc: emptyTastAcc input, results: [] }
      (trackedPasses callbacks traversals)
    deforested = GenericDeforest.optimize tracked.acc.mod
    simplified0 = Simplify.optimize deforested
    spec1 = StaticSpec.optimize simplified0
    simplified1 =
      if Set.isEmpty spec1.privateNames && not spec1.changed then simplified0
      else Simplify.optimize spec1.module_
    spec2 =
      if Set.isEmpty spec1.privateNames && not spec1.changed then
        { module_: simplified1, privateNames: Set.empty, changed: false }
      else StaticSpec.optimize simplified1
    simplified =
      if Set.isEmpty spec2.privateNames && not spec2.changed then simplified1
      else Simplify.optimize spec2.module_
    lifted = LetRecLift.optimize simplified
    mod =
      if Set.isEmpty lifted.privateNames then lifted.module_
      else Simplify.optimize lifted.module_
  in
    { mod
    , privateNames: Set.unions
        [ tracked.acc.privateNames, spec1.privateNames, spec2.privateNames, lifted.privateNames ]
    , checkedNames: tracked.acc.checkedNames
    , regionPrivateNames: tracked.acc.regionPrivateNames
    , privateConstructors: tracked.acc.privateConstructors
    , nullableConstructors: tracked.acc.nullableConstructors
    , arrayLayouts: tracked.acc.arrayLayouts
    , arrayWorkers: tracked.acc.arrayWorkers
    , arrayArities: tracked.acc.arrayArities
    , passStats: aggregate tracked.results
    }
  where
  step state pass =
    let
      next = pass.apply state.acc
    in
      { acc: next
      , results: Array.snoc state.results
          { name: pass.name, changed: not (refEq next.mod state.acc.mod) }
      }

-- | Passes report only whether they returned a new module; refusal reasons are
-- | counted by their own proofs and stay zero here until a pass exposes them.
aggregate :: Array PassResult -> PassStats
aggregate results = foldl step { proved: 0, refusedBudget: 0, refusedProof: 0, unchanged: 0 }
  results
  where
  step acc result =
    if result.changed then acc { proved = acc.proved + 1 }
    else acc { unchanged = acc.unchanged + 1 }
