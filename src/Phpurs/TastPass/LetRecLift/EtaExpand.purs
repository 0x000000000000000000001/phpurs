-- | Top-level `LetRec` unwrapping and eta-expansion across cheap atomic
-- | bindings, pure `Abs`-only `LetRec` workers, partial worker applications,
-- | and pure-condition branches.
module Phpurs.TastPass.LetRecLift.EtaExpand
  ( tryEtaExpandTopLetRec
  , tryEtaPartialTopLetRec
  , tryUnwrapTopLetRec
  ) where

import Prelude

import Data.Array as A
import Data.Array.NonEmpty as NEA
import Data.Foldable (all, any, foldl, foldr)
import Data.Maybe (Maybe(..))
import Data.Traversable (traverse)
import Data.Tuple (Tuple(..))
import Phpurs.TastPass.Common.NeutralExpr
  ( Binder
  , LetFrame
  , collectFlatApps
  , peel
  , peelOuterTyped
  , rewrapLetFrames
  , rewrapOuterTyped
  )
import Phpurs.TastPass.Common.Scope (maxLevel, renameLevelWithIdent, replaceLevelWithExpr)
import Phpurs.TastPass.LetRecLift.EffectFloat (isPureBranchCond, tryFloatBranchEffectDefer)
import Phpurs.TastPass.LetRecLift.Support
  ( PureFrame(..)
  , allCallsSaturated
  , extractCheapLetFrames
  , flattenAbs
  , isCheapAtomicVal
  )
import PureScript.Backend.Optimizer.CoreFn (ExprType, Ident(..), ModuleName, Qualified(..))
import PureScript.Backend.Optimizer.Semantics (NeutralExpr(..))
import PureScript.Backend.Optimizer.Syntax (BackendSyntax(..), Level(..), Pair(..))

type BranchDec = { frames :: Array LetFrame, params :: Array Binder, body :: NeutralExpr }

-- | 1. Unwrap top-level `f = let rec go = \qs -> body in go` into a direct
-- |    recursive binding `f = \qs -> body[go := Mod.f]`.
tryUnwrapTopLetRec :: ModuleName -> Ident -> NeutralExpr -> Maybe NeutralExpr
tryUnwrapTopLetRec modName ident expr =
  let
    Tuple outerTys core = peelOuterTyped expr
  in
    case peel core of
      LetRec goLvl binds retExpr
        | [ Tuple _ goVal ] <- NEA.toArray binds
        , Local _ retLvl <- peel retExpr
        , retLvl == goLvl
        , Just _ <- flattenAbs goVal ->
            let
              selfVar = NeutralExpr (Var (Qualified (Just modName) ident))
              replaced = replaceLevelWithExpr goLvl selfVar goVal
            in
              Just (rewrapOuterTyped outerTys replaced)
      _ -> Nothing

-- | 2. Eta-expand top-level functions whose body introduces only cheap atomic
-- |    bindings and pure `Abs`-only `LetRec` workers before returning either:
-- |    (a) a singleton `LetRec` worker `go` (e.g. `Data.Map.Internal.{lookup,insert}`),
-- |    (b) a final lambda `\qs -> finalBody` (e.g. `Data.List.sortBy`), or
-- |    (c) a pure-condition `Branch` whose arms all return lambdas or `EffectDefer`.
tryEtaExpandTopLetRec :: NeutralExpr -> NeutralExpr
tryEtaExpandTopLetRec expr =
  let
    Tuple outerTys core = peelOuterTyped expr
  in
    case flattenAbs core of
      Just { params: ps, body: afterAbs } ->
        case tryEtaSingleton expr ps outerTys afterAbs of
          Just expanded -> expanded
          Nothing -> case tryEtaPastPureFrames expr ps outerTys afterAbs of
            Just expanded -> expanded
            Nothing -> case tryEtaLiftBranch expr ps outerTys afterAbs of
              Just expanded -> expanded
              Nothing -> case tryFloatBranchEffectDefer afterAbs of
                Just floated | Just nePs <- NEA.fromArray ps ->
                  rewrapOuterTyped outerTys (NeutralExpr (Abs nePs floated))
                _ -> expr
      Nothing -> expr

