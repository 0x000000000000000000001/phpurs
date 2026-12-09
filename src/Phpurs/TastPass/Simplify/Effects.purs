-- | Lower saturated `Effect.Ref` and `ST.Internal.modifyImpl`/`modify'` calls
-- | directly into `PrimEffect` nodes.
module Phpurs.TastPass.Simplify.Effects (tryLowerEffectRef) where

import Prelude

import Data.Array.NonEmpty as NEA
import Data.Maybe (Maybe(..))
import Data.Tuple (Tuple(..))
import Phpurs.TastPass.Simplify.Scope (maxLevel)
import Phpurs.TastPass.Simplify.Support (flattenNeutralCall, peel)
import PureScript.Backend.Optimizer.CoreFn (Ident(..), ModuleName(..), Qualified(..))
import PureScript.Backend.Optimizer.Semantics (NeutralExpr(..))
import PureScript.Backend.Optimizer.Syntax
  ( BackendAccessor(..)
  , BackendEffect(..)
  , BackendSyntax(..)
  , Level(..)
  )

-- | Lower saturated `Effect.Ref` and `ST.Internal.modifyImpl`/`modify'` calls
-- | directly to `PrimEffect`, eliminating FFI wrappers, closures and `{state, value}` boxes.
tryLowerEffectRef :: NeutralExpr -> Maybe NeutralExpr
tryLowerEffectRef expr =
  let
    Tuple head args = flattenNeutralCall expr
    nextL = maxLevel expr + 1
  in
    case peel head, args of
      Var (Qualified (Just (ModuleName "Effect.Ref")) (Ident name)), [ val ]
        | name == "_new" || name == "new" ->
            Just (NeutralExpr (PrimEffect (EffectRefNew val)))
      Var (Qualified (Just (ModuleName "Effect.Ref")) (Ident "read")), [ ref ] ->
        Just (NeutralExpr (PrimEffect (EffectRefRead ref)))
      Var (Qualified (Just (ModuleName "Effect.Ref")) (Ident "write")), [ val, ref ] ->
        Just (lowerRefWrite nextL val ref)
      Var (Qualified (Just (ModuleName "Effect.Ref")) (Ident "modify_")), [ f, ref ] ->
        Just (lowerRefModify_ nextL f ref)
      Var (Qualified (Just (ModuleName "Effect.Ref")) (Ident "modify")), [ f, ref ] ->
        Just (lowerRefModify nextL f ref)
      Var (Qualified (Just (ModuleName modName)) (Ident name)), [ f, ref ]
        | (modName == "Effect.Ref" || modName == "Control.Monad.ST.Internal")
        , (name == "modifyImpl" || name == "modify'") ->
            Just (lowerRefModifyImpl nextL f ref)
      _, _ -> Nothing

isLocal :: NeutralExpr -> Boolean
isLocal e = case peel e of
  Local _ _ -> true
  _ -> false

isLocalOrAbs :: NeutralExpr -> Boolean
isLocalOrAbs e = case peel e of
  Local _ _ -> true
  Abs _ _ -> true
  UncurriedAbs _ _ -> true
  _ -> false

bindIf :: Boolean -> Level -> NeutralExpr -> NeutralExpr -> NeutralExpr
bindIf cond lvl e body =
  if cond then body else NeutralExpr (Let Nothing lvl e body)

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

lowerRefModify_ :: Int -> NeutralExpr -> NeutralExpr -> NeutralExpr
lowerRefModify_ nextL f ref =
  let
    lF = Level nextL
    lRef = Level (nextL + 1)
    lCur = Level (nextL + 2)
    lW = Level (nextL + 3)
    fDirect = isLocalOrAbs f
    refLocal = isLocal ref
    fExpr = if fDirect then f else NeutralExpr (Local Nothing lF)
    refExpr = if refLocal then ref else NeutralExpr (Local Nothing lRef)
    core =
      NeutralExpr
        ( EffectBind Nothing lCur (NeutralExpr (PrimEffect (EffectRefRead refExpr)))
            ( NeutralExpr
                ( EffectBind Nothing lW
                    ( NeutralExpr
                        ( PrimEffect
                            ( EffectRefWrite refExpr
                                ( NeutralExpr
                                    (App fExpr (NEA.singleton (NeutralExpr (Local Nothing lCur))))
                                )
                            )
                        )
                    )
                    (NeutralExpr (EffectPure (NeutralExpr PrimUndefined)))
                )
            )
        )
  in
    bindIf fDirect lF f (bindIf refLocal lRef ref core)

lowerRefModify :: Int -> NeutralExpr -> NeutralExpr -> NeutralExpr
lowerRefModify nextL f ref =
  let
    lF = Level nextL
    lRef = Level (nextL + 1)
    lCur = Level (nextL + 2)
    lNext = Level (nextL + 3)
    lW = Level (nextL + 4)
    fDirect = isLocalOrAbs f
    refLocal = isLocal ref
    fExpr = if fDirect then f else NeutralExpr (Local Nothing lF)
    refExpr = if refLocal then ref else NeutralExpr (Local Nothing lRef)
    core =
      NeutralExpr
        ( EffectBind Nothing lCur (NeutralExpr (PrimEffect (EffectRefRead refExpr)))
            ( NeutralExpr
                ( Let Nothing lNext
                    (NeutralExpr (App fExpr (NEA.singleton (NeutralExpr (Local Nothing lCur)))))
                    ( NeutralExpr
                        ( EffectBind Nothing lW
                            ( NeutralExpr
                                ( PrimEffect
                                    (EffectRefWrite refExpr (NeutralExpr (Local Nothing lNext)))
                                )
                            )
                            (NeutralExpr (EffectPure (NeutralExpr (Local Nothing lNext))))
                        )
                    )
                )
            )
        )
  in
    bindIf fDirect lF f (bindIf refLocal lRef ref core)

lowerRefModifyImpl :: Int -> NeutralExpr -> NeutralExpr -> NeutralExpr
lowerRefModifyImpl nextL f ref =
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
    resLocal = NeutralExpr (Local Nothing lRes)
    core =
      NeutralExpr
        ( EffectBind Nothing lCur (NeutralExpr (PrimEffect (EffectRefRead refExpr)))
            ( NeutralExpr
                ( Let Nothing lRes
                    (NeutralExpr (App fExpr (NEA.singleton (NeutralExpr (Local Nothing lCur)))))
                    ( NeutralExpr
                        ( EffectBind Nothing lW
                            ( NeutralExpr
                                ( PrimEffect
                                    ( EffectRefWrite refExpr
                                        (NeutralExpr (Accessor resLocal (GetProp "state")))
                                    )
                                )
                            )
                            ( NeutralExpr
                                (EffectPure (NeutralExpr (Accessor resLocal (GetProp "value"))))
                            )
                        )
                    )
                )
            )
        )
  in
    bindIf fDirect lF f (bindIf refLocal lRef ref core)
