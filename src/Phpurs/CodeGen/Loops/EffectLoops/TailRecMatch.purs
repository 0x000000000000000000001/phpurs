-- | Structural recognizer for inlined `Effect` and `ST` `tailRecM` loops
-- | (`untilE` / `ST.while` with a `Ref` holding `Step`), covering both direct
-- | step-function calls and PBO beta-reduced step bodies.
module Phpurs.CodeGen.Loops.EffectLoops.TailRecMatch
  ( DoneCont(..)
  , InlinedTailRecMatch
  , matchInlinedTailRecCore
  , matchTailRecCore
  ) where

import Prelude

import Data.Array.NonEmpty as NEA
import Data.Maybe (Maybe(..))
import Data.Tuple (Tuple(..), snd)
import Phpurs.CodeGen.Loops.Common
  ( countTcoLevel
  , flattenAnyCall
  , isCtorField0
  , isCtorTag
  , isLocalTco
  , isQualified
  , peelTco
  )
import Phpurs.CodeGen.Loops.EffectLoops.Support
  ( isBoolLit
  , isFailTco
  , matchSingleArgCall
  , peelLocalAlias
  , sameStepFn
  , unwrapDefer
  )
import PureScript.Backend.Optimizer.Codegen.Tco (TcoExpr)
import PureScript.Backend.Optimizer.CoreFn (Ident)
import PureScript.Backend.Optimizer.Syntax (BackendEffect(..), BackendSyntax(..), Level, Pair(..))

data DoneCont
  = DoneEnd
  | DoneLet (Maybe Ident) Level TcoExpr
  | DoneRaw (Maybe Ident) Level TcoExpr

type TailRecMatch =
  { stepFn :: TcoExpr
  , initArg :: TcoExpr
  , doneCont :: DoneCont
  }

type InlinedTailRecMatch =
  { initStep :: TcoExpr
  , param :: Maybe { id :: Maybe Ident, lvl :: Level }
  , loopStep :: TcoExpr
  , doneCont :: DoneCont
  }

type RefTailRecSkeleton =
  { rLvl :: Level
  , initExpr :: TcoExpr
  , loopCurLvl :: Level
  , loopRawStep :: TcoExpr
  , doneCont :: DoneCont
  }

-- | Recognize an inlined `Effect`/`ST` `tailRecM` core calling a shared `stepFn`
-- | on both the initial seed and each `Loop` iteration (optionally constrained
-- | to local `mbStepLvl`).
matchTailRecCore :: Maybe Level -> TcoExpr -> Maybe TailRecMatch
matchTailRecCore mbStepLvl expr = do
  sk <- matchRefTailRecSkeleton expr
  Tuple stepFn1 initArg <- matchSingleArgCall sk.initExpr
  case mbStepLvl of
    Just expectedLvl | not (isLocalTco expectedLvl stepFn1) -> Nothing
    _ -> pure unit
  Tuple stepFn2 loopArg <- matchSingleArgCall sk.loopRawStep
  if
    sameStepFn stepFn1 stepFn2 && isCtorField0 "Control.Monad.Rec.Class" "Loop" sk.loopCurLvl
      loopArg then
    Just { stepFn: stepFn1, initArg, doneCont: sk.doneCont }
  else Nothing

-- | Recognize an `Effect`/`ST` `tailRecM` core whose `step` lambda has already
-- | been beta-reduced by PBO into both the initial binding and the `Loop` arm.
matchInlinedTailRecCore :: TcoExpr -> Maybe InlinedTailRecMatch
matchInlinedTailRecCore expr = do
  sk <- matchRefTailRecSkeleton expr
  { param, loopStep } <- extractInlinedStep sk.rLvl sk.loopCurLvl sk.loopRawStep
  Just { initStep: sk.initExpr, param, loopStep, doneCont: sk.doneCont }

matchRefTailRecSkeleton :: TcoExpr -> Maybe RefTailRecSkeleton
matchRefTailRecSkeleton expr = case peelTco expr of
  EffectBind _ v0Lvl initExpr afterInit -> case peelTco afterInit of
    EffectBind _ rLvl refNewExpr afterNew -> do
      case peelTco refNewExpr of
        PrimEffect (EffectRefNew v0Ref) | isLocalTco v0Lvl v0Ref -> pure unit
        _ -> Nothing
      if countTcoLevel v0Lvl afterNew /= 0 then Nothing else pure unit
      matchAfterRef rLvl initExpr afterNew
    _ -> Nothing
  _ -> Nothing

matchAfterRef :: Level -> TcoExpr -> TcoExpr -> Maybe RefTailRecSkeleton
matchAfterRef rLvl initExpr afterNew = case peelTco afterNew of
  EffectBind _ _ loopCall afterLoop -> case peelTco afterLoop of
    EffectBind finalId finalLvl refReadExpr cont -> do
      case peelTco refReadExpr of
        PrimEffect (EffectRefRead rRef) | isLocalTco rLvl rRef -> pure unit
        _ -> Nothing
      if countTcoLevel rLvl cont /= 0 then Nothing else pure unit
      { loopCurLvl, loopRawStep } <- matchLoopCall rLvl loopCall
      Just
        { rLvl
        , initExpr
        , loopCurLvl
        , loopRawStep
        , doneCont: classifyDoneCont finalId finalLvl cont
        }
    _ -> Nothing
  _ -> Nothing

