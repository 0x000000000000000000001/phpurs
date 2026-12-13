-- | Call-site inlining of `const`, pattern-guard failure thunks, known local
-- | partial applications, and saturated `LetRec` uncurrying.
module Phpurs.TastPass.Simplify.Inline
  ( tryInlineConstLet
  , tryInlinePartialLocalApp
  , tryInlinePgFailLet
  , tryUncurrySaturatedLetRec
  ) where

import Prelude

import Control.Monad.State (State, runState)
import Data.Array as A
import Data.Array.NonEmpty as NEA
import Data.Foldable (foldl)
import Data.Map as Map
import Data.Maybe (Maybe(..))
import Data.Set (Set)
import Data.Set as Set
import Data.Tuple (Tuple(..))
import Phpurs.Budget as Budget
import Phpurs.TastPass.Common.NeutralExpr
  ( Binder
  , collectFlatApps
  , extractLetFrames
  , peel
  , rewrapLetFrames
  )
import Phpurs.TastPass.Common.Scope
  ( allNonShadowedTracking
  , countLevelCap
  , freeLevels
  , hasFreeLevel
  , mapNonShadowed
  , maxLevel
  , renameLevel
  )
import Phpurs.TastPass.Simplify.Scope
  ( SpineHooks
  , allUsesAreSaturatedCalls
  , freshenBindersM
  , traverseChangedNonShadowed
  )
import Phpurs.TastPass.Simplify.Support
  ( SimplifyCtx
  , exprSizeCap
  , isPureAllocOrAtom
  , isStrictAtomicPure
  )
import PureScript.Backend.Optimizer.CoreFn (Ident(..), ModuleName(..), Qualified(..))
import PureScript.Backend.Optimizer.Semantics (NeutralExpr(..))
import PureScript.Backend.Optimizer.Syntax (BackendAccessor(..), BackendSyntax(..), Level(..))

-- | Inline `let x = Data.Function.const val in body` when every use of `x` is
-- | a saturated call `x arg [rest...]` and either `x` is used once or `val` is pure.
tryInlineConstLet :: Level -> NeutralExpr -> NeutralExpr -> Maybe NeutralExpr
tryInlineConstLet lvl val body =
  let
    Tuple head args = collectFlatApps val
  in
    case peel head, args of
      Var (Qualified (Just (ModuleName "Data.Function")) (Ident "const")), [ a ] ->
        let
          uses = countLevelCap 2 lvl body
        in
          if uses == 0 || (uses > 1 && not (isPureAllocOrAtom a)) then Nothing
          else if not (allUsesAreSaturatedCalls lvl 1 (freeLevels a) body) then Nothing
          else Just (replaceConstCalls lvl a (max (maxLevel val) (maxLevel body) + 1) body)
      _, _ -> Nothing

