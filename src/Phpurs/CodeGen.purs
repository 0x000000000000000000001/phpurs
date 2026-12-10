-- | Module compilation pipeline. Private-worker proofs run before TCO and
-- | declaration lowering; the PHP passes then consume their layout metadata.
module Phpurs.CodeGen
  ( module Phpurs.CodeGen.Context
  , module Expr
  , translate
  , translateDev
  , translateWithCallbacks
  , translateWithContracts
  , translateWithStats
  ) where

import Prelude

import Data.Array as Array
import Data.Map (Map)
import Data.Map as Map
import Data.Maybe (Maybe(..))
import Data.Newtype (unwrap)
import Data.Set (Set)
import Data.Set as Set
import Data.String as String
import Data.String.Pattern (Pattern(..), Replacement(..))
import Data.Tuple (Tuple(..))
import Phpurs.PhpPass.ArrayRefs as ArrayRefs
import Phpurs.TastPass.ArrayCallbacks as ArrayCallbacks
import Phpurs.TastPass.CallbackSpecialization as CallbackSpecialization
import Phpurs.TastPass.CountedEndoFusion as CountedEndoFusion
import Phpurs.CodeGen.Bindings (AnalyzedBindingGroup, analyzeBindings)
import Phpurs.CodeGen.Context
  ( LoopContext
  , TranslatedValues
  , TranslationContext
  , TranslationResult
  , initialContext
  , valueContext
  )
import Phpurs.CodeGen.Declarations (translateBindingGroupWith, translateConstructors)
import Phpurs.CodeGen.Expr (translateExpr) as Expr
import Phpurs.CodeGen.Pipeline as Pipeline
import Phpurs.CodeGen.Types (extractFuncType)
import Phpurs.PhpPass.BranchClean as BranchClean
import Phpurs.PhpPass.BranchClean.TcoTemps (ClosedAdtMap, buildClosedAdtMap)
import Phpurs.PhpPass.CopyCleanup as CopyCleanup
import Phpurs.PhpPass.EffectDirect as EffectDirect
import Phpurs.TastPass.EnumRegions as EnumRegions
import Phpurs.Foreign.Traversals (Traversals)
import Phpurs.TastPass.GenericDeforest as GenericDeforest
import Phpurs.PhpPass.HoistCafs as HoistCafs
import Phpurs.TastPass.LetRecLift as LetRecLift
import Phpurs.TastPass.ListFusion as ListFusion
import Phpurs.Foreign.NativeCallbacks (Callbacks)
import Phpurs.PhpPass.NullableConstructors as Nullable
import Phpurs.PhpPass.OrdSpec as OrdSpec
import Phpurs.TastPass.PartialBindings as PartialBindings
import Phpurs.PhpAst (PhpDecl, PhpExpr(..), PhpFile, directExactArityOffset, exactSuffix)
import Phpurs.PhpAst.Names (safeFuncName, safeName)
import Phpurs.PhpAst.Traversal (containsClosure)
import Phpurs.PhpPass.PropPromote as PropPromote
import Phpurs.PhpPass.ReturnUnbox as ReturnUnbox
import Phpurs.PhpPass.ScalarInduction as ScalarInduction
import Phpurs.TastPass.Simplify as Simplify
import Phpurs.TastPass.StateFusion as StateFusion
import Phpurs.PhpPass.StArrayHoist as StArrayHoist
import Phpurs.PhpPass.StringCursor as StringCursor
import Phpurs.PhpPass.StringCursor.RegexCursor as RegexCursor
import Phpurs.PhpPass.TailInline as TailInline
import Phpurs.PhpPass.TcoRecordOpt as TcoRecordOpt
import Phpurs.TastPass.ThunkFusion as ThunkFusion
import PureScript.Backend.Optimizer.Convert (BackendModule)
import PureScript.Backend.Optimizer.CoreFn (ExprType(..), Ident(..))

-- | Main translation function.
-- | Takes module imports and the optimizer's `BackendModule`, performs local TCO
-- | analysis and returns a fully constructed `PhpFile` ready for printing.
translate :: Array (Array String) -> BackendModule -> PhpFile
translate = translateWithCallbacks Set.empty

translateWithCallbacks :: Callbacks -> Array (Array String) -> BackendModule -> PhpFile
translateWithCallbacks callbacks = translateWithContracts callbacks Set.empty

