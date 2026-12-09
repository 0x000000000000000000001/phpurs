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
import Phpurs.TastPass.Simplify.Scope
  ( allUsesAreSaturatedCalls
  , countLevel
  , freeLevels
  , freshenBindersM
  , mapNonShadowed
  , maxLevel
  , renameLevel
  , traverseNonShadowed
  )
import Phpurs.TastPass.Simplify.Support
  ( LetFrame
  , SimplifyCtx
  , collectFlatApps
  , exprSize
  , isCheapPure
  , isStrictAtomicPure
  , peel
  , rewrapLetFrames
  )
import PureScript.Backend.Optimizer.CoreFn (Ident(..), ModuleName(..), Qualified(..))
import PureScript.Backend.Optimizer.Semantics (NeutralExpr(..))
import PureScript.Backend.Optimizer.Syntax (BackendSyntax(..), Level(..))

-- | Inline `let x = Data.Function.const val in body` when every use of `x` is
-- | a saturated call `x arg [rest...]` and either `x` is used once or `val` is cheap/pure.
tryInlineConstLet :: Level -> NeutralExpr -> NeutralExpr -> Maybe NeutralExpr
tryInlineConstLet lvl val body =
  let
    Tuple head args = collectFlatApps val
  in
    case peel head, args of
      Var (Qualified (Just (ModuleName "Data.Function")) (Ident "const")), [ a ] ->
        let
          uses = countLevel lvl body
          aFvs = freeLevels a
        in
          if uses == 0 then Nothing
          else if uses > 1 && not (isCheapPure a) then Nothing
          else if not (allUsesAreSaturatedCalls lvl 1 aFvs body) then Nothing
          else Just (replaceConstCalls lvl a (max (maxLevel val) (maxLevel body) + 1) body)
      _, _ -> Nothing