replaceConstCalls :: Level -> NeutralExpr -> Int -> NeutralExpr -> NeutralExpr
replaceConstCalls target aVal nextBase = go
  where
  go (NeutralExpr syntax) = case syntax of
    App fn callArgs
      | Local _ l <- peel fn
      , l == target
      , { head: firstArg, tail: restArgs } <- NEA.uncons callArgs ->
          let
            firstArg' = go firstArg
            restArgs' = map go restArgs
            core = case NEA.fromArray restArgs' of
              Just neRest -> NeutralExpr (App aVal neRest)
              Nothing -> aVal
          in
            -- Reusing static `Level nextBase` across sites is safe because
            -- the discarded `Let Nothing` binder is never referenced in `core`.
            if isPureAllocOrAtom firstArg' then core
            else NeutralExpr (Let Nothing (Level nextBase) firstArg' core)
    other -> mapNonShadowed target go other

-- | Elide pattern-guard failure thunks `let $pgfail = \_ -> failBody in body`
-- | when `$pgfail` ignores its argument, every use is a saturated call with a
-- | pure argument, and `failBody` is small (or used once). Eliminates
-- | per-iteration closure allocation and unlocks TCO in guard fallback branches.
tryInlinePgFailLet
  :: SpineHooks -> Int -> Level -> NeutralExpr -> NeutralExpr -> Maybe NeutralExpr
tryInlinePgFailLet hooks uses lvl val body =
  if uses == 0 then Nothing
  else case peel val of
    Abs params failBody
      | [ Tuple _ paramLvl ] <- NEA.toArray params ->
          if
            uses > 1
              &&
                ( uses > Budget.smallInlineMaxUses
                    || exprSizeCap (Budget.smallInlineMaxNodes + 1) failBody >
                      Budget.smallInlineMaxNodes
                ) then
            Nothing
          else if hasFreeLevel paramLvl failBody then Nothing
          else if not (allUsesAreCheapUnaryCalls lvl (freeLevels failBody) body) then Nothing
          else Just
            (inlinePgFailCalls hooks lvl failBody (max (maxLevel val) (maxLevel body) + 1) body)
    _ -> Nothing

allUsesAreCheapUnaryCalls :: Level -> Set Level -> NeutralExpr -> Boolean
allUsesAreCheapUnaryCalls target repFvs = go false
  where
  go shadowed (NeutralExpr syntax) = case syntax of
    Local _ l -> l /= target
    App fn callArgs
      | Local _ l <- peel fn
      , l == target ->
          case NEA.toArray callArgs of
            [ arg ] -> not shadowed && isPureAllocOrAtom arg && go shadowed arg
            _ -> false
    other -> allNonShadowedTracking target repFvs shadowed go other

inlinePgFailCalls
  :: SpineHooks -> Level -> NeutralExpr -> Int -> NeutralExpr -> NeutralExpr
inlinePgFailCalls hooks target failBody startBase e =
  case runState (go e) startBase of
    Tuple (Tuple _ res) _ -> res
  where
  go :: NeutralExpr -> State Int (Tuple Boolean NeutralExpr)
  go expr@(NeutralExpr syntax) = case syntax of
    App fn callArgs
      | Local _ l <- peel fn
      , l == target
      , [ _ ] <- NEA.toArray callArgs -> Tuple true <$> freshenBindersM failBody
    other -> traverseChangedNonShadowed target hooks.stepAncestor go expr other

-- | Uncurry a singleton `LetRec` whose RHS is `\ps -> <Let frames> \qs -> inner`
-- | when every reference to the recursive binding is a direct saturated `App`
-- | with at least `|ps| + |qs|` arguments. Freshens `qs` so moving them outside
-- | the `Let` frames is capture-free while preserving exact evaluation order.
tryUncurrySaturatedLetRec
  :: Level -> NEA.NonEmptyArray (Tuple Ident NeutralExpr) -> NeutralExpr -> Maybe NeutralExpr
tryUncurrySaturatedLetRec goLvl binds recBody = case NEA.toArray binds of
  [ Tuple goIdent goVal ] -> case peel goVal of
    Abs ps body1 ->
      let
        Tuple frames inner = extractLetFrames body1
      in
        case peel inner of
          Abs qs innerBody ->
            let
              totalArity = NEA.length ps + NEA.length qs
            in
              if
                not (A.null frames)
                  && allUsesAreSaturatedCalls goLvl totalArity Set.empty goVal
                  && allUsesAreSaturatedCalls goLvl totalArity Set.empty recBody then
                let
                  base0 = max (maxLevel goVal) (maxLevel recBody) + 1
                  freshened = freshenUncurryParams base0 (NEA.toArray qs) innerBody
                  mergedParams = NEA.appendArray ps freshened.params
                  newGoVal = NeutralExpr
                    (Abs mergedParams (rewrapLetFrames frames freshened.body))
                in
                  Just
                    (NeutralExpr (LetRec goLvl (NEA.singleton (Tuple goIdent newGoVal)) recBody))
              else Nothing
          _ -> Nothing
    _ -> Nothing
  _ -> Nothing

freshenUncurryParams
  :: Int
  -> Array Binder
  -> NeutralExpr
  -> { params :: Array Binder, body :: NeutralExpr }
freshenUncurryParams base0 qsArr innerBody =
  let
    res = foldl
      ( \acc (Tuple mbId oldLvl) ->
          let
            newLvl = Level acc.next
          in
            { next: acc.next + 1
            , params: A.snoc acc.params (Tuple mbId newLvl)
            , body: renameLevel oldLvl newLvl acc.body
            }
      )
      { next: base0, params: [], body: innerBody }
      qsArr
  in
    { params: res.params, body: res.body }

-- | Pure zero-allocation atom or immutable field/constructor projection chain
-- | safe to inline into saturated partial local applications.
isPureAtomOrProj :: NeutralExpr -> Boolean
isPureAtomOrProj expr = case peel expr of
  Accessor base (GetProp _) -> isPureAtomOrProj base
  Accessor base (GetCtorField _ _ _ _ _ _) -> isPureAtomOrProj base
  _ -> isStrictAtomicPure expr

-- | Inline `let v = localFn a1..ak in body` when `localFn` is a known
-- | module-local `Abs` with arity > k, `a1..ak` are strictly atomic or pure
-- | field/ctor projections, and every reference to `v` in `body` is a call
-- | supplying at least the remaining `arity - k` arguments (so every site
-- | becomes a saturated static call with zero closure allocation).
tryInlinePartialLocalApp
  :: SimplifyCtx -> Level -> NeutralExpr -> NeutralExpr -> Maybe NeutralExpr
tryInlinePartialLocalApp ctx lvl val body =
  let
    Tuple head partialArgs = collectFlatApps val
    k = A.length partialArgs
  in
    case peel head of
      Var (Qualified (Just m) ident)
        | m == ctx.modName
        , Just arity <- Map.lookup ident ctx.localArities
        , k >= 1
        , k < arity
        , A.all isPureAtomOrProj partialArgs ->
            let
              partialFvs = foldl (\s a -> Set.union s (freeLevels a)) Set.empty partialArgs
              minExtra = arity - k
            in
              if not (hasFreeLevel lvl body) then Just body
              else if allUsesAreSaturatedCalls lvl minExtra partialFvs body then
                Just (replacePartialCalls lvl head partialArgs body)
              else Nothing
      _ -> Nothing

replacePartialCalls
  :: Level -> NeutralExpr -> Array NeutralExpr -> NeutralExpr -> NeutralExpr
replacePartialCalls target head partialArgs = go
  where
  go (NeutralExpr syntax) = case syntax of
    App fn callArgs
      | Local _ l <- peel fn
      , l == target ->
          let
            callArgs' = map go (NEA.toArray callArgs)
          in
            case NEA.fromArray (partialArgs <> callArgs') of
              Just fullArgs -> NeutralExpr (App head fullArgs)
              Nothing -> NeutralExpr (App fn (map go callArgs))
    other -> mapNonShadowed target go other
