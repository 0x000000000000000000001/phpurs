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
import Phpurs.CodeGen.Bindings (analyzeBindings)
import Phpurs.CodeGen.Context
  ( LoopContext
  , TranslatedValues
  , TranslationContext
  , TranslationResult
  , initialContext
  , valueContext
  )
import Phpurs.CodeGen.Declarations (translateBindingGroup, translateConstructors)
import Phpurs.CodeGen.Expr (translateExpr) as Expr
import Phpurs.CodeGen.Pipeline as Pipeline
import Phpurs.CodeGen.Types (extractFuncType)
import Phpurs.PhpPass.CopyCleanup as CopyCleanup
import Phpurs.TastPass.EnumRegions as EnumRegions
import Phpurs.Foreign.Traversals (Traversals)
import Phpurs.TastPass.GenericDeforest as GenericDeforest
import Phpurs.PhpPass.HoistCafs as HoistCafs
import Phpurs.TastPass.LetRecLift as LetRecLift
import Phpurs.Foreign.NativeCallbacks (Callbacks)
import Phpurs.PhpPass.NullableConstructors as Nullable
import Phpurs.PhpPass.OrdSpec as OrdSpec
import Phpurs.TastPass.PartialBindings as PartialBindings
import Phpurs.PhpAst (PhpDecl, PhpExpr(..), PhpFile, directExactArityOffset, exactSuffix)
import Phpurs.PhpAst.Names (safeFuncName, safeName)
import Phpurs.PhpAst.Traversal (containsClosure)
import Phpurs.PhpPass.ReturnUnbox as ReturnUnbox
import Phpurs.TastPass.Simplify as Simplify
import Phpurs.TastPass.StateFusion as StateFusion
import Phpurs.PhpPass.StringCursor as StringCursor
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
    tcoBindings = analyzeBindings mod
    decls = Array.concatMap (translateBindingGroup modNameStr true) tcoBindings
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

translateWithStats
  :: Callbacks
  -> Traversals
  -> Array (Array String)
  -> BackendModule
  -> { file :: PhpFile, passStats :: Pipeline.PassStats }
