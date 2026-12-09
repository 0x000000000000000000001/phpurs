-- | Single-use `Let`-bound lambda and pure partial constructor inlining in
-- | direct call position.
module Phpurs.TastPass.Simplify.SingleCall (tryInlineSingleCallLet) where

import Prelude

import Data.Array as A
import Data.Array.NonEmpty as NEA
import Data.Maybe (Maybe(..))
import Data.Set (Set)
import Data.Set as Set
import Data.String.CodeUnits as SCU
import Data.Tuple (Tuple(..))
import Phpurs.TastPass.Simplify.Scope (countLevel, freeLevels)
import Phpurs.TastPass.Simplify.Support (collectFlatApps, peel)
import PureScript.Backend.Optimizer.CoreFn (Ident(..), Literal(..), Qualified(..))
import PureScript.Backend.Optimizer.Semantics (NeutralExpr(..))
import PureScript.Backend.Optimizer.Syntax (BackendAccessor(..), BackendSyntax(..), Level, Pair(..))
import PureScript.Backend.Optimizer.Syntax as Syn

-- | Inline a `Let`-bound lambda (`Abs` or `UncurriedAbs`) or pure partial
-- | data constructor application when it is referenced exactly once in direct
-- | call position outside any nested lambda/LetRec and free of variable capture.
tryInlineSingleCallLet :: Level -> NeutralExpr -> NeutralExpr -> Maybe NeutralExpr
tryInlineSingleCallLet lvl val body = case peel val of
  Abs _ _ -> inlineIfSafe
  UncurriedAbs _ _ -> inlineIfSafe
  App _ _ | isPurePartialCtor val -> inlineIfSafe
  _ -> Nothing
  where
  inlineIfSafe =
    if countLevel lvl body /= 1 then Nothing
    else replaceSingleCall lvl val (freeLevels val) body

isPurePartialCtor :: NeutralExpr -> Boolean
isPurePartialCtor e =
  let
    Tuple head args = collectFlatApps e
  in
    case peel head of
      Var (Qualified _ (Ident name)) | startsWithAsciiUpper name ->
        A.all isPureCtorArg args
      _ -> false

startsWithAsciiUpper :: String -> Boolean
startsWithAsciiUpper s = case SCU.charAt 0 s of
  Just c -> c >= 'A' && c <= 'Z'
  Nothing -> false

isPureCtorArg :: NeutralExpr -> Boolean
isPureCtorArg e = case peel e of
  Local _ _ -> true
  Lit (LitInt _) -> true
  Lit (LitNumber _) -> true
  Lit (LitString _) -> true
  Lit (LitChar _) -> true
  Lit (LitBoolean _) -> true
  Accessor t (GetCtorField _ _ _ _ _ _) -> case peel t of
    Local _ _ -> true
    _ -> false
  Accessor t (GetProp _) -> case peel t of
    Local _ _ -> true
    _ -> false
  _ -> false

