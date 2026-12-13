-- | `Data.Lazy` force/defer lowering and single-use lazy `Let` fusion.
module Phpurs.TastPass.Simplify.Lazy
  ( tryFuseLazyLet
  , tryLowerForceDefer
  ) where

import Prelude

import Data.Array as A
import Data.Array.NonEmpty as NEA
import Data.Foldable (foldl)
import Data.Maybe (Maybe(..))
import Data.Set as Set
import Data.Tuple (Tuple(..))
import Phpurs.TastPass.Common.NeutralExpr
  ( collectFlatApps
  , extractLetFrames
  , isQualVar
  , local
  , peel
  , qualified
  , rewrapLetFrames
  )
import Phpurs.TastPass.Common.Scope (countLevelCap, freeLevels, hasFreeLevel)
import Phpurs.TastPass.Simplify.Scope
  ( SpineHooks
  , UniqueStep(..)
  , replaceUniqueOccurrence
  )
import PureScript.Backend.Optimizer.Semantics (NeutralExpr(..))
import PureScript.Backend.Optimizer.Syntax (BackendSyntax(..), Level)

tryLowerForceDefer :: NeutralExpr -> Maybe NeutralExpr
tryLowerForceDefer expr =
  let
    Tuple head allArgs = collectFlatApps expr
  in
    case isQualVar "Data.Lazy" "force" head, A.uncons allArgs of
      true, Just { head: lzArg, tail: restArgs } ->
        let
          Tuple frames innerLz = extractLetFrames lzArg
          Tuple lzHead lzArgs = collectFlatApps innerLz
        in
          case isQualVar "Data.Lazy" "defer" lzHead, lzArgs of
            true, [ thunk ] ->
              case peel thunk of
                Abs params body | [ Tuple mbId pLvl ] <- NEA.toArray params ->
                  let
                    forced =
                      if not (hasFreeLevel pLvl body) then body
                      else NeutralExpr
                        (Let mbId pLvl (NeutralExpr (Var (qualified "Data.Unit" "unit"))) body)
                    restFvs = foldl (\s a -> Set.union s (freeLevels a)) Set.empty restArgs
                    frameSafe = A.all (\f -> not (Set.member f.level restFvs)) frames
                  in
                    if not frameSafe then Nothing
                    else
                      let
                        applied = case NEA.fromArray restArgs of
                          Just neRest -> NeutralExpr (App forced neRest)
                          Nothing -> forced
                      in
                        Just (rewrapLetFrames frames applied)
                _ -> Nothing
            _, _ -> Nothing
      _, _ -> Nothing

-- | Fuse `let l = Data.Lazy.defer (\_ -> thunkBody) in body` when `l` is
-- | referenced exactly once in `body` as `Data.Lazy.force l` without crossing
-- | any non-defer lambda, `LetRec`, `EffectDefer`, or `EffectBind` (so
-- | `thunkBody` still executes at most once and at the exact same point in time).
tryFuseLazyLet :: SpineHooks -> Level -> NeutralExpr -> NeutralExpr -> Maybe NeutralExpr
tryFuseLazyLet hooks lvl val body = case matchLazyDefer val of
  Nothing -> Nothing
  Just thunkBody ->
    if countLevelCap 2 lvl body /= 1 then Nothing
    else
      let
        repFvs = freeLevels thunkBody
      in
        replaceUniqueOccurrence
          { target: lvl
          , repFvs
          , crossEffectBind: false
          , crossPureOps: true
          , crossAbs: false
          , onRebuilt: hooks.stepAncestor
          , onApp: \go expr _ _ -> matchLazyApp hooks.simplifySite lvl thunkBody repFvs go expr
          , onUncurriedApp: \_ _ -> Nothing
          }
          body

matchLazyDefer :: NeutralExpr -> Maybe NeutralExpr
matchLazyDefer e =
  let
    Tuple head args = collectFlatApps e
  in
    case isQualVar "Data.Lazy" "defer" head, args of
      true, [ thunk ] -> case peel thunk of
        Abs params inner
          | [ Tuple _ pLvl ] <- NEA.toArray params
          , not (hasFreeLevel pLvl inner) -> Just inner
        _ -> Nothing
      _, _ -> Nothing

matchLazyApp
  :: (NeutralExpr -> NeutralExpr)
  -> Level
  -> NeutralExpr
  -> Set.Set Level
  -> (NeutralExpr -> UniqueStep NeutralExpr)
  -> NeutralExpr
  -> Maybe (UniqueStep NeutralExpr)
matchLazyApp simplifySite target rep repFvs go expr =
  let
    Tuple h allArgs = collectFlatApps expr
  in
    case A.uncons allArgs of
      Just { head: firstArg, tail: restArgs }
        | isQualVar "Data.Lazy" "force" h
        , local target firstArg ->
            if A.all (not <<< hasFreeLevel target) restArgs then
              Just
                ( Replaced
                    ( case NEA.fromArray restArgs of
                        Just neRest -> simplifySite (NeutralExpr (App rep neRest))
                        Nothing -> rep
                    )
                )
            else Just Blocked
      Just { head: thunkArg, tail: [] }
        | isQualVar "Data.Lazy" "defer" h -> case peel thunkArg of
            Abs params inner | [ Tuple _ pLvl ] <- NEA.toArray params ->
              if pLvl == target then Just NotFound
              else if Set.member pLvl repFvs then
                Just (if hasFreeLevel target inner then Blocked else NotFound)
              else
                Just case go inner of
                  Replaced inner' ->
                    Replaced (NeutralExpr (App h (NEA.singleton (NeutralExpr (Abs params inner')))))
                  Blocked -> Blocked
                  NotFound -> NotFound
            _ -> Nothing
      _ -> Nothing
