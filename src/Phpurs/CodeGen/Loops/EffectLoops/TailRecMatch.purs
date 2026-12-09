-- | Structural recognizer for inlined `Effect` and `ST` `tailRecM` loops
-- | (`untilE` / `ST.while` with a `Ref` holding `Step`).
module Phpurs.CodeGen.Loops.EffectLoops.TailRecMatch
  ( DoneCont(..)
  , InlinedTailRecMatch
  , TailRecMatch
  , matchInlinedTailRecCore
  , matchTailRecCore
  ) where

import Prelude

import Data.Array.NonEmpty as NEA
import Data.Maybe (Maybe(..))
import Data.Tuple (Tuple(..))
import Phpurs.CodeGen.Loops.Common (countTcoLevel, flattenAnyCall, isLocalTco, peelTco)
import Phpurs.CodeGen.Loops.EffectLoops.Support
  ( isBoolLit
  , isFailTco
  , isStepTagCheck
  , isStepValue0
  , matchSingleArgCall
  , peelLocalAlias
  , sameStepFn
  , unwrapDefer
  )
import PureScript.Backend.Optimizer.Codegen.Tco (TcoExpr)
import PureScript.Backend.Optimizer.CoreFn (Ident(..), ModuleName(..), Qualified(..))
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

matchTailRecCore :: Maybe Level -> TcoExpr -> Maybe TailRecMatch
matchTailRecCore mbStepLvl expr = case peelTco expr of
  EffectBind _ v0Lvl initCall afterInit -> do
    Tuple stepFn1 initArg <- matchSingleArgCall initCall
    case mbStepLvl of
      Just expectedLvl ->
        if isLocalTco expectedLvl stepFn1 then pure unit else Nothing
      Nothing -> pure unit
    case peelTco afterInit of
      EffectBind _ rLvl refNewExpr afterNew -> do
        case peelTco refNewExpr of
          PrimEffect (EffectRefNew v0Ref) | isLocalTco v0Lvl v0Ref -> pure unit
          _ -> Nothing
        if countTcoLevel v0Lvl afterNew /= 0 then Nothing else pure unit
        matchTailRecAfterRef rLvl stepFn1 initArg afterNew
      _ -> Nothing
  _ -> Nothing

matchTailRecAfterRef :: Level -> TcoExpr -> TcoExpr -> TcoExpr -> Maybe TailRecMatch
matchTailRecAfterRef rLvl stepFn1 initArg afterNew = case peelTco afterNew of
  EffectBind _ _ loopCall afterLoop -> case peelTco afterLoop of
    EffectBind finalId finalLvl refReadExpr cont -> do
      case peelTco refReadExpr of
        PrimEffect (EffectRefRead rRef) | isLocalTco rLvl rRef -> pure unit
        _ -> Nothing
      if countTcoLevel rLvl cont /= 0 then Nothing else pure unit
      if matchTailRecLoop rLvl stepFn1 loopCall then
        Just
          { stepFn: stepFn1
          , initArg
          , doneCont: classifyDoneCont finalId finalLvl cont
          }
      else Nothing
    _ -> Nothing
  _ -> Nothing

matchTailRecLoop :: Level -> TcoExpr -> TcoExpr -> Boolean
matchTailRecLoop rLvl stepFn1 loopCall =
  let
    Tuple head args = flattenAnyCall loopCall
  in
    case peelTco head, args of
      Var (Qualified (Just (ModuleName "Effect")) (Ident "untilE")), [ body ] ->
        matchUntilLoopBody rLvl stepFn1 (sndDefer body)
      Var (Qualified (Just (ModuleName "Control.Monad.ST.Internal")) (Ident "while")),
      [ condBody, loopBody ] ->
        matchStWhileCond rLvl (sndDefer condBody) && matchStWhileBody rLvl stepFn1
          (sndDefer loopBody)
      _, _ -> false
  where
  sndDefer e = case unwrapDefer e of
    Tuple _ inner -> inner

matchUntilLoopBody :: Level -> TcoExpr -> TcoExpr -> Boolean
matchUntilLoopBody rLvl stepFn1 body = case peelTco body of
  EffectBind _ curLvl refReadExpr branchExpr ->
    case peelTco refReadExpr of
      PrimEffect (EffectRefRead rRef) | isLocalTco rLvl rRef ->
        matchStepBranch rLvl stepFn1 curLvl true branchExpr
      _ -> false
  _ -> false