translateWithContracts
  :: Callbacks -> Traversals -> Array (Array String) -> BackendModule -> PhpFile
translateWithContracts callbacks traversals imports input =
  (translateWithStats callbacks traversals imports input).file

-- | Fast development translation: skips optional whole-module optimization passes
-- | while preserving constructor lowering, TCO, arity metadata and FFI semantics.
translateDev
  :: Array (Array String)
  -> BackendModule
  -> { file :: PhpFile, passStats :: Pipeline.PassStats }
translateDev imports mod =
  let
    modNameStr = String.replaceAll (Pattern ".") (Replacement "_") (unwrap mod.name)
    modPrefix = modNameStr <> "_"
    rawDecls = translateConstructors modPrefix Set.empty mod.dataDecls
    knownDataAdts = Set.fromFoldable (map (\d -> unwrap mod.name <> "." <> d.name) mod.dataDecls)
    tcoBindings = analyzeBindings mod
    decls = Array.concatMap (translateBindingGroupWith modNameStr true knownDataAdts) tcoBindings
    arities = computeDeclArities Set.empty decls
  in
    { file:
        { namespace: String.split (Pattern ".") (unwrap mod.name)
        , rawDecls
        , decls
        , imports
        , arities
        }
    , passStats: { proved: 0, refusedBudget: 0, refusedProof: 0, unchanged: 0 }
    }

computeDeclArities :: Set String -> Array PhpDecl -> Map String Int
computeDeclArities privateNames ds =
  let
    declared = Array.mapMaybe
      ( \d -> case d.expression of
          PhpNativeFunction name _ _ _ -> Just (safeFuncName name)
          PhpUncurriedFunction name _ _ _ -> Just (safeFuncName name)
          PhpPrivateFunction name _ _ _ -> Just (safeFuncName name)
          PhpCompactLoop name _ _ _ -> Just (safeFuncName name)
          _ -> Nothing
      )
      ds
    entry d = case d.expression of
      PhpNativeFunction name args _ body | Array.length args > 0 ->
        let
          n = Array.length args
          isPriv = Set.member d.identifier privateNames
          exact = not isPriv && not (Array.elem (safeFuncName name <> exactSuffix) declared)
        in
          Just
            ( Tuple (safeName d.identifier)
                ( if exact then n
                  else if isPriv && not (containsClosure body) then
                    -(n) - directExactArityOffset
                  else -(n) - 1
                )
            )
      PhpUncurriedFunction _ args _ _ | Array.length args > 0 ->
        Just (Tuple (safeName d.identifier) (-(Array.length args) - directExactArityOffset))
      PhpPrivateFunction _ args _ body | Array.length args > 0 ->
        Just
          ( Tuple (safeName d.identifier)
              ( if not (containsClosure body) then -(Array.length args) - directExactArityOffset
                else -(Array.length args) - 1
              )
          )
      PhpCompactLoop _ args _ _ | Array.length args > 0 ->
        Just (Tuple (safeName d.identifier) (-(Array.length args) - 1))
      _ -> Nothing
  in
    Map.fromFoldable (Array.mapMaybe entry ds)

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
  , passStats :: Pipeline.PassStats
  }

type PhpPassMeta =
  { privateNames :: Set String
  , regionWorkers :: Set String
  , privateClasses :: Set String
  , nullableClasses :: Map String Boolean
  , arrayParams :: Map String (Set Int)
  , closedAdts :: ClosedAdtMap
  }

translateWithStats
  :: Callbacks
  -> Traversals
  -> Array (Array String)
  -> BackendModule
  -> { file :: PhpFile, passStats :: Pipeline.PassStats }