-- | Eta-expand a top-level `let rec go = \ps -> ... in go a1..ak` where
-- | `0 < k < |ps|` and all provided args are cheap atomic values.
tryEtaPartialTopLetRec :: NeutralExpr -> NeutralExpr
tryEtaPartialTopLetRec expr =
  let
    Tuple outerTys core = peelOuterTyped expr
  in
    case peel core of
      LetRec goLvl binds retExpr
        | [ Tuple _ goVal ] <- NEA.toArray binds
        , Just { params: goPs } <- flattenAbs goVal ->
            let
              Tuple retHead retArgs = collectFlatApps retExpr
              nGiven = A.length retArgs
              nTotal = A.length goPs
            in
              case peel retHead of
                Local _ retLvl
                  | retLvl == goLvl
                  , nGiven > 0
                  , nGiven < nTotal
                  , all isCheapAtomicVal retArgs ->
                      let
                        base = maxLevel core + 1
                        freshPs = A.mapWithIndex
                          ( \i (Tuple mbId _) ->
                              Tuple
                                ( case mbId of
                                    Just nm -> Just nm
                                    Nothing -> Just (Ident ("__eta_" <> show i))
                                )
                                (Level (base + i))
                          )
                          (A.drop nGiven goPs)
                        freshRefs = map (\(Tuple mbId lvl) -> NeutralExpr (Local mbId lvl)) freshPs
                      in
                        case NEA.fromArray freshPs, NEA.fromArray (retArgs <> freshRefs) of
                          Just nePs, Just fullArgs ->
                            let
                              newBody = NeutralExpr
                                (LetRec goLvl binds (NeutralExpr (App retHead fullArgs)))
                            in
                              rewrapOuterTyped outerTys (NeutralExpr (Abs nePs newBody))
                          _, _ -> expr
                _ -> expr
      _ -> expr

tryEtaLiftBranch
  :: NeutralExpr -> Array Binder -> Array ExprType -> NeutralExpr -> Maybe NeutralExpr
tryEtaLiftBranch expr ps outerTys afterAbs =
  let
    Tuple outerFrames inner = extractCheapLetFrames afterAbs
  in
    case peel inner of
      Branch pairs def
        | all (\(Pair c _) -> isPureBranchCond c) pairs ->
            case
              traverse (\(Pair c rhs) -> Tuple c <$> decomposeBranchAbs rhs) pairs,
              decomposeBranchAbs def
              of
              Just pairDecs, Just defDec ->
                rebuildLiftedBranch expr ps outerTys outerFrames pairDecs defDec
              _, _ -> Nothing
      _ -> Nothing

decomposeBranchAbs :: NeutralExpr -> Maybe BranchDec
decomposeBranchAbs br =
  let
    Tuple brFrames brInner = extractCheapLetFrames br
  in
    map (\fn -> { frames: brFrames, params: fn.params, body: fn.body }) (flattenAbs brInner)

rebuildLiftedBranch
  :: NeutralExpr
  -> Array Binder
  -> Array ExprType
  -> Array LetFrame
  -> NEA.NonEmptyArray (Tuple NeutralExpr BranchDec)
  -> BranchDec
  -> Maybe NeutralExpr