matchLoopCall :: Level -> TcoExpr -> Maybe { loopCurLvl :: Level, loopRawStep :: TcoExpr }
matchLoopCall rLvl loopCall = case flattenAnyCall loopCall of
  Tuple head [ body ] | isQualified "Effect" "untilE" head ->
    matchLoopBody rLvl true (snd (unwrapDefer body))
  Tuple head [ condBody, loopBody ]
    | isQualified "Control.Monad.ST.Internal" "while" head ->
        if matchStWhileCond rLvl (snd (unwrapDefer condBody)) then
          matchLoopBody rLvl false (snd (unwrapDefer loopBody))
        else Nothing
  _ -> Nothing

matchStWhileCond :: Level -> TcoExpr -> Boolean
matchStWhileCond rLvl condBody = case peelTco condBody of
  EffectBind _ sLvl refReadExpr rest -> case peelTco refReadExpr of
    PrimEffect (EffectRefRead rRef) | isLocalTco rLvl rRef ->
      let
        Tuple targetLvl inner = peelLocalAlias sLvl rest
      in
        case peelTco inner of
          EffectPure checkExpr ->
            let
              Tuple targetLvl2 checkInner = peelLocalAlias targetLvl checkExpr
            in
              isCtorTag "Control.Monad.Rec.Class" "Loop" targetLvl2 checkInner
          _ -> false
    _ -> false
  _ -> false

matchLoopBody
  :: Level -> Boolean -> TcoExpr -> Maybe { loopCurLvl :: Level, loopRawStep :: TcoExpr }
matchLoopBody rLvl isUntil body = case peelTco body of
  EffectBind _ curLvl refReadExpr branchExpr -> case peelTco refReadExpr of
    PrimEffect (EffectRefRead rRef) | isLocalTco rLvl rRef ->
      matchStepBranch rLvl curLvl isUntil branchExpr
    _ -> Nothing
  _ -> Nothing

matchStepBranch
  :: Level -> Level -> Boolean -> TcoExpr -> Maybe { loopCurLvl :: Level, loopRawStep :: TcoExpr }
matchStepBranch rLvl curLvl isUntil branchExpr =
  let
    Tuple targetLvl inner = peelLocalAlias curLvl branchExpr
  in
    case peelTco inner of
      Branch pairs def | isFailTco def -> case NEA.toArray pairs of
        [ Pair c1 b1, Pair c2 b2 ]
          | isCtorTag "Control.Monad.Rec.Class" "Loop" targetLvl c1
          , isCtorTag "Control.Monad.Rec.Class" "Done" targetLvl c2
          , matchDoneArm isUntil b2 -> do
              loopRawStep <- matchLoopArmWrite rLvl isUntil b1
              Just { loopCurLvl: targetLvl, loopRawStep }
        _ -> Nothing
      _ -> Nothing

matchLoopArmWrite :: Level -> Boolean -> TcoExpr -> Maybe TcoExpr
matchLoopArmWrite rLvl isUntil arm = case peelTco arm of
  EffectBind _ eLvl rawStep afterCall -> case peelTco afterCall of
    EffectBind _ _ writeExpr retExpr -> case peelTco writeExpr of
      PrimEffect (EffectRefWrite rRef eRef)
        | isLocalTco rLvl rRef && isLocalTco eLvl eRef ->
            case peelTco retExpr of
              EffectPure retVal | not isUntil || isBoolLit false retVal -> Just rawStep
              _ -> Nothing
      _ -> Nothing
    _ -> Nothing
  _ -> Nothing

matchDoneArm :: Boolean -> TcoExpr -> Boolean
matchDoneArm isUntil arm = case peelTco arm of
  EffectPure retVal -> not isUntil || isBoolLit true retVal
  _ -> false

classifyDoneCont :: Maybe Ident -> Level -> TcoExpr -> DoneCont
classifyDoneCont finalId finalLvl cont = case peelTco cont of
  EffectPure inner | isExtractDone finalLvl inner -> DoneEnd
  Let bindId bindLvl val rest
    | isExtractDone finalLvl val && countTcoLevel finalLvl rest == 0 ->
        DoneLet bindId bindLvl rest
  _ -> DoneRaw finalId finalLvl cont

isExtractDone :: Level -> TcoExpr -> Boolean
isExtractDone finalLvl expr =
  let
    Tuple targetLvl inner = peelLocalAlias finalLvl expr
  in
    case peelTco inner of
      Branch pairs def | isFailTco def -> case NEA.toArray pairs of
        [ Pair cond body ] ->
          isCtorTag "Control.Monad.Rec.Class" "Done" targetLvl cond
            && isCtorField0 "Control.Monad.Rec.Class" "Done" targetLvl body
        _ -> false
      _ -> false

extractInlinedStep
  :: Level
  -> Level
  -> TcoExpr
  -> Maybe { param :: Maybe { id :: Maybe Ident, lvl :: Level }, loopStep :: TcoExpr }
extractInlinedStep rLvl curLvl rawStep =
  let
    unwrapped = snd (unwrapDefer rawStep)
  in
    case peelTco unwrapped of
      Let pId pLvl val body
        | isCtorField0 "Control.Monad.Rec.Class" "Loop" curLvl val
        , countTcoLevel curLvl body == 0
        , countTcoLevel rLvl body == 0 ->
            Just { param: Just { id: pId, lvl: pLvl }, loopStep: body }
      _
        | countTcoLevel curLvl unwrapped == 0
        , countTcoLevel rLvl unwrapped == 0 ->
            Just { param: Nothing, loopStep: unwrapped }
      _ -> Nothing
