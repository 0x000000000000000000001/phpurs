-- | Emit module-level constructor classes, native functions and initialized
-- | values after binding-group analysis. Expression lowering owns local scope.
module Phpurs.CodeGen.Declarations
  ( translateBindingGroupWith
  , translateConstructors
  ) where

import Prelude

import Data.Array as Array
import Data.Foldable (any)
import Data.Maybe (Maybe(..))
import Data.Set (Set)
import Data.Set as Set
import Data.String as String
import Data.String.Pattern (Pattern(..), Replacement(..))
import Data.Tuple (Tuple(..))
import Phpurs.CodeGen.Bindings (AnalyzedBindingGroup, extractUncurriedAbs, isDirectUncurriedAbs)
import Phpurs.CodeGen.Context (LoopContext, TranslationContext, initialContext)
import Phpurs.CodeGen.Effects (isAllEffectBranch, isEffectNode)
import Phpurs.CodeGen.Expr (translateExpr, wrapInStmts)
import Phpurs.CodeGen.Tco (containsNestedLoop, wrapLoopBody)
import Phpurs.CodeGen.TcoHelpers (flattenAnyCall, peelType, qualifyCtorName)
import Phpurs.CodeGen.Types
  ( exprTypeToPhpType
  , extractFuncType
  , getRetTypeWith
  , remainingArity
  , zipArgsWithTypes
  )
import Phpurs.PhpAst (PhpDecl, PhpExpr(..))
import Phpurs.PhpPass.CompactLoops as CompactLoops
import PureScript.Backend.Optimizer.Codegen.Tco (TcoExpr(..))
import PureScript.Backend.Optimizer.CoreFn (DataDecl, Ident(..), ModuleName(..), Qualified(..))
import PureScript.Backend.Optimizer.Syntax (BackendSyntax(..), Pair(..))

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

type ExtractedFn = { args :: Array String, body :: TcoExpr }

translateBindingGroupWith
  :: String -> Boolean -> Set String -> AnalyzedBindingGroup -> Array PhpDecl
translateBindingGroupWith rawModuleName allowDirect knownDataAdts group =
  let
    baseCtx = (initialContext rawModuleName)
      { allowDirect = allowDirect, knownDataAdts = knownDataAdts }
    identOf name = baseCtx.moduleName <> "_" <> name
  in
    case group.bindings of
      [ Tuple (Ident name) expr ] | group.recursive ->
        translateRecursiveBinding baseCtx (identOf name) expr
      _ | group.recursive ->
        Array.concatMap
          (\(Tuple (Ident name) expr) -> translateMutualMember baseCtx (identOf name) expr)
          group.bindings
      _ ->
        Array.concatMap
          (\(Tuple (Ident name) expr) -> translateBinding baseCtx (identOf name) expr)
          group.bindings

translateMutualMember :: TranslationContext -> String -> TcoExpr -> Array PhpDecl
translateMutualMember ctx identifier expr =
  case matchEffectLoop identifier expr of
    Just { fn, effBody } ->
      translateEffectLoopBinding (ctx { recursiveVars = [ identifier ] }) identifier expr fn effBody
    Nothing -> translateBinding ctx identifier expr

translateRecursiveBinding :: TranslationContext -> String -> TcoExpr -> Array PhpDecl
translateRecursiveBinding baseCtx identifier expr =
  let
    ctx = baseCtx { recursiveVars = [ identifier ] }
  in
    case matchEffectLoop identifier expr of
      Just { fn, effBody } -> translateEffectLoopBinding ctx identifier expr fn effBody
      Nothing -> case extractUncurriedAbs expr of
        Just fn -> translatePureLoopBinding ctx identifier expr fn
        Nothing -> translateBinding ctx identifier expr

matchEffectLoop :: String -> TcoExpr -> Maybe { fn :: ExtractedFn, effBody :: TcoExpr }
matchEffectLoop identifier expr = do
  fn <- extractUncurriedAbs expr
  if isDirectUncurriedAbs expr then Nothing
  else do
    effBody <- matchEffectDeferBody fn.body
    if hasSelfEffectTailCall identifier (Array.length fn.args) effBody then Just { fn, effBody }
    else Nothing

buildLoopContext
  :: TranslationContext -> String -> Array String -> TcoExpr -> Boolean -> LoopContext
buildLoopContext ctx identifier params body effectLoop =
  { ident: identifier
  , params
  , varPrefix: "__tco_var_" <> identifier <> "_"
  , labelName: "tco_loop_" <> identifier
  , direct: ctx.allowDirect && not (containsNestedLoop body)
  , effectLoop
  }

translateEffectLoopBinding
  :: TranslationContext -> String -> TcoExpr -> ExtractedFn -> TcoExpr -> Array PhpDecl
translateEffectLoopBinding ctx identifier expr fn effBody =
  let
    loop = buildLoopContext ctx identifier fn.args effBody true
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
    loop = buildLoopContext ctx identifier fn.args fn.body false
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
    absClass = qualifyCtorName ctx.rawModuleName ctor.name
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
  TypeApp inner _ -> matchEffectDeferBody inner
  _ | isEffectNode e || isAllEffectBranch e -> Just e
  _ -> Nothing

hasSelfEffectTailCall :: String -> Int -> TcoExpr -> Boolean
hasSelfEffectTailCall targetIdent arity = go
  where
  go expr = case peelType expr of
    TcoExpr _ (Let _ _ _ body) -> go body
    TcoExpr _ (EffectBind _ _ _ cont) -> go cont
    TcoExpr _ (Branch pairs def) -> any (\(Pair _ b) -> go b) pairs || go def
    peeled@(TcoExpr _ (App _ _)) -> matchesTargetCall peeled
    peeled@(TcoExpr _ (UncurriedApp _ _)) -> matchesTargetCall peeled
    _ -> false

  matchesTargetCall e =
    let
      Tuple head args = flattenAnyCall e
    in
      Array.length args == arity && isTargetVar head

  isTargetVar expr = case peelType expr of
    TcoExpr _ (Var (Qualified (Just (ModuleName m)) (Ident n))) ->
      (String.replaceAll (Pattern ".") (Replacement "_") m <> "_" <> n) == targetIdent
    _ -> false
