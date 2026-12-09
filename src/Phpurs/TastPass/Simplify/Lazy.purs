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
import Data.Set (Set)
import Data.Set as Set
import Data.Tuple (Tuple(..))
import Phpurs.TastPass.Simplify.Scope (countLevel, freeLevels)
import Phpurs.TastPass.Simplify.Support
  ( LetFrame
  , collectFlatApps
  , isLocalLevel
  , peel
  , rewrapLetFrames
  )
import PureScript.Backend.Optimizer.CoreFn (Ident(..), ModuleName(..), Qualified(..))
import PureScript.Backend.Optimizer.Semantics (NeutralExpr(..))
import PureScript.Backend.Optimizer.Syntax
  ( BackendOperator(..)
  , BackendSyntax(..)
  , Level
  , Pair(..)
  )
import PureScript.Backend.Optimizer.Syntax as Syn

tryLowerForceDefer :: NeutralExpr -> Maybe NeutralExpr
tryLowerForceDefer expr =
  let
    Tuple head allArgs = collectFlatApps expr
  in
    case peel head, A.uncons allArgs of
      Var (Qualified (Just (ModuleName "Data.Lazy")) (Ident "force")),
      Just { head: lzArg, tail: restArgs } ->
        let
          Tuple frames innerLz = extractLetFrames lzArg
          Tuple lzHead lzArgs = collectFlatApps innerLz
        in
          case peel lzHead, lzArgs of
            Var (Qualified (Just (ModuleName "Data.Lazy")) (Ident "defer")), [ thunk ] ->
              case peel thunk of
                Abs params body | [ Tuple mbId pLvl ] <- NEA.toArray params ->
                  let
                    forced =
                      if countLevel pLvl body == 0 then body
                      else NeutralExpr
                        ( Let mbId pLvl
                            ( NeutralExpr
                                (Var (Qualified (Just (ModuleName "Data.Unit")) (Ident "unit")))
                            )
                            body
                        )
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

extractLetFrames :: NeutralExpr -> Tuple (Array LetFrame) NeutralExpr
extractLetFrames e = case peel e of
  Let ident lvl val body ->
    let
      Tuple rest inner = extractLetFrames body
    in
      Tuple (A.cons { ident, level: lvl, value: val } rest) inner
  _ -> Tuple [] e

-- | Fuse `let l = Data.Lazy.defer (\_ -> thunkBody) in body` when `l` is
-- | referenced exactly once in `body` as `Data.Lazy.force l` without crossing
-- | any non-defer lambda, `LetRec`, `EffectDefer`, or `EffectBind` (so
-- | `thunkBody` still executes at most once and at the exact same point in time).
tryFuseLazyLet :: Level -> NeutralExpr -> NeutralExpr -> Maybe NeutralExpr
tryFuseLazyLet lvl val body = case matchLazyDefer val of
  Nothing -> Nothing
  Just thunkBody ->
    if countLevel lvl body /= 1 then Nothing
    else replaceSingleForce lvl thunkBody (freeLevels thunkBody) body

matchLazyDefer :: NeutralExpr -> Maybe NeutralExpr
matchLazyDefer e =
  let
    Tuple head args = collectFlatApps e
  in
    case peel head, args of
      Var (Qualified (Just (ModuleName "Data.Lazy")) (Ident "defer")), [ thunk ] ->
        case peel thunk of
          Abs params inner
            | [ Tuple _ pLvl ] <- NEA.toArray params
            , countLevel pLvl inner == 0 -> Just inner
          _ -> Nothing
      _, _ -> Nothing

replaceSingleForce :: Level -> NeutralExpr -> Set Level -> NeutralExpr -> Maybe NeutralExpr
replaceSingleForce target rep repFvs expr@(NeutralExpr syntax) =
  if countLevel target expr == 0 then Nothing
  else case syntax of
    App fn args -> replaceForceApp target rep repFvs expr fn args
    UncurriedApp fn args ->
      if countLevel target fn == 1 && A.all (\a -> countLevel target a == 0) args then
        map (\fn' -> NeutralExpr (UncurriedApp fn' args))
          (replaceSingleForce target rep repFvs fn)
      else if countLevel target fn == 0 then
        replaceForceInArr target rep repFvs args <#> \args' -> NeutralExpr (UncurriedApp fn args')
      else Nothing
    Let ident bLvl v b ->
      if countLevel target v == 1 && countLevel target b == 0 then
        map (\v' -> NeutralExpr (Let ident bLvl v' b)) (replaceSingleForce target rep repFvs v)
      else if countLevel target v == 0 && bLvl /= target && not (Set.member bLvl repFvs) then
        map (\b' -> NeutralExpr (Let ident bLvl v b')) (replaceSingleForce target rep repFvs b)
      else Nothing
    Typed ty e -> map (\e' -> NeutralExpr (Typed ty e')) (replaceSingleForce target rep repFvs e)
    Syn.TypeApp e ty ->
      map (\e' -> NeutralExpr (Syn.TypeApp e' ty)) (replaceSingleForce target rep repFvs e)
    Accessor e acc ->
      map (\e' -> NeutralExpr (Accessor e' acc)) (replaceSingleForce target rep repFvs e)
    PrimOp (Op1 op1 e) ->
      map (\e' -> NeutralExpr (PrimOp (Op1 op1 e'))) (replaceSingleForce target rep repFvs e)
    PrimOp (Op2 op2 e1 e2) ->
      if countLevel target e1 == 1 && countLevel target e2 == 0 then
        map (\e1' -> NeutralExpr (PrimOp (Op2 op2 e1' e2)))
          (replaceSingleForce target rep repFvs e1)
      else if countLevel target e1 == 0 && countLevel target e2 == 1 then
        map (\e2' -> NeutralExpr (PrimOp (Op2 op2 e1 e2')))
          (replaceSingleForce target rep repFvs e2)
      else Nothing
    CtorSaturated qual ct tyName tag fields ->
      replaceForceInCtorFields target rep repFvs fields <#> \fs ->
        NeutralExpr (CtorSaturated qual ct tyName tag fs)
    Branch pairs def -> replaceForceBranch target rep repFvs pairs def
    _ -> Nothing

