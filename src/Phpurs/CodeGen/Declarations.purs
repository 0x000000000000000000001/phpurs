-- | Emit module-level constructor classes, native functions and initialized
-- | values after binding-group analysis. Expression lowering owns local scope.
module Phpurs.CodeGen.Declarations
  ( translateBindingGroup
  , translateBindingGroupWith
  , translateConstructors
  ) where

import Prelude

import Data.Array as Array
import Data.Array.NonEmpty as NEA
import Data.Foldable (any)
import Data.Maybe (Maybe(..))
import Data.Set (Set)
import Data.Set as Set
import Data.String as String
import Data.String.Pattern (Pattern(..), Replacement(..))
import Data.Tuple (Tuple(..))
import Phpurs.CodeGen.Bindings (AnalyzedBindingGroup, extractUncurriedAbs, isDirectUncurriedAbs)
import Phpurs.CodeGen.Context (TranslationContext, initialContext)
import Phpurs.CodeGen.Effects (isAllEffectBranch, isEffectNode)
import Phpurs.CodeGen.Expr (translateExpr, wrapInStmts)
import Phpurs.CodeGen.Tco (containsNestedLoop, wrapLoopBody)
import Phpurs.CodeGen.Types
  ( exprTypeToPhpType
  , extractFuncType
  , getRetTypeWith
  , remainingArity
  , zipArgsWithTypes
  )
import Phpurs.PhpPass.CompactLoops as CompactLoops
import Phpurs.PhpAst (PhpDecl, PhpExpr(..))
import PureScript.Backend.Optimizer.Codegen.Tco (TcoExpr(..))
import PureScript.Backend.Optimizer.CoreFn (DataDecl, Ident(..), ModuleName(..), Qualified(..))
import PureScript.Backend.Optimizer.Syntax (BackendSyntax(..), Pair(..))
import PureScript.Backend.Optimizer.Syntax as Syn

translateConstructors :: String -> Set String -> Array DataDecl -> Array String
translateConstructors modPrefix privateConstructors dataDecls =
  Array.concatMap
    ( \decl ->
        Array.concatMap
          ( \ctor ->
              let
                safeCtorName = String.replaceAll (Pattern "'") (Replacement "_prime_") ctor.name
                structName = modPrefix <> safeCtorName
                safeTagStr = String.replaceAll (Pattern "'") (Replacement "\\'") ctor.name
                isPrivate = Set.member ctor.name privateConstructors
                -- Internal field types are proven before rewriting. PHP promoted
                -- property checks add a cost to each allocation without adding a
                -- check at a public boundary; keep those checks on public classes.
                argsStr = Array.mapWithIndex
                  ( \i typ -> "public " <> (if isPrivate then "" else exprTypeToPhpType typ)
                      <> " $value"
                      <> show i
                  )
                  ctor.fields
                -- Generated pattern matches use `instanceof`, never a tag read, and
                -- private constructors never cross an FFI or public boundary. Keep
                -- `TAG` as a class constant (zero per-instance memory/init cost).
                tagDecl = if isPrivate then "" else "public const TAG = '" <> safeTagStr <> "'; "
                isNullary = Array.null ctor.fields
                singletonDecl = if isNullary then "public static $instance; " else ""
                singletonInit =
                  if isNullary then "\n" <> structName <> "::$instance = new " <> structName <>
                    "();"
                  else ""
                structDecl = "final class " <> structName <> " { " <> tagDecl <> singletonDecl
                  <> "public function __construct("
                  <> String.joinWith ", " argsStr
                  <> ") {} }"
                  <> singletonInit
              in
                [ structDecl ]
          )
          decl.constructors
    )
    dataDecls

type ExtractedFn = { args :: Array String, body :: TcoExpr, fvs :: Array String }

translateBindingGroup :: String -> Boolean -> AnalyzedBindingGroup -> Array PhpDecl
translateBindingGroup moduleName allowDirect =
  translateBindingGroupWith moduleName allowDirect Set.empty

translateBindingGroupWith
  :: String -> Boolean -> Set String -> AnalyzedBindingGroup -> Array PhpDecl
translateBindingGroupWith moduleName allowDirect knownDataAdts group = case group.bindings of
  [ Tuple (Ident name) expr ] | group.recursive ->
    translateRecursiveBinding moduleName allowDirect knownDataAdts name expr
  _ | group.recursive ->
    Array.concatMap
      ( \(Tuple (Ident name) expr) -> translateMutualMember moduleName allowDirect knownDataAdts
          name
          expr
      )
      group.bindings
  _ -> Array.concatMap
    ( \(Tuple (Ident name) expr) -> translateBinding
        ((initialContext moduleName) { allowDirect = allowDirect, knownDataAdts = knownDataAdts })
        (moduleName <> "_" <> name)
        expr
    )
    group.bindings