rebuildLiftedBranch expr ps outerTys outerFrames pairDecs defDec =
  let
    minK = foldl (\m (Tuple _ d) -> min m (A.length d.params)) (A.length defDec.params) pairDecs
  in
    if minK <= 0 then Nothing
    else
      let
        base = maxLevel expr + 1
        qs' = A.mapWithIndex (\i (Tuple mbId _) -> Tuple mbId (Level (base + i)))
          (A.take minK defDec.params)
        rewriteDec d =
          let
            peeled = A.take minK d.params
            rem = A.drop minK d.params
            renamedBody = foldl
              ( \b (Tuple (Tuple _ oldL) (Tuple newId newL)) ->
                  renameLevelWithIdent oldL newId newL b
              )
              d.body
              (A.zip peeled qs')
            innerExpr = case NEA.fromArray rem of
              Just neRem -> NeutralExpr (Abs neRem renamedBody)
              Nothing -> renamedBody
          in
            rewrapLetFrames d.frames innerExpr
        nePairs = map (\(Tuple c d) -> Pair c (rewriteDec d)) pairDecs
        newDef = rewriteDec defDec
      in
        case NEA.fromArray (ps <> qs') of
          Just allPs ->
            let
              rebuilt = rewrapLetFrames outerFrames (NeutralExpr (Branch nePairs newDef))
              finalBody = case tryFloatBranchEffectDefer rebuilt of
                Just floated -> floated
                Nothing -> rebuilt
            in
              Just (rewrapOuterTyped outerTys (NeutralExpr (Abs allPs finalBody)))
          Nothing -> Nothing

tryEtaSingleton
  :: NeutralExpr -> Array Binder -> Array ExprType -> NeutralExpr -> Maybe NeutralExpr
tryEtaSingleton expr ps outerTys afterAbs =
  let
    Tuple frames inner = extractCheapLetFrames afterAbs
  in
    case peel inner of
      LetRec goLvl binds retExpr
        | [ Tuple goIdent goVal ] <- NEA.toArray binds
        , Local _ retLvl <- peel retExpr
        , retLvl == goLvl
        , Just { params: qs, body: goBody } <- flattenAbs goVal
        , allCallsSaturated goLvl (A.length qs) goBody ->
            let
              base = maxLevel expr + 1
              qs' = A.mapWithIndex (\i (Tuple mbId _) -> Tuple mbId (Level (base + i))) qs
              callArgs = map (\(Tuple mbId l) -> NeutralExpr (Local mbId l)) qs'
            in
              case NEA.fromArray (ps <> qs'), NEA.fromArray callArgs of
                Just allPs, Just neArgs ->
                  let
                    callGo = NeutralExpr
                      (App (NeutralExpr (Local (Just goIdent) goLvl)) neArgs)
                    newLetRec = NeutralExpr (LetRec goLvl binds callGo)
                    wrapped = rewrapLetFrames frames newLetRec
                  in
                    Just (rewrapOuterTyped outerTys (NeutralExpr (Abs allPs wrapped)))
                _, _ -> Nothing
      _ -> Nothing

tryEtaPastPureFrames
  :: NeutralExpr -> Array Binder -> Array ExprType -> NeutralExpr -> Maybe NeutralExpr
tryEtaPastPureFrames expr ps outerTys afterAbs =
  let
    Tuple frames inner = extractPureFrames afterAbs
  in
    if A.null frames || not (any isLetRecFrame frames) then Nothing
    else case flattenAbs inner of
      Just { params: qs, body: finalBody } | not (A.null qs) ->
        let
          base = maxLevel expr + 1
          qs' = A.mapWithIndex (\i (Tuple mbId _) -> Tuple mbId (Level (base + i))) qs
          renamedBody = foldl
            ( \b (Tuple (Tuple _ oldL) (Tuple newId newL)) ->
                renameLevelWithIdent oldL newId newL b
            )
            finalBody
            (A.zip qs qs')
        in
          case NEA.fromArray (ps <> qs') of
            Just allPs ->
              Just
                ( rewrapOuterTyped outerTys
                    (NeutralExpr (Abs allPs (rewrapPureFrames frames renamedBody)))
                )
            Nothing -> Nothing
      _ -> Nothing
  where
  isLetRecFrame = case _ of
    PureLetRec _ _ -> true
    PureLet _ -> false

extractPureFrames :: NeutralExpr -> Tuple (Array PureFrame) NeutralExpr
extractPureFrames expr = case peel expr of
  Let ident lvl val body | isCheapAtomicVal val ->
    let
      Tuple rest inner = extractPureFrames body
    in
      Tuple (A.cons (PureLet { ident, level: lvl, value: val }) rest) inner
  LetRec lvl binds body | all (\(Tuple _ v) -> isAbsExpr v) (NEA.toArray binds) ->
    let
      Tuple rest inner = extractPureFrames body
    in
      Tuple (A.cons (PureLetRec lvl binds) rest) inner
  _ -> Tuple [] expr

isAbsExpr :: NeutralExpr -> Boolean
isAbsExpr e = case peel e of
  Abs _ _ -> true
  UncurriedAbs _ _ -> true
  _ -> false

rewrapPureFrames :: Array PureFrame -> NeutralExpr -> NeutralExpr
rewrapPureFrames frames body = foldr wrap body frames
  where
  wrap (PureLet f) acc = NeutralExpr (Let f.ident f.level f.value acc)
  wrap (PureLetRec lvl binds) acc = NeutralExpr (LetRec lvl binds acc)