matchStWhileCond :: Level -> TcoExpr -> Boolean
matchStWhileCond rLvl condBody = case peelTco condBody of
  EffectBind _ sLvl refReadExpr rest ->
    case peelTco refReadExpr of
      PrimEffect (EffectRefRead rRef) | isLocalTco rLvl rRef ->
        let
          Tuple targetLvl inner = peelLocalAlias sLvl rest
        in
          case peelTco inner of
            EffectPure checkExpr ->
              let
                Tuple targetLvl2 checkInner = peelLocalAlias targetLvl checkExpr
              in
                isStepTagCheck "Loop" targetLvl2 checkInner
            _ -> false
      _ -> false
  _ -> false

matchStWhileBody :: Level -> TcoExpr -> TcoExpr -> Boolean
matchStWhileBody rLvl stepFn1 body = case peelTco body of
  EffectBind _ curLvl refReadExpr branchExpr ->
    case peelTco refReadExpr of
      PrimEffect (EffectRefRead rRef) | isLocalTco rLvl rRef ->
        matchStepBranch rLvl stepFn1 curLvl false branchExpr
      _ -> false
  _ -> false

matchStepBranch :: Level -> TcoExpr -> Level -> Boolean -> TcoExpr -> Boolean
matchStepBranch rLvl stepFn1 curLvl isUntil branchExpr =
  let
    Tuple targetLvl inner = peelLocalAlias curLvl branchExpr
  in
    case peelTco inner of
      Branch pairs def | isFailTco def -> case NEA.toArray pairs of
        [ Pair c1 b1, Pair c2 b2 ] ->
          isStepTagCheck "Loop" targetLvl c1
            && isStepTagCheck "Done" targetLvl c2
            && matchLoopArm rLvl stepFn1 targetLvl isUntil b1
            && matchDoneArm isUntil b2
        _ -> false
      _ -> false

matchLoopArm :: Level -> TcoExpr -> Level -> Boolean -> TcoExpr -> Boolean
matchLoopArm rLvl stepFn1 curLvl isUntil arm = case peelTco arm of
  EffectBind _ eLvl stepCall afterCall ->
    case matchSingleArgCall stepCall of
      Just (Tuple stepFn2 loopArg)
        | sameStepFn stepFn1 stepFn2 && isStepValue0 "Loop" curLvl loopArg ->
            case peelTco afterCall of
              EffectBind _ _ writeExpr retExpr ->
                case peelTco writeExpr of
                  PrimEffect (EffectRefWrite rRef eRef)
                    | isLocalTco rLvl rRef && isLocalTco eLvl eRef ->
                        case peelTco retExpr of
                          EffectPure retVal ->
                            if isUntil then isBoolLit false retVal else true
                          _ -> false
                  _ -> false
              _ -> false
      _ -> false
  _ -> false

matchDoneArm :: Boolean -> TcoExpr -> Boolean
matchDoneArm isUntil arm = case peelTco arm of
  EffectPure retVal -> if isUntil then isBoolLit true retVal else true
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
          isStepTagCheck "Done" targetLvl cond && isStepValue0 "Done" targetLvl body
        _ -> false
      _ -> false

-- | Recognize an `Effect`/`ST` `tailRecM` core whose `step` lambda has already
-- | been beta-reduced by PBO into both the initial binding and the `Loop` arm.
matchInlinedTailRecCore :: TcoExpr -> Maybe InlinedTailRecMatch
matchInlinedTailRecCore expr = case peelTco expr of
  EffectBind _ v0Lvl initStep afterInit -> case peelTco afterInit of
    EffectBind _ rLvl refNewExpr afterNew -> do
      case peelTco refNewExpr of
        PrimEffect (EffectRefNew v0Ref) | isLocalTco v0Lvl v0Ref -> pure unit
        _ -> Nothing
      if countTcoLevel v0Lvl afterNew /= 0 then Nothing else pure unit
      matchInlinedAfterRef rLvl initStep afterNew
    _ -> Nothing
  _ -> Nothing

matchInlinedAfterRef :: Level -> TcoExpr -> TcoExpr -> Maybe InlinedTailRecMatch
matchInlinedAfterRef rLvl initStep afterNew = case peelTco afterNew of
  EffectBind _ _ loopCall afterLoop -> case peelTco afterLoop of
    EffectBind finalId finalLvl refReadExpr cont -> do
      case peelTco refReadExpr of
        PrimEffect (EffectRefRead rRef) | isLocalTco rLvl rRef -> pure unit
        _ -> Nothing
      if countTcoLevel rLvl cont /= 0 then Nothing else pure unit
      { param, loopStep } <- matchInlinedLoop rLvl loopCall
      Just
        { initStep
        , param
        , loopStep
        , doneCont: classifyDoneCont finalId finalLvl cont
        }
    _ -> Nothing
  _ -> Nothing