translateMutualMember :: String -> Boolean -> Set String -> String -> TcoExpr -> Array PhpDecl
translateMutualMember moduleName allowDirect knownDataAdts name expr =
  let
    identifier = moduleName <> "_" <> name
    ctx = (initialContext moduleName) { allowDirect = allowDirect, knownDataAdts = knownDataAdts }
  in
    case extractUncurriedAbs expr of
      Just fn
        | Just effBody <- matchEffectDeferBody fn.body
        , not (isDirectUncurriedAbs expr)
        , hasSelfEffectTailCall identifier (Array.length fn.args) effBody ->
            translateEffectLoopBinding (ctx { recursiveVars = [ identifier ] }) identifier expr fn
              effBody
      _ -> translateBinding ctx identifier expr

translateRecursiveBinding :: String -> Boolean -> Set String -> String -> TcoExpr -> Array PhpDecl
translateRecursiveBinding moduleName allowDirect knownDataAdts name expr =
  let
    identifier = moduleName <> "_" <> name
    ctx = (initialContext moduleName)
      { allowDirect = allowDirect
      , recursiveVars = [ identifier ]
      , knownDataAdts = knownDataAdts
      }
  in
    case extractUncurriedAbs expr of
      Just fn ->
        case matchEffectDeferBody fn.body of
          Just effBody
            | not (isDirectUncurriedAbs expr)
            , hasSelfEffectTailCall identifier (Array.length fn.args) effBody ->
                translateEffectLoopBinding ctx identifier expr fn effBody
          _ -> translatePureLoopBinding ctx identifier expr fn
      Nothing -> translateBinding ctx identifier expr

translateEffectLoopBinding
  :: TranslationContext -> String -> TcoExpr -> ExtractedFn -> TcoExpr -> Array PhpDecl
translateEffectLoopBinding ctx identifier expr fn effBody =
  let
    loop =
      { ident: identifier
      , params: fn.args
      , varPrefix: "__tco_var_" <> identifier <> "_"
      , labelName: "tco_loop_" <> identifier
      , direct: ctx.allowDirect && not (containsNestedLoop effBody)
      , effectLoop: true
      }
    result = translateExpr
      (ctx { loops = [ loop ], isTail = true, inEffectBlock = true, inEffectTail = true })
      0
      effBody
    types = extractFuncType expr
    params = zipArgsWithTypes fn.args types
    returnType = getRetTypeWith ctx.knownDataAdts (Array.length fn.args) types
    thunkBody = wrapLoopBody loop result
    thunk = PhpFunction fn.args [] "" thunkBody
  in
    [ { identifier
      , expression: PhpNativeFunction identifier params returnType [ PhpReturn thunk ]
      }
    ]

translatePureLoopBinding :: TranslationContext -> String -> TcoExpr -> ExtractedFn -> Array PhpDecl
translatePureLoopBinding ctx identifier expr fn =
  let
    loop =
      { ident: identifier
      , params: fn.args
      , varPrefix: "__tco_var_" <> identifier <> "_"
      , labelName: "tco_loop_" <> identifier
      , direct: ctx.allowDirect && not (containsNestedLoop fn.body)
      , effectLoop: false
      }
    result = translateExpr (ctx { loops = [ loop ], isTail = true }) 0 fn.body
    types = extractFuncType expr
    params = zipArgsWithTypes fn.args types
    returnType = getRetTypeWith ctx.knownDataAdts (Array.length fn.args) types
    body = wrapLoopBody loop result
  in
    [ { identifier
      , expression:
          if isDirectUncurriedAbs expr then
            PhpUncurriedFunction identifier params returnType body
          else
            CompactLoops.optimize loop.labelName types
              (PhpNativeFunction identifier params returnType body)
      }
    ]

-- | A lambda becomes a native function. A function-valued expression is first
-- | initialized once, then exposed through a forwarding wrapper of its remaining
-- | arity. Plain values need only the global initialization.
translateBinding :: TranslationContext -> String -> TcoExpr -> Array PhpDecl
translateBinding ctx identifier expr = case extractCtorDef expr of
  Just ctor | not (Array.null ctor.fields) -> translateCtorBinding ctx identifier expr ctor
  _ -> case extractUncurriedAbs expr of
    Just fn ->
      let
        result = translateExpr (ctx { isTail = true }) 0 fn.body
        types = extractFuncType expr
        params = zipArgsWithTypes fn.args types
        returnType = getRetTypeWith ctx.knownDataAdts (Array.length fn.args) types
      in
        [ { identifier
          , expression:
              (if isDirectUncurriedAbs expr then PhpUncurriedFunction else PhpNativeFunction)
                identifier
                params
                returnType
                (result.stmts <> [ PhpReturn result.expr ])
          }
        ]
    Nothing -> translateValueBinding ctx identifier expr