translateWithStats callbacks traversals imports input =
  let
    partialBindings = PartialBindings.optimize input
    fusion = ThunkFusion.optimize partialBindings.module_
    stateFusion = StateFusion.optimize fusion.module_
    specialized = CallbackSpecialization.optimize callbacks stateFusion.module_
    arrays = ArrayCallbacks.optimize traversals callbacks specialized.module_
    regions = EnumRegions.optimize arrays.module_
    deforested = GenericDeforest.optimize regions.module_
    simplified = Simplify.optimize deforested
    lifted = LetRecLift.optimize simplified
    mod =
      if Set.isEmpty lifted.privateNames then lifted.module_
      else Simplify.optimize lifted.module_
    modNameStr = String.replaceAll (Pattern ".") (Replacement "_") (unwrap mod.name)
    modPrefix = modNameStr <> "_"

    rawDecls = translateConstructors modPrefix regions.privateConstructors mod.dataDecls

    tcoBindings = analyzeBindings mod
    decls = Array.concatMap
      (translateBindingGroup modNameStr (Set.isEmpty regions.privateConstructors))
      tcoBindings
    privateNames = Set.map (\ident -> modPrefix <> unwrap ident)
      ( Set.unions
          [ regions.privateNames
          , fusion.privateNames
          , stateFusion.privateNames
          , specialized.privateNames
          , partialBindings.privateNames
          , lifted.privateNames
          ]
      )
    declArities = computeDeclArities privateNames
    moduleArities = declArities decls
    checkedSignatures = Set.map (\ident -> modPrefix <> unwrap ident)
      (Set.union stateFusion.checkedDepths specialized.privateNames)
    isArrayType = case _ of
      ADT name _ _ -> Set.member name regions.arrayLayouts
      _ -> false
    -- Private workers whose parameters hold packed arrays; ArrayRefs promotes
    -- them to references where every call site can hand over ownership.
    arrayParams = Map.fromFoldable
      ( Array.mapMaybe
          ( \(Tuple (Ident name) expr) ->
              if Set.member (modPrefix <> name) privateNames then
                case extractFuncType expr of
                  Just { fArgs } ->
                    let
                      idxs = Array.mapMaybe identity
                        ( Array.mapWithIndex (\i ty -> if isArrayType ty then Just i else Nothing)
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
    regionWorkers = Set.map (\ident -> modPrefix <> unwrap ident) regions.privateNames
    privateClasses = Set.map
      ( \name ->
          "\\" <> String.replaceAll (Pattern ".") (Replacement "\\") (unwrap mod.name) <> "\\"
            <> modPrefix
            <> String.replaceAll (Pattern "'") (Replacement "_prime_") name
      )
      regions.privateConstructors
    nullableClasses = Map.fromFoldable
      ( map
          ( \(Tuple name empty) ->
              Tuple
                ( "\\" <> String.replaceAll (Pattern ".") (Replacement "\\") (unwrap mod.name)
                    <> "\\"
                    <> modPrefix
                    <> String.replaceAll (Pattern "'") (Replacement "_prime_") name
                )
                empty
          )
          (Map.toUnfoldable regions.nullableConstructors :: Array (Tuple String Boolean))
      )
    -- Every private call is proven saturated and its arguments are checked on
    -- the typed AST. Avoid adding dynamic scalar coercions that would prevent
    -- the existing terminal inliner from simplifying these internal workers.
    -- State guards preserve the original builder's Int depth check. Their
    -- result is deliberately untyped, just like the original record field.
    -- Callback-specialized copies also retain the original fold signature.
    internalSignatures d =
      if Set.member d.identifier privateNames && not (Set.member d.identifier checkedSignatures) then
        case d.expression of
          PhpNativeFunction name args _ body -> d
            { expression = PhpNativeFunction name (map (\a -> a { type_ = "" }) args) "" body }
          _ -> d
      else d
    hideWorker d =
      if Set.member d.identifier privateNames then case d.expression of
        PhpNativeFunction name args ret body -> d
          { expression = PhpPrivateFunction name args ret body }
        _ -> d
      else d
    -- Keep the pass order explicit: later passes consume the forms and private
    -- layout proofs established by the earlier ones.
    phpFile =
      { namespace: String.split (Pattern ".") (unwrap mod.name)
      , rawDecls
      , decls: map internalSignatures decls
      , imports
      , arities: Map.union arrays.arities moduleArities
      }
    inlined = TailInline.optimize phpFile
    privateWorkers = inlined { decls = map hideWorker inlined.decls }
    nullable = Nullable.lower nullableClasses privateWorkers
    cleaned = CopyCleanup.optimize { workers: regionWorkers, constructors: privateClasses } nullable
    nonNullPrivateClasses = Set.filter (\c -> Map.lookup c nullableClasses /= Just true)
      privateClasses
    owned = ArrayRefs.optimize arrayParams nonNullPrivateClasses cleaned
    hoisted = ReturnUnbox.optimize
      (OrdSpec.optimize (StringCursor.optimize (TcoRecordOpt.optimize (HoistCafs.optimize owned))))
    passStats = Pipeline.aggregate
      [ { name: "PartialBindings", changed: not (Pipeline.refEq input partialBindings.module_) }
      , { name: "ThunkFusion"
        , changed: not (Pipeline.refEq partialBindings.module_ fusion.module_)
        }
      , { name: "StateFusion", changed: not (Pipeline.refEq fusion.module_ stateFusion.module_) }
      , { name: "CallbackSpecialization"
        , changed: not (Pipeline.refEq stateFusion.module_ specialized.module_)
        }
      , { name: "ArrayCallbacks", changed: not (Pipeline.refEq specialized.module_ arrays.module_) }
      , { name: "EnumRegions", changed: not (Pipeline.refEq arrays.module_ regions.module_) }
      ]
    finalDecls = hoisted.decls <> arrays.workers
    finalArities = Map.union (declArities finalDecls) arrays.arities
  in
    { file: hoisted { decls = finalDecls, arities = finalArities }, passStats }
