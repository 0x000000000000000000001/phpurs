-- | Expression-shaped translation rules: literals, variables, calls and
-- | closures.
module Phpurs.CodeGen.Expr.Terms
  ( translateAbs
  , translateAccessor
  , translateApp
  , translateLit
  , translateLocal
  , translateUncurriedAbs
  , translateUncurriedApp
  , translateUncurriedEffectAbs
  , translateUncurriedEffectApp
  , translateVar
  ) where

import Prelude

import Data.Array as Array
import Data.Array.NonEmpty (toArray)
import Data.Array.NonEmpty as NEA
import Data.Foldable (foldl)
import Data.Map as Map
import Data.Maybe (Maybe(..), fromMaybe)
import Data.String as String
import Data.String.Pattern (Pattern(..))
import Data.Tuple (Tuple(..))
import Phpurs.CodeGen.Context (TranslationContext, TranslationResult, valueContext)
import Phpurs.CodeGen.Effects (executeIfOpaque)
import Phpurs.CodeGen.Expr.Support
  ( Translate
  , closureCaptures
  , flattenApp
  , renameLocal
  , translateValue
  , translateValues
  )
import Phpurs.CodeGen.Intrinsics.Primitives (translatePrimitiveIntrinsic)
import Phpurs.CodeGen.Intrinsics.STArray (translateSTArrayEffectIntrinsic)
import Phpurs.CodeGen.Intrinsics.Uncurried (translateUncurriedIntrinsic)
import Phpurs.CodeGen.Loops.ArrayLoops (translateArrayLoopCall)
import Phpurs.CodeGen.Loops.EffectLoops (translateEffectLoopCall)
import Phpurs.CodeGen.Loops.PureLoops (translatePureRecCall)
import Phpurs.CodeGen.Tco (findTailTarget, translateTailJump)
import Phpurs.CodeGen.Types (extractFuncType, getExprRetType, getRetTypeWith, zipArgsWithTypes)
import Phpurs.PhpAst (PhpExpr(..))
import PureScript.Backend.Optimizer.Codegen.Tco (TcoExpr(..))
import PureScript.Backend.Optimizer.CoreFn
  ( Ident(..)
  , Literal(..)
  , ModuleName(..)
  , Prop(..)
  , Qualified(..)
  )
import PureScript.Backend.Optimizer.FreeVars (localId)
import PureScript.Backend.Optimizer.Syntax
  ( BackendAccessor(..)
  , BackendSyntax(..)
  , Level
  )

translateLit :: Translate -> TranslationContext -> Int -> Literal TcoExpr -> TranslationResult
translateLit translate ctx nextId lit =
  case lit of
    LitInt i -> { stmts: [], expr: PhpInt i, nextId }
    LitNumber n -> { stmts: [], expr: PhpNumber n, nextId }
    LitString s -> { stmts: [], expr: PhpString s, nextId }
    LitChar c ->
      { stmts: [], expr: PhpString (String.singleton (String.codePointFromChar c)), nextId }
    LitBoolean b -> { stmts: [], expr: PhpBoolean b, nextId }
    LitArray arr ->
      let
        result = translateValues translate ctx nextId arr
      in
        { stmts: result.stmts, expr: PhpArray result.exprs, nextId: result.nextId }
    LitRecord rec ->
      let
        acc = foldl
          ( \a (Prop key val@(TcoExpr _ _)) ->
              let
                res = translateValue translate ctx a.nextId val
              in
                { stmts: a.stmts <> res.stmts
                , exprs: Array.snoc a.exprs { key, value: res.expr }
                , nextId: res.nextId
                }
          )
          { stmts: [], exprs: [], nextId }
          rec
      in
        { stmts: acc.stmts, expr: PhpAssocArray acc.exprs, nextId: acc.nextId }

translateVar :: Translate -> Int -> Maybe ModuleName -> String -> TranslationResult
translateVar _translate nextId moduleName name =
  { stmts: []
  , expr: PhpGlobalVar (map (\(ModuleName m) -> String.split (Pattern ".") m) moduleName) name
  , nextId
  }

translateLocal
  :: Translate -> TranslationContext -> Int -> Maybe Ident -> Level -> TranslationResult
translateLocal _translate ctx nextId ident level =
  { stmts: [], expr: PhpVar (renameLocal ctx (localId ident level)), nextId }

translateApp
  :: Translate
  -> TranslationContext
  -> Int
  -> TcoExpr
  -> TcoExpr
  -> NEA.NonEmptyArray TcoExpr
  -> TranslationResult