replaceConstCalls :: Level -> NeutralExpr -> Int -> NeutralExpr -> NeutralExpr
replaceConstCalls target aVal nextBase = go
  where
  go (NeutralExpr syntax) = case syntax of
    App fn callArgs
      | Local _ l <- peel fn
      , l == target
      , Just { head: firstArg, tail: restArgs } <- A.uncons (NEA.toArray callArgs) ->
          let
            firstArg' = go firstArg
            restArgs' = map go restArgs
            core = case NEA.fromArray restArgs' of
              Just neRest -> NeutralExpr (App aVal neRest)
              Nothing -> aVal
          in
            if isCheapPure firstArg' then core
            else NeutralExpr (Let Nothing (Level nextBase) firstArg' core)
    other -> mapNonShadowed target go other

-- | Elide pattern-guard failure thunks `let $pgfail = \_ -> failBody in body`
-- | when `$pgfail` ignores its argument, every use is a saturated call with a
-- | cheap pure argument, and `failBody` is small (or used once). Eliminates
-- | per-iteration closure allocation and unlocks TCO in guard fallback branches.
tryInlinePgFailLet :: Level -> NeutralExpr -> NeutralExpr -> Maybe NeutralExpr
tryInlinePgFailLet lvl val body = case peel val of
  Abs params failBody
    | [ Tuple _ paramLvl ] <- NEA.toArray params
    , countLevel paramLvl failBody == 0 ->
        let
          uses = countLevel lvl body
          failFvs = freeLevels failBody
        in
          if uses == 0 then Nothing
          else if uses > 1 && (uses > 3 || exprSize failBody > 45) then Nothing
          else if not (allUsesAreCheapUnaryCalls lvl failFvs body) then Nothing
          else Just (inlinePgFailCalls lvl failBody (max (maxLevel val) (maxLevel body) + 1) body)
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
            [ arg ] -> not shadowed && isCheapPure arg && go shadowed arg
            _ -> false
    Let _ l v b ->
      go shadowed v && (l == target || go (shadowed || Set.member l repFvs) b)
    EffectBind _ l v b ->
      go shadowed v && (l == target || go (shadowed || Set.member l repFvs) b)
    Abs params b ->
      let
        ps = NEA.toArray params
      in
        A.any (\(Tuple _ l) -> l == target) ps
          || go (shadowed || A.any (\(Tuple _ l) -> Set.member l repFvs) ps) b
    UncurriedAbs params b ->
      A.any (\(Tuple _ l) -> l == target) params
        || go (shadowed || A.any (\(Tuple _ l) -> Set.member l repFvs) params) b
    UncurriedEffectAbs params b ->
      A.any (\(Tuple _ l) -> l == target) params
        || go (shadowed || A.any (\(Tuple _ l) -> Set.member l repFvs) params) b
    LetRec l binds b ->
      if l == target then true
      else
        let
          sh' = shadowed || Set.member l repFvs
        in
          A.all (\(Tuple _ v) -> go sh' v) (NEA.toArray binds) && go sh' b
    other -> foldl (\acc child -> acc && go shadowed child) true other

inlinePgFailCalls :: Level -> NeutralExpr -> Int -> NeutralExpr -> NeutralExpr
inlinePgFailCalls target failBody startBase e =
  case runState (go e) startBase of
    Tuple res _ -> res
  where
  go :: NeutralExpr -> State Int NeutralExpr
  go (NeutralExpr syntax) = case syntax of
    App fn callArgs
      | Local _ l <- peel fn
      , l == target
      , [ _ ] <- NEA.toArray callArgs -> freshenBindersM failBody
    other -> traverseNonShadowed target go other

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
        Tuple frames inner = extractAllLets body1
      in
        case peel inner of
          Abs qs innerBody ->
            let
              psArr = NEA.toArray ps
              qsArr = NEA.toArray qs
              totalArity = A.length psArr + A.length qsArr
            in
              if
                not (A.null frames)
                  && allUsesAreSaturatedCalls goLvl totalArity Set.empty goVal
                  && allUsesAreSaturatedCalls goLvl totalArity Set.empty recBody then
                let
                  base0 = max (maxLevel goVal) (maxLevel recBody) + 1
                  freshened = freshenUncurryParams base0 qsArr innerBody
                in
                  case NEA.fromArray (psArr <> freshened.params) of
                    Just mergedParams ->
                      let
                        newGoVal = NeutralExpr
                          (Abs mergedParams (rewrapLetFrames frames freshened.body))
                      in
                        Just
                          ( NeutralExpr
                              (LetRec goLvl (NEA.singleton (Tuple goIdent newGoVal)) recBody)
                          )
                    Nothing -> Nothing
              else Nothing
          _ -> Nothing
    _ -> Nothing
  _ -> Nothing

extractAllLets :: NeutralExpr -> Tuple (Array LetFrame) NeutralExpr
extractAllLets e = case peel e of
  Let id l v b ->
    let
      Tuple rest inn = extractAllLets b
    in
      Tuple (A.cons { ident: id, level: l, value: v } rest) inn
  _ -> Tuple [] e

freshenUncurryParams
  :: Int
  -> Array (Tuple (Maybe Ident) Level)
  -> NeutralExpr
  -> { next :: Int, params :: Array (Tuple (Maybe Ident) Level), body :: NeutralExpr }
freshenUncurryParams base0 qsArr innerBody =
  foldl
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

-- | Inline `let v = localFn a1..ak in body` when `localFn` is a known
-- | module-local `Abs` with arity > k, `a1..ak` are strictly atomic & pure,
-- | and every reference to `v` in `body` is a call supplying at least the
-- | remaining `arity - k` arguments (so every site becomes a saturated static
-- | call with zero closure allocation and zero duplicated work).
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
        , A.all isStrictAtomicPure partialArgs ->
            let
              partialFvs = foldl (\s a -> Set.union s (freeLevels a)) Set.empty partialArgs
              minExtra = arity - k
            in
              if countLevel lvl body == 0 then Just body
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