translateCtorBinding
  :: TranslationContext
  -> String
  -> TcoExpr
  -> { name :: String, fields :: Array String }
  -> Array PhpDecl
translateCtorBinding ctx identifier expr ctor =
  let
    safeCtorName = String.replaceAll (Pattern "'") (Replacement "_prime_") ctor.name
    absClass = "\\" <> String.replaceAll (Pattern "_") (Replacement "\\") ctx.moduleName <> "\\"
      <> ctx.moduleName
      <> "_"
      <> safeCtorName
    types = extractFuncType expr
    params = zipArgsWithTypes ctor.fields types
    returnType = getRetTypeWith ctx.knownDataAdts (Array.length ctor.fields) types
  in
    [ { identifier
      , expression: PhpNativeFunction identifier params returnType
          [ PhpReturn (PhpNew absClass (map PhpVar ctor.fields)) ]
      }
    ]

translateValueBinding :: TranslationContext -> String -> TcoExpr -> Array PhpDecl
translateValueBinding ctx identifier expr =
  let
    result = translateExpr ctx 0 expr
    value = wrapInStmts [] result.stmts result.expr
    arity = remainingArity expr
  in
    if arity > 0 then
      let
        closureName = identifier <> "_closure"
        args = Array.mapWithIndex (\index _ -> "v_" <> show index) (Array.replicate arity unit)
        call = PhpCall (PhpGlobalVar Nothing closureName) (map PhpVar args)
        types = extractFuncType expr
        params = zipArgsWithTypes args types
        returnType = getRetTypeWith ctx.knownDataAdts arity types
      in
        [ { identifier: closureName, expression: PhpGlobalAssign closureName value }
        , { identifier
          , expression: PhpNativeFunction identifier params returnType [ PhpReturn call ]
          }
        ]
    else
      [ { identifier, expression: PhpGlobalAssign identifier value } ]

extractCtorDef :: TcoExpr -> Maybe { name :: String, fields :: Array String }
extractCtorDef (TcoExpr _ syntax) = case syntax of
  CtorDef _ _ (Ident name) fields -> Just { name, fields }
  Typed _ inner -> extractCtorDef inner
  _ -> Nothing

matchEffectDeferBody :: TcoExpr -> Maybe TcoExpr
matchEffectDeferBody e@(TcoExpr _ syntax) = case syntax of
  EffectDefer inner -> Just inner
  Typed _ inner -> matchEffectDeferBody inner
  Syn.TypeApp inner _ -> matchEffectDeferBody inner
  _ | isEffectNode e || isAllEffectBranch e -> Just e
  _ -> Nothing

hasSelfEffectTailCall :: String -> Int -> TcoExpr -> Boolean
hasSelfEffectTailCall targetIdent arity = go
  where
  go e@(TcoExpr _ syntax) = case syntax of
    Typed _ inner -> go inner
    Syn.TypeApp inner _ -> go inner
    Let _ _ _ body -> go body
    EffectBind _ _ _ cont -> go cont
    Branch pairs def -> any (\(Pair _ b) -> go b) pairs || go def
    App _ _ ->
      let
        Tuple head args = flattenAppExpr e
      in
        Array.length args == arity && isTargetVar head
    UncurriedApp _ _ ->
      let
        Tuple head args = flattenAppExpr e
      in
        Array.length args == arity && isTargetVar head
    _ -> false

  flattenAppExpr e@(TcoExpr _ s) = case s of
    Typed _ inner -> flattenAppExpr inner
    Syn.TypeApp inner _ -> flattenAppExpr inner
    App fn args ->
      let
        Tuple h earlier = flattenAppExpr fn
      in
        Tuple h (earlier <> NEA.toArray args)
    UncurriedApp fn args ->
      let
        Tuple h earlier = flattenAppExpr fn
      in
        Tuple h (earlier <> args)
    _ -> Tuple e []

  isTargetVar (TcoExpr _ s) = case s of
    Typed _ inner -> isTargetVar inner
    Syn.TypeApp inner _ -> isTargetVar inner
    Var (Qualified (Just (ModuleName m)) (Ident n)) ->
      (String.replaceAll (Pattern ".") (Replacement "_") m <> "_" <> n) == targetIdent
    _ -> false
