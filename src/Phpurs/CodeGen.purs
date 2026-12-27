-- | Module compilation pipeline. Typed-AST proofs and cleanup run in
-- | `Phpurs.CodeGen.Pipeline` before TCO and declaration lowering; the PHP-AST
-- | optimization stages then run in `Phpurs.PhpPass.Pipeline`.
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
import Data.Maybe (Maybe(..), isJust)
import Data.Newtype (unwrap)
import Data.Set (Set)
import Data.Set as Set
import Data.String as String
import Data.String.Pattern (Pattern(..), Replacement(..))
import Data.Tuple (Tuple(..))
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
import Phpurs.CodeGen.TcoHelpers (qualifyCtorName)
import Phpurs.CodeGen.Types (extractFuncType)
import Phpurs.Foreign.NativeCallbacks (Callbacks)
import Phpurs.Foreign.Traversals (Traversals)
import Phpurs.PhpAst (PhpDecl, PhpExpr(..), PhpFile, directExactArityOffset, exactSuffix)
import Phpurs.PhpAst.Names (safeFuncName, safeName)
import Phpurs.PhpAst.Traversal (containsClosure)
import Phpurs.PhpPass.BranchClean.TcoTemps (buildClosedAdtMap)
import Phpurs.PhpPass.Pipeline (runPhpPasses)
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
    base = lowerModuleBase Set.empty true mod
    arities = computeDeclArities Set.empty base.decls
  in
    { file:
        { namespace: String.split (Pattern ".") base.rawModName
        , rawDecls: base.rawDecls
        , decls: base.decls
        , imports
        , arities
        }
    , passStats: { proved: 0, refusedBudget: 0, refusedProof: 0, unchanged: 0 }
    }

type LoweredBase =
  { rawModName :: String
  , modPrefix :: String
  , rawDecls :: Array String
  , tcoBindings :: Array AnalyzedBindingGroup
  , decls :: Array PhpDecl
  }

lowerModuleBase :: Set String -> Boolean -> BackendModule -> LoweredBase
lowerModuleBase privateConstructors allowDirect mod =
  let
    rawModName = unwrap mod.name
    modPrefix = String.replaceAll (Pattern ".") (Replacement "_") rawModName <> "_"
    rawDecls = translateConstructors modPrefix privateConstructors mod.dataDecls
    knownDataAdts = Set.fromFoldable (map (\d -> rawModName <> "." <> d.name) mod.dataDecls)
    tcoBindings = analyzeBindings mod
    decls = Array.concatMap
      (translateBindingGroupWith rawModName allowDirect knownDataAdts)
      tcoBindings
  in
    { rawModName, modPrefix, rawDecls, tcoBindings, decls }

translateWithStats
  :: Callbacks
  -> Traversals
  -> Array (Array String)
  -> BackendModule
  -> { file :: PhpFile, passStats :: Pipeline.PassStats }
translateWithStats callbacks traversals imports input =
  let
    tast = Pipeline.runTastPipeline callbacks traversals input
    -- Modules with private region constructors keep buffered `__tco_var_*`
    -- TCO slots so `PhpPass.ArrayRefs` can recognize and promote loop carriers.
    allowDirect = Set.isEmpty tast.privateConstructors
    base = lowerModuleBase tast.privateConstructors allowDirect tast.mod
    privateNames = Set.map (\ident -> base.modPrefix <> unwrap ident) tast.privateNames
    declArities = computeDeclArities privateNames
    checkedSignatures = Set.map (\ident -> base.modPrefix <> unwrap ident) tast.checkedNames
    privateClasses = Set.map (qualifyCtorName base.rawModName) tast.privateConstructors
    nullableClasses = Map.fromFoldable
      ( map
          (\(Tuple name empty) -> Tuple (qualifyCtorName base.rawModName name) empty)
          (Map.toUnfoldable tast.nullableConstructors :: Array (Tuple String Boolean))
      )
    phpFile =
      { namespace: String.split (Pattern ".") base.rawModName
      , rawDecls: base.rawDecls
      , decls: map (stripInternalSignature privateNames checkedSignatures) base.decls
      , imports
      , arities: Map.union tast.arrayArities (declArities base.decls)
      }
    meta =
      { privateNames
      , regionWorkers: Set.map (\ident -> base.modPrefix <> unwrap ident) tast.regionPrivateNames
      , privateClasses
      , nullableClasses
      , arrayParams: collectArrayParams base.modPrefix privateNames tast.arrayLayouts
          base.tcoBindings
      , closedAdts: buildClosedAdtMap base.rawModName base.modPrefix tast.mod.dataDecls
      }
    hoisted = runPhpPasses meta phpFile
    finalDecls = hoisted.decls <> tast.arrayWorkers
    -- `declArities finalDecls` overrides `tast.arrayArities` so emitted
    -- `PhpPrivateFunction` array workers get their direct exact-arity encoding.
    finalArities = Map.union (declArities finalDecls) tast.arrayArities
  in
    { file: hoisted { decls = finalDecls, arities = finalArities }, passStats: tast.passStats }

computeDeclArities :: Set String -> Array PhpDecl -> Map String Int
computeDeclArities privateNames ds =
  let
    declared = Set.fromFoldable
      ( Array.mapMaybe
          ( \d -> case d.expression of
              PhpNativeFunction name _ _ _ -> Just (safeFuncName name)
              PhpUncurriedFunction name _ _ _ -> Just (safeFuncName name)
              PhpPrivateFunction name _ _ _ -> Just (safeFuncName name)
              PhpCompactLoop name _ _ _ -> Just (safeFuncName name)
              _ -> Nothing
          )
          ds
      )
    entry d = case d.expression of
      PhpNativeFunction name args _ body | Array.length args > 0 ->
        let
          n = Array.length args
          isPriv = Set.member d.identifier privateNames
          exact = not isPriv && not (Set.member (safeFuncName name <> exactSuffix) declared)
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
        let
          isDirect = not (containsClosure body)
            || isJust (String.stripSuffix (Pattern "__phpurs_eff") d.identifier)
        in
          Just
            ( Tuple (safeName d.identifier)
                ( if isDirect then -(Array.length args) - directExactArityOffset
                  else -(Array.length args) - 1
                )
            )
      PhpCompactLoop _ args _ _ | Array.length args > 0 ->
        Just (Tuple (safeName d.identifier) (-(Array.length args) - 1))
      _ -> Nothing
  in
    Map.fromFoldable (Array.mapMaybe entry ds)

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
