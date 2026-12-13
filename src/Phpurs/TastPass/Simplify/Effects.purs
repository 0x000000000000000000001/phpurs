-- | Lower saturated `Effect.Ref` / `ST.Internal.modifyImpl` calls to
-- | `PrimEffect` nodes, and lower saturated monad-transformer dictionary calls
-- | (`StateT`, `ReaderT`, `ExceptT`) over concrete base monads (`Effect`,
-- | `Identity`) into direct `EffectPure` / `EffectBind` / value expressions.
module Phpurs.TastPass.Simplify.Effects
  ( tryLowerEffectRef
  , tryLowerTransformerDict
  ) where

import Prelude

import Data.Array.NonEmpty as NEA
import Data.Maybe (Maybe(..))
import Data.Tuple (Tuple(..))
import Phpurs.TastPass.Common.NeutralExpr (isQualVar, peel, qualified)
import Phpurs.TastPass.Common.Scope (maxLevel)
import Phpurs.TastPass.Simplify.Support (flattenNeutralCall)
import PureScript.Backend.Optimizer.CoreFn
  ( ConstructorType(..)
  , Ident(..)
  , ModuleName(..)
  , ProperName(..)
  , Qualified(..)
  )
import PureScript.Backend.Optimizer.Semantics (NeutralExpr(..))
import PureScript.Backend.Optimizer.Syntax
  ( BackendAccessor(..)
  , BackendEffect(..)
  , BackendSyntax(..)
  , Level(..)
  )

-- | Lower saturated `Effect.Ref` and `ST.Internal.modifyImpl`/`modify'` calls
-- | directly to `PrimEffect`, eliminating FFI wrappers, closures and `{state, value}` boxes.
-- | `maxLevel` is computed lazily only in matching arms that allocate fresh levels.
tryLowerEffectRef :: NeutralExpr -> Maybe NeutralExpr
tryLowerEffectRef expr =
  let
    Tuple head args = flattenNeutralCall expr
  in
    case peel head, args of
      Var (Qualified (Just (ModuleName "Effect.Ref")) (Ident name)), [ val ]
        | name == "_new" || name == "new" ->
            Just (NeutralExpr (PrimEffect (EffectRefNew val)))
      Var (Qualified (Just (ModuleName "Effect.Ref")) (Ident "read")), [ ref ] ->
        Just (NeutralExpr (PrimEffect (EffectRefRead ref)))
      Var (Qualified (Just (ModuleName "Effect.Ref")) (Ident "write")), [ val, ref ] ->
        Just (lowerRefWrite (maxLevel expr + 1) val ref)
      Var (Qualified (Just (ModuleName "Effect.Ref")) (Ident "modify_")), [ f, ref ] ->
        Just (lowerRefModifyWith ModifyDiscard (maxLevel expr + 1) f ref)
      Var (Qualified (Just (ModuleName "Effect.Ref")) (Ident "modify")), [ f, ref ] ->
        Just (lowerRefModifyWith ModifyReturnNext (maxLevel expr + 1) f ref)
      Var (Qualified (Just (ModuleName modName)) (Ident name)), [ f, ref ]
        | (modName == "Effect.Ref" || modName == "Control.Monad.ST.Internal")
        , (name == "modifyImpl" || name == "modify'") ->
            Just (lowerRefModifyWith ModifyStateValue (maxLevel expr + 1) f ref)
      _, _ -> Nothing

data RefModifyMode
  = ModifyDiscard
  | ModifyReturnNext
  | ModifyStateValue

isLocal :: NeutralExpr -> Boolean
isLocal e = case peel e of
  Local _ _ -> true
  _ -> false

-- Include `Abs` so downstream beta-reduction eliminates the callback closure
-- inside `EffectBind`.
isLocalOrAbs :: NeutralExpr -> Boolean
isLocalOrAbs e = case peel e of
  Local _ _ -> true
  Abs _ _ -> true
  UncurriedAbs _ _ -> true
  _ -> false

