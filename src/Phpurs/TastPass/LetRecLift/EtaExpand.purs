-- | Top-level `LetRec` unwrapping and eta-expansion across cheap pure bindings,
-- | pure `Abs`-only `LetRec` workers, and pure-condition branches.
module Phpurs.TastPass.LetRecLift.EtaExpand
  ( floatBranchEffectDefer
  , tryEtaExpandTopLetRec
  , tryUnwrapTopLetRec
  ) where

import Prelude

import Data.Array as A
import Data.Array.NonEmpty as NEA
import Data.Foldable (all, any, foldl, foldr)
import Data.Maybe (Maybe(..))
import Data.Traversable (traverse)
import Data.Tuple (Tuple(..))
import Phpurs.TastPass.LetRecLift.Support
  ( Binder
  , LetFrame
  , PureFrame(..)
  , allCallsSaturated
  , collectFlatApps
  , extractCheapLetFrames
  , flattenAbs
  , isCheapPure
  , maxLevel
  , peel
  , peelOuterTyped
  , renameLevelWithIdent
  , replaceLevelWithExpr
  , rewrapLetFrames
  , rewrapOuterTyped
  )
import PureScript.Backend.Optimizer.CoreFn (ExprType, Ident, ModuleName, Qualified(..))
import PureScript.Backend.Optimizer.Semantics (NeutralExpr(..))
import PureScript.Backend.Optimizer.Syntax
  ( BackendAccessor(..)
  , BackendOperator(..)
  , BackendSyntax(..)
  , Level(..)
  , Pair(..)
  )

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

-- | 2. Eta-expand top-level functions whose body introduces only cheap pure
-- |    bindings and pure `Abs`-only `LetRec` workers before returning either:
-- |    (a) a singleton `LetRec` worker `go` (e.g. `Data.Map.Internal.{lookup,insert}`), or
-- |    (b) a final lambda `\qs -> finalBody` (e.g. `Data.List.sortBy`).
tryEtaExpandTopLetRec :: NeutralExpr -> NeutralExpr
tryEtaExpandTopLetRec expr =
  let
    Tuple outerTys core = peelOuterTyped expr
  in
    case flattenAbs core of
      Just { params: ps, body: afterAbs } ->
        -- Case (a): cheap lets followed by `let rec go = \qs -> body in go`
        case tryEtaSingleton expr ps outerTys afterAbs of
          Just expanded -> expanded
          Nothing ->
            -- Case (b): cheap lets & pure `Abs`-only `LetRec`s followed by `\qs -> finalBody`
            case tryEtaPastPureFrames expr ps outerTys afterAbs of
              Just expanded -> expanded
              Nothing ->
                -- Case (c): pure-condition `Branch` where every branch returns an `Abs`
                -- (and/or `EffectDefer` after eta-lifting common parameters).
                case tryEtaLiftBranch expr ps outerTys afterAbs of
                  Just expanded -> expanded
                  Nothing ->
                    case tryFloatBranchEffectDefer afterAbs of
                      Just floated | Just nePs <- NEA.fromArray ps ->
                        rewrapOuterTyped outerTys (NeutralExpr (Abs nePs floated))
                      _ -> expr
      Nothing -> expr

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
              traverse (\(Pair c rhs) -> Tuple c <$> decomposeBranchAbs rhs) (NEA.toArray pairs),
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
  -> Array (Tuple NeutralExpr BranchDec)
  -> BranchDec
  -> Maybe NeutralExpr