translateApp translate ctx nextId tcoExpr fn args =
  let
    Tuple flatFn flatArgs = flattenApp tcoExpr
    tailTarget = case flatFn of
      TcoExpr _ (Local ident level) ->
        findTailTarget ctx (renameLocal ctx (localId ident level))
      TcoExpr _ (Var (Qualified mbMod (Ident name))) ->
        let
          fullName =
            fromMaybe ""
              ( map (\(ModuleName m) -> String.joinWith "_" (String.split (Pattern ".") m) <> "_")
                  mbMod
              ) <> name
        in
          findTailTarget ctx fullName
      _ -> Nothing
  in
    case tailTarget of
      Just loop | Array.length flatArgs == Array.length loop.params ->
        translateTailJump loop (translateValues translate ctx nextId flatArgs)
      _ -> case translateEffectLoopCall translate ctx nextId tcoExpr of
        Just lowered -> lowered
        Nothing -> case translatePureRecCall translate ctx nextId tcoExpr of
          Just lowered -> lowered
          Nothing -> case translateArrayLoopCall translate ctx nextId tcoExpr of
            Just lowered -> lowered
            Nothing -> case translatePrimitiveIntrinsic translate ctx nextId flatFn flatArgs of
              Just intrinsic -> intrinsic
              Nothing ->
                let
                  resFn = translateValue translate ctx nextId fn
                  resArgs = translateValues translate ctx resFn.nextId (toArray args)
                  curriedCall = foldl (\acc expr -> PhpCall acc [ expr ]) resFn.expr resArgs.exprs
                in
                  { stmts: resFn.stmts <> resArgs.stmts, expr: curriedCall, nextId: resArgs.nextId }

translateUncurriedApp
  :: Translate
  -> TranslationContext
  -> Int
  -> TcoExpr
  -> TcoExpr
  -> Array TcoExpr
  -> TranslationResult
translateUncurriedApp translate ctx nextId tcoExpr fn args =
  case translateEffectLoopCall translate ctx nextId tcoExpr of
    Just lowered -> lowered
    Nothing -> case translatePureRecCall translate ctx nextId tcoExpr of
      Just lowered -> lowered
      Nothing -> case translateArrayLoopCall translate ctx nextId tcoExpr of
        Just lowered -> lowered
        Nothing -> case translateUncurriedIntrinsic translate ctx nextId fn args of
          Just intrinsic -> intrinsic
          Nothing ->
            let
              resFn = translateValue translate ctx nextId fn
              resArgs = translateValues translate ctx resFn.nextId args
              tailTarget = case resFn.expr of
                PhpGlobalVar mbMod name ->
                  let
                    fullName = fromMaybe "" (map (\m -> String.joinWith "_" m <> "_") mbMod) <> name
                  in
                    findTailTarget ctx fullName
                PhpVar name -> findTailTarget ctx name
                _ -> Nothing
            in
              case tailTarget of
                Just loop -> translateTailJump loop resArgs
                Nothing ->
                  { stmts: resFn.stmts <> resArgs.stmts
                  , expr: PhpCall resFn.expr resArgs.exprs
                  , nextId: resArgs.nextId
                  }

translateUncurriedEffectApp
  :: Translate
  -> TranslationContext
  -> Int
  -> TcoExpr
  -> Array TcoExpr
  -> TranslationResult
translateUncurriedEffectApp translate ctx nextId fn args =
  case translateSTArrayEffectIntrinsic translate ctx nextId fn args of
    Just lowered -> lowered
    Nothing ->
      let
        resFn = translateValue translate ctx nextId fn
        resArgs = translateValues translate ctx resFn.nextId args
      in
        { stmts: resFn.stmts <> resArgs.stmts
        , expr: PhpCall resFn.expr resArgs.exprs
        , nextId: resArgs.nextId
        }

translateAbs
  :: Translate
  -> TranslationContext
  -> Int
  -> TcoExpr
  -> NEA.NonEmptyArray (Tuple (Maybe Ident) Level)
  -> TcoExpr
  -> TranslationResult
translateAbs translate ctx nextId tcoExpr args body =
  let
    flattened = flattenNestedAbs (map (\(Tuple mbI lvl) -> localId mbI lvl) (toArray args)) body
  in
    buildClosure translate ctx nextId tcoExpr flattened.args flattened.body false
  where
  flattenNestedAbs acc expr@(TcoExpr _ syntax) = case syntax of
    Abs more inner ->
      flattenNestedAbs (acc <> map (\(Tuple mbI lvl) -> localId mbI lvl) (toArray more)) inner
    Typed _ inner ->
      let
        nested = flattenNestedAbs acc inner
      in
        if Array.length nested.args > Array.length acc then nested
        else { args: acc, body: expr }
    _ -> { args: acc, body: expr }