translateWithStats callbacks traversals imports input =
  let
    tast = runTastPasses callbacks traversals input
    rawModName = unwrap tast.mod.name
    modNameStr = String.replaceAll (Pattern ".") (Replacement "_") rawModName
    modPrefix = modNameStr <> "_"
    rawDecls = translateConstructors modPrefix tast.privateConstructors tast.mod.dataDecls
    knownDataAdts = Set.fromFoldable (map (\d -> rawModName <> "." <> d.name) tast.mod.dataDecls)
    tcoBindings = analyzeBindings tast.mod
    decls = Array.concatMap
      (translateBindingGroupWith modNameStr (Set.isEmpty tast.privateConstructors) knownDataAdts)
      tcoBindings
    privateNames = Set.map (\ident -> modPrefix <> unwrap ident) tast.privateNames
    declArities = computeDeclArities privateNames
    checkedSignatures = Set.map (\ident -> modPrefix <> unwrap ident) tast.checkedNames
    privateClasses = Set.map (qualifyCtorName rawModName modPrefix) tast.privateConstructors
    nullableClasses = Map.fromFoldable
      ( map
          (\(Tuple name empty) -> Tuple (qualifyCtorName rawModName modPrefix name) empty)
          (Map.toUnfoldable tast.nullableConstructors :: Array (Tuple String Boolean))
      )
    phpFile =
      { namespace: String.split (Pattern ".") rawModName
      , rawDecls
      , decls: map (stripInternalSignature privateNames checkedSignatures) decls
      , imports
      , arities: Map.union tast.arrayArities (declArities decls)
      }
    meta =
      { privateNames
      , regionWorkers: Set.map (\ident -> modPrefix <> unwrap ident) tast.regionPrivateNames
      , privateClasses
      , nullableClasses
      , arrayParams: collectArrayParams modPrefix privateNames tast.arrayLayouts tcoBindings
      , closedAdts: buildClosedAdtMap rawModName modPrefix tast.mod.dataDecls
      }
    hoisted = runPhpPasses meta phpFile
    finalDecls = hoisted.decls <> tast.arrayWorkers
    finalArities = Map.union (declArities finalDecls) tast.arrayArities
  in
    { file: hoisted { decls = finalDecls, arities = finalArities }, passStats: tast.passStats }

runTastPasses :: Callbacks -> Traversals -> BackendModule -> TastPipelineResult
runTastPasses callbacks traversals input =
  let
    partialBindings = PartialBindings.optimize input
    endoFusion = CountedEndoFusion.optimize partialBindings.module_
    fusion = ThunkFusion.optimize endoFusion.module_
    stateFusion = StateFusion.optimize fusion.module_
    listFusion = ListFusion.optimize stateFusion.module_
    specialized = CallbackSpecialization.optimize callbacks listFusion.module_
    arrays = ArrayCallbacks.optimize traversals callbacks specialized.module_
    regions = EnumRegions.optimize arrays.module_
    deforested = GenericDeforest.optimize regions.module_
    simplified = Simplify.optimize deforested
    lifted = LetRecLift.optimize simplified
    mod =
      if Set.isEmpty lifted.privateNames then lifted.module_
      else Simplify.optimize lifted.module_
    privateNames = Set.unions
      [ regions.privateNames
      , fusion.privateNames
      , stateFusion.privateNames
      , listFusion.privateNames
      , specialized.privateNames
      , partialBindings.privateNames
      , endoFusion.privateNames
      , lifted.privateNames
      ]
    passStats = Pipeline.aggregate
      [ { name: "PartialBindings", changed: not (Pipeline.refEq input partialBindings.module_) }
      , { name: "CountedEndoFusion"
        , changed: not (Pipeline.refEq partialBindings.module_ endoFusion.module_)
        }
      , { name: "ThunkFusion"
        , changed: not (Pipeline.refEq endoFusion.module_ fusion.module_)
        }
      , { name: "StateFusion", changed: not (Pipeline.refEq fusion.module_ stateFusion.module_) }
      , { name: "ListFusion"
        , changed: not (Pipeline.refEq stateFusion.module_ listFusion.module_)
        }
      , { name: "CallbackSpecialization"
        , changed: not (Pipeline.refEq listFusion.module_ specialized.module_)
        }
      , { name: "ArrayCallbacks", changed: not (Pipeline.refEq specialized.module_ arrays.module_) }
      , { name: "EnumRegions", changed: not (Pipeline.refEq arrays.module_ regions.module_) }
      ]
  in
    { mod
    , privateNames
    , checkedNames: Set.unions
        [ stateFusion.checkedDepths, endoFusion.checkedDepths, specialized.privateNames ]
    , regionPrivateNames: regions.privateNames
    , privateConstructors: regions.privateConstructors
    , nullableConstructors: regions.nullableConstructors
    , arrayLayouts: regions.arrayLayouts
    , arrayWorkers: arrays.workers <> listFusion.phpWorkers
    , arrayArities: Map.union arrays.arities listFusion.phpArities
    , passStats
    }