replaceSingleCall :: Level -> NeutralExpr -> Set Level -> NeutralExpr -> Maybe NeutralExpr
replaceSingleCall target replacement repFvs expr@(NeutralExpr syntax) =
  if countLevel target expr == 0 then Nothing
  else case syntax of
    App fn args -> replaceSingleCallApp target replacement repFvs fn args
    UncurriedApp fn args -> replaceSingleCallUncurriedApp target replacement repFvs fn args
    Let ident bLvl val' body' ->
      if countLevel target val' == 1 && countLevel target body' == 0 then
        map (\v -> NeutralExpr (Let ident bLvl v body'))
          (replaceSingleCall target replacement repFvs val')
      else if countLevel target val' == 0 && bLvl /= target && not (Set.member bLvl repFvs) then
        map (\b -> NeutralExpr (Let ident bLvl val' b))
          (replaceSingleCall target replacement repFvs body')
      else Nothing
    EffectBind ident bLvl val' body' ->
      if countLevel target val' == 1 && countLevel target body' == 0 then
        map (\v -> NeutralExpr (EffectBind ident bLvl v body'))
          (replaceSingleCall target replacement repFvs val')
      else if countLevel target val' == 0 && bLvl /= target && not (Set.member bLvl repFvs) then
        map (\b -> NeutralExpr (EffectBind ident bLvl val' b))
          (replaceSingleCall target replacement repFvs body')
      else Nothing
    EffectPure e ->
      map (\e' -> NeutralExpr (EffectPure e')) (replaceSingleCall target replacement repFvs e)
    Typed ty e ->
      map (\e' -> NeutralExpr (Typed ty e')) (replaceSingleCall target replacement repFvs e)
    Syn.TypeApp e ty ->
      map (\e' -> NeutralExpr (Syn.TypeApp e' ty)) (replaceSingleCall target replacement repFvs e)
    CtorSaturated qual ct tyName tag fields ->
      replaceSingleInCtorFields target replacement repFvs fields <#> \fs ->
        NeutralExpr (CtorSaturated qual ct tyName tag fs)
    Branch pairs def -> replaceSingleCallBranch target replacement repFvs pairs def
    _ -> Nothing

isTargetLevel :: Level -> NeutralExpr -> Boolean
isTargetLevel target e = case peel e of
  Local _ l -> l == target
  _ -> false

replaceSingleCallApp
  :: Level
  -> NeutralExpr
  -> Set Level
  -> NeutralExpr
  -> NEA.NonEmptyArray NeutralExpr
  -> Maybe NeutralExpr
replaceSingleCallApp target replacement repFvs fn args =
  if isTargetLevel target fn && A.all (\a -> countLevel target a == 0) (NEA.toArray args) then
    Just (NeutralExpr (App replacement args))
  else if countLevel target fn == 1 && A.all (\a -> countLevel target a == 0) (NEA.toArray args) then
    map (\fn' -> NeutralExpr (App fn' args)) (replaceSingleCall target replacement repFvs fn)
  else if countLevel target fn == 0 then
    map (\args' -> NeutralExpr (App fn args'))
      (replaceSingleInArray target replacement repFvs (NEA.toArray args) >>= NEA.fromArray)
  else Nothing

replaceSingleCallUncurriedApp
  :: Level -> NeutralExpr -> Set Level -> NeutralExpr -> Array NeutralExpr -> Maybe NeutralExpr
replaceSingleCallUncurriedApp target replacement repFvs fn args =
  if isTargetLevel target fn && A.all (\a -> countLevel target a == 0) args then
    Just (NeutralExpr (UncurriedApp replacement args))
  else if countLevel target fn == 1 && A.all (\a -> countLevel target a == 0) args then
    map (\fn' -> NeutralExpr (UncurriedApp fn' args))
      (replaceSingleCall target replacement repFvs fn)
  else if countLevel target fn == 0 then
    map (\args' -> NeutralExpr (UncurriedApp fn args'))
      (replaceSingleInArray target replacement repFvs args)
  else Nothing

replaceSingleCallBranch
  :: Level
  -> NeutralExpr
  -> Set Level
  -> NEA.NonEmptyArray (Pair NeutralExpr)
  -> NeutralExpr
  -> Maybe NeutralExpr
replaceSingleCallBranch target replacement repFvs pairs def =
  let
    pairsArr = NEA.toArray pairs
    inDef = countLevel target def == 1
    inPairs = A.all (\(Pair c b) -> countLevel target c == 0 && countLevel target b == 0) pairsArr
  in
    if inDef && inPairs then
      map (\d -> NeutralExpr (Branch pairs d)) (replaceSingleCall target replacement repFvs def)
    else if not inDef then
      replaceSingleInPairs target replacement repFvs pairsArr >>= \ps ->
        NEA.fromArray ps <#> \nePs -> NeutralExpr (Branch nePs def)
    else Nothing

replaceSingleInArray
  :: Level -> NeutralExpr -> Set Level -> Array NeutralExpr -> Maybe (Array NeutralExpr)
replaceSingleInArray target replacement repFvs arr = go 0
  where
  go i
    | i >= A.length arr = Nothing
    | otherwise = case A.index arr i of
        Just el | countLevel target el == 1 ->
          replaceSingleCall target replacement repFvs el >>= \el' -> A.updateAt i el' arr
        _ -> go (i + 1)

replaceSingleInCtorFields
  :: Level
  -> NeutralExpr
  -> Set Level
  -> Array (Tuple String NeutralExpr)
  -> Maybe (Array (Tuple String NeutralExpr))
replaceSingleInCtorFields target replacement repFvs arr = go 0
  where
  go i
    | i >= A.length arr = Nothing
    | otherwise = case A.index arr i of
        Just (Tuple fName el) | countLevel target el == 1 ->
          replaceSingleCall target replacement repFvs el >>= \el' ->
            A.updateAt i (Tuple fName el') arr
        _ -> go (i + 1)

replaceSingleInPairs
  :: Level
  -> NeutralExpr
  -> Set Level
  -> Array (Pair NeutralExpr)
  -> Maybe (Array (Pair NeutralExpr))
replaceSingleInPairs target replacement repFvs arr = go 0
  where
  go i
    | i >= A.length arr = Nothing
    | otherwise = case A.index arr i of
        Just (Pair c b) | countLevel target c == 1 && countLevel target b == 0 ->
          replaceSingleCall target replacement repFvs c >>= \c' -> A.updateAt i (Pair c' b) arr
        Just (Pair c b) | countLevel target c == 0 && countLevel target b == 1 ->
          replaceSingleCall target replacement repFvs b >>= \b' -> A.updateAt i (Pair c b') arr
        _ -> go (i + 1)