translateUncurriedAbs
  :: Translate
  -> TranslationContext
  -> Int
  -> TcoExpr
  -> Array (Tuple (Maybe Ident) Level)
  -> TcoExpr
  -> TranslationResult
translateUncurriedAbs translate ctx nextId tcoExpr args body =
  buildClosure translate ctx nextId tcoExpr (map (\(Tuple mbI lvl) -> localId mbI lvl) args) body
    false

translateUncurriedEffectAbs
  :: Translate
  -> TranslationContext
  -> Int
  -> TcoExpr
  -> Array (Tuple (Maybe Ident) Level)
  -> TcoExpr
  -> TranslationResult
translateUncurriedEffectAbs translate ctx nextId tcoExpr args body =
  buildClosure translate ctx nextId tcoExpr (map (\(Tuple mbI lvl) -> localId mbI lvl) args) body
    true

buildClosure
  :: Translate
  -> TranslationContext
  -> Int
  -> TcoExpr
  -> Array String
  -> TcoExpr
  -> Boolean
  -> TranslationResult
buildClosure translate ctx nextId tcoExpr argsArray body isEffect =
  let
    useVars = closureCaptures ctx tcoExpr
    bodyBound = foldl (flip Map.delete) ctx.boundVars argsArray
    bodyScalars = foldl (flip Map.delete) ctx.scalarRecordVars argsArray
    resBody = translate
      ( (valueContext ctx)
          { boundVars = bodyBound
          , scalarRecordVars = bodyScalars
          , unboxedSTArrays = Map.empty
          , isTail = not isEffect
          , inEffectBlock = isEffect
          }
      )
      nextId
      body
    types = extractFuncType tcoExpr
    argsWithTypes = zipArgsWithTypes argsArray types
    rawRetType = getRetTypeWith ctx.knownDataAdts (Array.length argsArray) types
    retType =
      if rawRetType == "" && not isEffect then getExprRetType ctx.knownDataAdts body
      else rawRetType
    -- Saturating an EffectFn executes its body once. Explicit effect nodes
    -- have already been lowered to statements and a result; that result may
    -- itself be an action or canceler and must not be executed here.
    bodyExpr = if isEffect then executeIfOpaque body resBody.expr else resBody.expr
  in
    { stmts: []
    , expr: PhpFunction useVars argsWithTypes retType (resBody.stmts <> [ PhpReturn bodyExpr ])
    , nextId: resBody.nextId
    }

translateAccessor
  :: Translate
  -> TranslationContext
  -> Int
  -> TcoExpr
  -> BackendAccessor
  -> TranslationResult
translateAccessor translate ctx nextId e acc =
  case acc, peelAcc e of
    GetProp prop, Accessor inner (GetCtorField _ _ _ _ "value0" 0)
      | Just localName <- peelLocalName inner
      , Just fields <- Map.lookup (localName <> ".value0") ctx.scalarRecordVars
      , Just scalarVar <- Map.lookup prop fields ->
          { stmts: [], expr: PhpVar scalarVar, nextId }
    _, _ -> case scalarFieldName acc, peelLocalName e of
      Just prop, Just localName
        | Just fields <- Map.lookup localName ctx.scalarRecordVars
        , Just scalarVar <- Map.lookup prop fields ->
            { stmts: [], expr: PhpVar scalarVar, nextId }
      _, _ ->
        let
          res = translateValue translate ctx nextId e
        in
          case acc of
            GetProp prop ->
              { stmts: res.stmts, expr: PhpRecordAccess res.expr prop, nextId: res.nextId }
            GetIndex idx ->
              { stmts: res.stmts, expr: PhpArrayIndex res.expr (PhpInt idx), nextId: res.nextId }
            GetCtorField _ _ _ _ prop _ ->
              { stmts: res.stmts, expr: PhpPropertyAccess res.expr prop, nextId: res.nextId }
  where
  peelAcc (TcoExpr _ syntax) = case syntax of
    Typed _ inner -> peelAcc inner
    TypeApp inner _ -> peelAcc inner
    other -> other
  scalarFieldName = case _ of
    GetProp prop -> Just prop
    GetCtorField _ _ _ _ prop _ -> Just prop
    _ -> Nothing
  peelLocalName (TcoExpr _ syntax) = case syntax of
    Typed _ inner -> peelLocalName inner
    TypeApp inner _ -> peelLocalName inner
    Local ident level -> Just (localId ident level)
    _ -> Nothing