replaceForceApp
  :: Level
  -> NeutralExpr
  -> Set Level
  -> NeutralExpr
  -> NeutralExpr
  -> NEA.NonEmptyArray NeutralExpr
  -> Maybe NeutralExpr
replaceForceApp target rep repFvs expr fn args =
  let
    Tuple h allArgs = collectFlatApps expr
  in
    case peel h, A.uncons allArgs of
      Var (Qualified (Just (ModuleName "Data.Lazy")) (Ident "force")),
      Just { head: firstArg, tail: restArgs }
        | isLocalLevel target firstArg
        , A.all (\a -> countLevel target a == 0) restArgs ->
            case NEA.fromArray restArgs of
              Just neRest -> Just (NeutralExpr (App rep neRest))
              Nothing -> Just rep
      Var (Qualified (Just (ModuleName "Data.Lazy")) (Ident "defer")),
      Just { head: thunkArg, tail: [] } ->
        case peel thunkArg of
          Abs params inner
            | [ Tuple _ pLvl ] <- NEA.toArray params
            , pLvl /= target
            , not (Set.member pLvl repFvs) ->
                replaceSingleForce target rep repFvs inner <#> \inner' ->
                  NeutralExpr (App h (NEA.singleton (NeutralExpr (Abs params inner'))))
          _ -> Nothing
      _, _ ->
        if
          countLevel target fn == 1 && A.all (\a -> countLevel target a == 0) (NEA.toArray args) then
          map (\fn' -> NeutralExpr (App fn' args)) (replaceSingleForce target rep repFvs fn)
        else if countLevel target fn == 0 then
          replaceForceInArr target rep repFvs (NEA.toArray args) >>= NEA.fromArray <#> \args' ->
            NeutralExpr (App fn args')
        else Nothing

replaceForceBranch
  :: Level
  -> NeutralExpr
  -> Set Level
  -> NEA.NonEmptyArray (Pair NeutralExpr)
  -> NeutralExpr
  -> Maybe NeutralExpr
replaceForceBranch target rep repFvs pairs def =
  let
    pairsArr = NEA.toArray pairs
    inDef = countLevel target def == 1
    noneInPairs = A.all (\(Pair c b) -> countLevel target c == 0 && countLevel target b == 0)
      pairsArr
  in
    if inDef && noneInPairs then
      map (\d -> NeutralExpr (Branch pairs d)) (replaceSingleForce target rep repFvs def)
    else if not inDef then
      replaceForceInPairs target rep repFvs pairsArr >>= NEA.fromArray <#> \nePs ->
        NeutralExpr (Branch nePs def)
    else Nothing

replaceForceInArr
  :: Level -> NeutralExpr -> Set Level -> Array NeutralExpr -> Maybe (Array NeutralExpr)
replaceForceInArr target rep repFvs arr = go 0
  where
  go i
    | i >= A.length arr = Nothing
    | otherwise = case A.index arr i of
        Just el | countLevel target el == 1 ->
          replaceSingleForce target rep repFvs el >>= \el' -> A.updateAt i el' arr
        _ -> go (i + 1)

replaceForceInCtorFields
  :: Level
  -> NeutralExpr
  -> Set Level
  -> Array (Tuple String NeutralExpr)
  -> Maybe (Array (Tuple String NeutralExpr))
replaceForceInCtorFields target rep repFvs arr = go 0
  where
  go i
    | i >= A.length arr = Nothing
    | otherwise = case A.index arr i of
        Just (Tuple fName el) | countLevel target el == 1 ->
          replaceSingleForce target rep repFvs el >>= \el' -> A.updateAt i (Tuple fName el') arr
        _ -> go (i + 1)

replaceForceInPairs
  :: Level
  -> NeutralExpr
  -> Set Level
  -> Array (Pair NeutralExpr)
  -> Maybe (Array (Pair NeutralExpr))
replaceForceInPairs target rep repFvs arr = go 0
  where
  go i
    | i >= A.length arr = Nothing
    | otherwise = case A.index arr i of
        Just (Pair c b) | countLevel target c == 1 && countLevel target b == 0 ->
          replaceSingleForce target rep repFvs c >>= \c' -> A.updateAt i (Pair c' b) arr
        Just (Pair c b) | countLevel target c == 0 && countLevel target b == 1 ->
          replaceSingleForce target rep repFvs b >>= \b' -> A.updateAt i (Pair c b') arr
        _ -> go (i + 1)