rebuildLiftedBranch expr ps outerTys outerFrames pairDecs defDec =
  let
    allCounts = A.snoc (map (\(Tuple _ d) -> A.length d.params) pairDecs) (A.length defDec.params)
    minK = foldl min (A.length defDec.params) allCounts
  in
    if minK <= 0 then Nothing
    else
      let
        base = maxLevel expr + 1
        qs' = A.mapWithIndex
          (\i (Tuple mbId _) -> Tuple mbId (Level (base + i)))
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
        newPairsArr = map (\(Tuple c d) -> Pair c (rewriteDec d)) pairDecs
        newDef = rewriteDec defDec
      in
        case NEA.fromArray (ps <> qs'), NEA.fromArray newPairsArr of
          Just allPs, Just nePairs ->
            let
              rebuilt = rewrapLetFrames outerFrames (NeutralExpr (Branch nePairs newDef))
              finalBody = case tryFloatBranchEffectDefer rebuilt of
                Just floated -> floated
                Nothing -> rebuilt
            in
              Just (rewrapOuterTyped outerTys (NeutralExpr (Abs allPs finalBody)))
          _, _ -> Nothing

floatBranchEffectDefer :: NeutralExpr -> NeutralExpr
floatBranchEffectDefer expr =
  let
    Tuple outerTys core = peelOuterTyped expr
  in
    case peel core of
      UncurriedAbs ps body | not (A.null ps) ->
        case tryFloatBranchEffectDefer body of
          Just floated -> rewrapOuterTyped outerTys (NeutralExpr (UncurriedAbs ps floated))
          Nothing -> expr
      _ -> case flattenAbs core of
        Just { params: ps, body } ->
          case tryFloatBranchEffectDefer body, NEA.fromArray ps of
            Just floated, Just nePs ->
              rewrapOuterTyped outerTys (NeutralExpr (Abs nePs floated))
            _, _ -> expr
        Nothing -> expr

tryFloatBranchEffectDefer :: NeutralExpr -> Maybe NeutralExpr
tryFloatBranchEffectDefer body =
  let
    Tuple outerFrames inner = extractPureBranchLets body
  in
    case peel inner of
      Branch pairs def
        | all (\(Pair c _) -> isPureBranchCond c) pairs ->
            case
              traverse (\(Pair c rhs) -> Tuple c <$> decomposeEffArm rhs) (NEA.toArray pairs),
              decomposeEffArm def
              of
              Just pairArms, Just defArm
                | defArm.explicit || any (\(Tuple _ a) -> a.explicit) pairArms ->
                    case NEA.fromArray (map (\(Tuple c a) -> Pair c a.expr) pairArms) of
                      Just nePairs ->
                        Just
                          ( NeutralExpr
                              ( EffectDefer
                                  ( rewrapLetFrames outerFrames
                                      (NeutralExpr (Branch nePairs defArm.expr))
                                  )
                              )
                          )
                      Nothing -> Nothing
              _, _ -> Nothing
      _ -> Nothing

extractPureBranchLets :: NeutralExpr -> Tuple (Array LetFrame) NeutralExpr
extractPureBranchLets expr = case peel expr of
  Let ident lvl val body | isCheapPure val || isPureBranchCond val ->
    let
      Tuple rest inner = extractPureBranchLets body
    in
      Tuple (A.cons { ident, level: lvl, value: val } rest) inner
  _ -> Tuple [] expr

decomposeEffArm :: NeutralExpr -> Maybe { explicit :: Boolean, expr :: NeutralExpr }
decomposeEffArm br =
  let
    Tuple brFrames brInner = extractPureBranchLets br
  in
    case peel brInner of
      EffectDefer eff -> Just { explicit: true, expr: rewrapLetFrames brFrames eff }
      _ | isEffectBranchNode brInner ->
        Just { explicit: true, expr: rewrapLetFrames brFrames brInner }
      _ | isPureEffectCall brInner ->
        Just { explicit: false, expr: rewrapLetFrames brFrames brInner }
      Branch _ _ -> case tryFloatBranchEffectDefer brInner of
        Just (NeutralExpr (EffectDefer innerEff)) ->
          Just { explicit: true, expr: rewrapLetFrames brFrames innerEff }
        _ -> Nothing
      _ -> Nothing

isPureEffectCall :: NeutralExpr -> Boolean
isPureEffectCall e =
  let
    Tuple head args = collectFlatApps e
  in
    not (A.null args) && isCallableRef head && all isPureBranchCond args
  where
  isCallableRef h = case peel h of
    Var _ -> true
    Local _ _ -> true
    _ -> false

isEffectBranchNode :: NeutralExpr -> Boolean
isEffectBranchNode e = case peel e of
  EffectBind _ _ _ _ -> true
  EffectPure _ -> true
  PrimEffect _ -> true
  UncurriedEffectApp _ _ -> true
  Let _ _ _ b -> isEffectBranchNode b
  _ -> false

isPureBranchCond :: NeutralExpr -> Boolean
isPureBranchCond e = case peel e of
  Lit _ -> true
  Local _ _ -> true
  Var _ -> true
  Accessor t (GetProp _) -> isPureBranchCond t
  Accessor t (GetCtorField _ _ _ _ _ _) -> isPureBranchCond t
  PrimOp (Op1 _ a) -> isPureBranchCond a
  PrimOp (Op2 _ a b) -> isPureBranchCond a && isPureBranchCond b
  _ -> false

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
              qs' = A.mapWithIndex
                (\i (Tuple mbId _) -> Tuple mbId (Level (base + i)))
                qs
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
          qs' = A.mapWithIndex
            (\i (Tuple mbId _) -> Tuple mbId (Level (base + i)))
            qs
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
  Let ident lvl val body | isCheapPure val ->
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