-- | Private workers whose parameters hold packed arrays; ArrayRefs promotes
-- | them to references where every call site can hand over ownership.
collectArrayParams
  :: String -> Set String -> Set String -> Array AnalyzedBindingGroup -> Map String (Set Int)
collectArrayParams modPrefix privateNames arrayLayouts tcoBindings =
  Map.fromFoldable
    ( Array.mapMaybe
        ( \(Tuple (Ident name) expr) ->
            if Set.member (modPrefix <> name) privateNames then
              case extractFuncType expr of
                Just { fArgs } ->
                  let
                    idxs = Array.mapMaybe identity
                      ( Array.mapWithIndex
                          (\i ty -> if isArrayType ty then Just i else Nothing)
                          fArgs
                      )
                  in
                    if Array.null idxs then Nothing
                    else Just (Tuple (modPrefix <> name) (Set.fromFoldable idxs))
                Nothing -> Nothing
            else Nothing
        )
        (Array.concatMap _.bindings tcoBindings)
    )
  where
  isArrayType = case _ of
    ADT name _ _ -> Set.member name arrayLayouts
    _ -> false

qualifyCtorName :: String -> String -> String -> String
qualifyCtorName rawModName modPrefix name =
  "\\" <> String.replaceAll (Pattern ".") (Replacement "\\") rawModName <> "\\"
    <> modPrefix
    <> String.replaceAll (Pattern "'") (Replacement "_prime_") name

-- | Every private call is proven saturated and its arguments are checked on the
-- | typed AST. Avoid adding dynamic scalar coercions that would prevent the
-- | terminal inliner from simplifying internal workers, except on state-depth
-- | guards and callback-specialized copies which retain their signatures.
stripInternalSignature :: Set String -> Set String -> PhpDecl -> PhpDecl
stripInternalSignature privateNames checkedSignatures d =
  if Set.member d.identifier privateNames && not (Set.member d.identifier checkedSignatures) then
    case d.expression of
      PhpNativeFunction name args _ body -> d
        { expression = PhpNativeFunction name (map (\a -> a { type_ = "" }) args) "" body }
      _ -> d
  else d

hidePrivateWorker :: Set String -> PhpDecl -> PhpDecl
hidePrivateWorker privateNames d =
  if Set.member d.identifier privateNames then case d.expression of
    PhpNativeFunction name args ret body -> d
      { expression = PhpPrivateFunction name args ret body }
    _ -> d
  else d

-- | Keep the pass order explicit: later passes consume the forms and private
-- | layout proofs established by the earlier ones.
runPhpPasses :: PhpPassMeta -> PhpFile -> PhpFile
runPhpPasses meta phpFile =
  let
    inlined = TailInline.optimize phpFile
    privateWorkers = inlined { decls = map (hidePrivateWorker meta.privateNames) inlined.decls }
    nullable = Nullable.lower meta.nullableClasses privateWorkers
    cleaned = CopyCleanup.optimize
      { workers: meta.regionWorkers, constructors: meta.privateClasses }
      nullable
    nonNullPrivateClasses = Set.filter (\c -> Map.lookup c meta.nullableClasses /= Just true)
      meta.privateClasses
    owned = ArrayRefs.optimize meta.arrayParams nonNullPrivateClasses cleaned
    directEff = EffectDirect.optimize (StArrayHoist.foldFile owned)
    tcoRec = TcoRecordOpt.optimize directEff
    unboxed = ReturnUnbox.optimize
      (OrdSpec.optimize (StringCursor.optimize (HoistCafs.optimize tcoRec)))
    cleanedBranches = BranchClean.optimize meta.closedAdts unboxed
    postTail = TailInline.optimizePostClean cleanedBranches
    afterPostTail =
      if Pipeline.refEq postTail cleanedBranches then cleanedBranches
      else BranchClean.optimize meta.closedAdts postTail
    promoted = ScalarInduction.optimize
      (PropPromote.optimize (RegexCursor.optimize afterPostTail))
  in
    StArrayHoist.optimize promoted
