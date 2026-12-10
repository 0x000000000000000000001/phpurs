-- | Single-use `Let`-bound lambda and pure partial constructor inlining in
-- | direct call position. Safely crosses `EffectBind` / `EffectPure` because
-- | admitted values (`Abs`, `UncurriedAbs`, pure partial ctors) have no effects.
module Phpurs.TastPass.Simplify.SingleCall (tryInlineSingleCallLet) where

import Prelude

import Data.Array as A
import Data.Array.NonEmpty as NEA
import Data.Maybe (Maybe(..))
import Data.Tuple (Tuple(..))
import Phpurs.TastPass.Common.Names (isUpperStart)
import Phpurs.TastPass.Common.NeutralExpr (collectFlatApps, local, peel)
import Phpurs.TastPass.Common.Scope (countLevel, freeLevels)
import Phpurs.TastPass.Simplify.Scope (UniqueStep(..), hasFreeLevel, replaceUniqueOccurrence)
import PureScript.Backend.Optimizer.CoreFn (Ident(..), Literal(..), Qualified(..))
import PureScript.Backend.Optimizer.Semantics (NeutralExpr(..))
import PureScript.Backend.Optimizer.Syntax (BackendAccessor(..), BackendSyntax(..), Level)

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
    else
      replaceUniqueOccurrence
        { target: lvl
        , repFvs: freeLevels val
        , crossEffectBind: true
        , crossPureOps: false
        , onApp: \_ _ fn args ->
            if local lvl fn then
              Just
                ( if A.all (not <<< hasFreeLevel lvl) (NEA.toArray args) then
                    Replaced (NeutralExpr (App val args))
                  else Blocked
                )
            else Nothing
        , onUncurriedApp: \fn args ->
            if local lvl fn then
              Just
                ( if A.all (not <<< hasFreeLevel lvl) args then
                    Replaced (NeutralExpr (UncurriedApp val args))
                  else Blocked
                )
            else Nothing
        }
        body

isPurePartialCtor :: NeutralExpr -> Boolean
isPurePartialCtor e =
  let
    Tuple head args = collectFlatApps e
  in
    case peel head of
      Var (Qualified _ (Ident name)) | isUpperStart name ->
        A.all isPureCtorArg args
      _ -> false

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