bindIf :: Boolean -> Level -> NeutralExpr -> NeutralExpr -> NeutralExpr
bindIf cond lvl e body =
  if cond then body else NeutralExpr (Let Nothing lvl e body)

-- Bind both `val` and `ref` when `ref` is non-local to preserve `val`-before-`ref`
-- evaluation order.
lowerRefWrite :: Int -> NeutralExpr -> NeutralExpr -> NeutralExpr
lowerRefWrite nextL val ref =
  let
    lVal = Level nextL
    lRef = Level (nextL + 1)
    lW = Level (nextL + 2)
    refLocal = isLocal ref
    valExpr = if refLocal then val else NeutralExpr (Local Nothing lVal)
    refExpr = if refLocal then ref else NeutralExpr (Local Nothing lRef)
    core =
      NeutralExpr
        ( EffectBind Nothing lW
            (NeutralExpr (PrimEffect (EffectRefWrite refExpr valExpr)))
            (NeutralExpr (EffectPure (NeutralExpr PrimUndefined)))
        )
  in
    bindIf refLocal lVal val (bindIf refLocal lRef ref core)

lowerRefModifyWith :: RefModifyMode -> Int -> NeutralExpr -> NeutralExpr -> NeutralExpr
lowerRefModifyWith mode nextL f ref =
  let
    lF = Level nextL
    lRef = Level (nextL + 1)
    lCur = Level (nextL + 2)
    lRes = Level (nextL + 3)
    lW = Level (nextL + 4)
    fDirect = isLocalOrAbs f
    refLocal = isLocal ref
    fExpr = if fDirect then f else NeutralExpr (Local Nothing lF)
    refExpr = if refLocal then ref else NeutralExpr (Local Nothing lRef)
    applied = NeutralExpr (App fExpr (NEA.singleton (NeutralExpr (Local Nothing lCur))))
    resLocal = NeutralExpr (Local Nothing lRes)
    writeThenPure newState retVal =
      NeutralExpr
        ( EffectBind Nothing lW
            (NeutralExpr (PrimEffect (EffectRefWrite refExpr newState)))
            (NeutralExpr (EffectPure retVal))
        )
    afterRead = case mode of
      ModifyDiscard -> writeThenPure applied (NeutralExpr PrimUndefined)
      ModifyReturnNext ->
        NeutralExpr (Let Nothing lRes applied (writeThenPure resLocal resLocal))
      ModifyStateValue ->
        NeutralExpr
          ( Let Nothing lRes applied
              ( writeThenPure
                  (NeutralExpr (Accessor resLocal (GetProp "state")))
                  (NeutralExpr (Accessor resLocal (GetProp "value")))
              )
          )
    core = NeutralExpr
      ( EffectBind Nothing lCur (NeutralExpr (PrimEffect (EffectRefRead refExpr)))
          afterRead
      )
  in
    bindIf fDirect lF f (bindIf refLocal lRef ref core)