matchInlinedLoop
  :: Level
  -> TcoExpr
  -> Maybe { param :: Maybe { id :: Maybe Ident, lvl :: Level }, loopStep :: TcoExpr }
matchInlinedLoop rLvl loopCall =
  let
    Tuple head args = flattenAnyCall loopCall
  in
    case peelTco head, args of
      Var (Qualified (Just (ModuleName "Effect")) (Ident "untilE")), [ body ] ->
        matchInlinedBody rLvl true (sndDefer body)
      Var (Qualified (Just (ModuleName "Control.Monad.ST.Internal")) (Ident "while")),
      [ condBody, loopBody ] ->
        if matchStWhileCond rLvl (sndDefer condBody) then
          matchInlinedBody rLvl false (sndDefer loopBody)
        else Nothing
      _, _ -> Nothing
  where
  sndDefer e = case unwrapDefer e of
    Tuple _ inner -> inner

matchInlinedBody
  :: Level
  -> Boolean
  -> TcoExpr
  -> Maybe { param :: Maybe { id :: Maybe Ident, lvl :: Level }, loopStep :: TcoExpr }
matchInlinedBody rLvl isUntil body = case peelTco body of
  EffectBind _ curLvl refReadExpr branchExpr ->
    case peelTco refReadExpr of
      PrimEffect (EffectRefRead rRef) | isLocalTco rLvl rRef ->
        matchInlinedStepBranch rLvl curLvl isUntil branchExpr
      _ -> Nothing
  _ -> Nothing

matchInlinedStepBranch
  :: Level
  -> Level
  -> Boolean
  -> TcoExpr
  -> Maybe { param :: Maybe { id :: Maybe Ident, lvl :: Level }, loopStep :: TcoExpr }
matchInlinedStepBranch rLvl curLvl isUntil branchExpr =
  let
    Tuple targetLvl inner = peelLocalAlias curLvl branchExpr
  in
    case peelTco inner of
      Branch pairs def | isFailTco def -> case NEA.toArray pairs of
        [ Pair c1 b1, Pair c2 b2 ]
          | isStepTagCheck "Loop" targetLvl c1
          , isStepTagCheck "Done" targetLvl c2
          , matchDoneArm isUntil b2 ->
              matchInlinedLoopArm rLvl targetLvl isUntil b1
        _ -> Nothing
      _ -> Nothing

matchInlinedLoopArm
  :: Level
  -> Level
  -> Boolean
  -> TcoExpr
  -> Maybe { param :: Maybe { id :: Maybe Ident, lvl :: Level }, loopStep :: TcoExpr }
matchInlinedLoopArm rLvl curLvl isUntil arm = case peelTco arm of
  EffectBind _ eLvl rawStep afterCall -> case peelTco afterCall of
    EffectBind _ _ writeExpr retExpr -> case peelTco writeExpr of
      PrimEffect (EffectRefWrite rRef eRef)
        | isLocalTco rLvl rRef && isLocalTco eLvl eRef ->
            case peelTco retExpr of
              EffectPure retVal | not isUntil || isBoolLit false retVal ->
                extractInlinedStep rLvl curLvl rawStep
              _ -> Nothing
      _ -> Nothing
    _ -> Nothing
  _ -> Nothing

extractInlinedStep
  :: Level
  -> Level
  -> TcoExpr
  -> Maybe { param :: Maybe { id :: Maybe Ident, lvl :: Level }, loopStep :: TcoExpr }
extractInlinedStep rLvl curLvl rawStep =
  let
    Tuple _ unwrapped = unwrapDefer rawStep
  in
    case peelTco unwrapped of
      Let pId pLvl val body
        | isStepValue0 "Loop" curLvl val
        , countTcoLevel curLvl body == 0
        , countTcoLevel rLvl body == 0 ->
            Just { param: Just { id: pId, lvl: pLvl }, loopStep: body }
      _
        | countTcoLevel curLvl unwrapped == 0
        , countTcoLevel rLvl unwrapped == 0 ->
            Just { param: Nothing, loopStep: unwrapped }
      _ -> Nothing