-- | Lower saturated monad-transformer and concrete base-monad typeclass
-- | dictionary calls (`StateT`, `ReaderT`, `ExceptT`, `Effect`, `Identity`)
-- | to direct `EffectPure`/`EffectBind`/value expressions.
tryLowerTransformerDict :: NeutralExpr -> Maybe NeutralExpr
tryLowerTransformerDict expr =
  let
    Tuple head args = flattenNeutralCall expr
  in
    case peel head of
      Var q
        | q == qualified "Effect" "pureE", [ val ] <- args ->
            Just (NeutralExpr (EffectPure val))
        | q == qualified "Effect" "bindE", [ m, k ] <- args ->
            Just (lowerEffectBind (maxLevel expr + 1) m k)
      Accessor dictExpr (GetProp prop) ->
        let
          Tuple dHead dArgs = flattenNeutralCall dictExpr
        in
          case peel dHead, dArgs, prop, args of
            Var q, [], "pure", [ val ]
              | q == qualified "Effect" "applicativeEffect" ->
                  Just (NeutralExpr (EffectPure val))
              | q == qualified "Data.Identity" "applicativeIdentity" ->
                  Just val
            Var q, [], "bind", [ m, k ]
              | q == qualified "Effect" "bindEffect" ->
                  Just (lowerEffectBind (maxLevel expr + 1) m k)
              | q == qualified "Data.Identity" "bindIdentity" ->
                  Just (NeutralExpr (App k (NEA.singleton m)))
            Var q, [], "map", [ f, m ]
              | q == qualified "Effect" "functorEffect" ->
                  Just (lowerEffectMap (maxLevel expr + 1) f m)
              | q == qualified "Data.Identity" "functorIdentity" ->
                  Just (NeutralExpr (App f (NEA.singleton m)))
            Var q, [ baseDict ], "state", [ f, s ]
              | q == qualified "Control.Monad.State.Trans" "monadStateStateT" ->
                  wrapBaseMonad baseDict (NeutralExpr (App f (NEA.singleton s)))
            Var q, [ baseDict ], "liftEffect", [ eff, s ]
              | q == qualified "Control.Monad.State.Trans" "monadEffectState"
              , isQualVar "Effect.Class" "monadEffectEffect" baseDict ->
                  Just (lowerLiftEffectState (maxLevel expr + 1) eff s)
            Var q, [ baseDict ], "ask", [ r ]
              | q == qualified "Control.Monad.Reader.Trans" "monadAskReaderT" ->
                  wrapBaseMonad baseDict r
            Var q, [ baseDict ], "throwError", [ err ]
              | q == qualified "Control.Monad.Except.Trans" "monadThrowExceptT" ->
                  wrapBaseMonad baseDict (mkEitherLeft err)
            _, _, _, _ -> Nothing
      _ -> Nothing

lowerEffectBind :: Int -> NeutralExpr -> NeutralExpr -> NeutralExpr
lowerEffectBind nextL m k =
  let
    lA = Level nextL
  in
    NeutralExpr
      ( EffectBind Nothing lA m
          (NeutralExpr (App k (NEA.singleton (NeutralExpr (Local Nothing lA)))))
      )

lowerEffectMap :: Int -> NeutralExpr -> NeutralExpr -> NeutralExpr
lowerEffectMap nextL f m =
  let
    lA = Level nextL
  in
    NeutralExpr
      ( EffectBind Nothing lA m
          ( NeutralExpr
              (EffectPure (NeutralExpr (App f (NEA.singleton (NeutralExpr (Local Nothing lA))))))
          )
      )

wrapBaseMonad :: NeutralExpr -> NeutralExpr -> Maybe NeutralExpr
wrapBaseMonad baseDict val
  | isQualVar "Effect" "monadEffect" baseDict = Just (NeutralExpr (EffectPure val))
  | isQualVar "Data.Identity" "monadIdentity" baseDict = Just val
  | otherwise = Nothing

mkEitherLeft :: NeutralExpr -> NeutralExpr
mkEitherLeft err = NeutralExpr
  ( CtorSaturated (qualified "Data.Either" "Left") SumType
      (ProperName "Either")
      (Ident "Left")
      [ Tuple "value0" err ]
  )

lowerLiftEffectState :: Int -> NeutralExpr -> NeutralExpr -> NeutralExpr
lowerLiftEffectState nextL eff s =
  let
    lS = Level nextL
    lA = Level (nextL + 1)
    sLocal = isLocal s
    sRef = if sLocal then s else NeutralExpr (Local Nothing lS)
    tupleVal = NeutralExpr
      ( CtorSaturated (qualified "Data.Tuple" "Tuple") ProductType
          (ProperName "Tuple")
          (Ident "Tuple")
          [ Tuple "value0" (NeutralExpr (Local Nothing lA)), Tuple "value1" sRef ]
      )
    core = NeutralExpr (EffectBind Nothing lA eff (NeutralExpr (EffectPure tupleVal)))
  in
    bindIf sLocal lS s core
