-- | Lower local `LetRec` bindings into inline TCO loops, loop closures, or
-- | mutually recursive PHP local assignments.
module Phpurs.CodeGen.Expr.LetRec
  ( translateLetRec
  ) where

import Prelude

import Data.Array as Array
import Data.Array.NonEmpty (NonEmptyArray, toArray)
import Data.Foldable (foldMap, foldl)
import Data.Map as Map
import Data.Maybe (Maybe(..))
import Data.Newtype (unwrap)
import Data.String as String
import Data.String.Pattern (Pattern(..))
import Data.Tuple (Tuple(..))
import Phpurs.CodeGen.Bindings (extractUncurriedAbs)
import Phpurs.CodeGen.Context
  ( LoopContext
  , TranslatedValues
  , TranslationContext
  , TranslationResult
  , bindLocalVars
  , clearDeforested
  )
import Phpurs.CodeGen.Expr.Support
  ( Translate
  , captureVariable
  , renameLocal
  , totalUsagesOf
  , translateValue
  , translateValues
  )
import Phpurs.CodeGen.Tco (containsNestedLoop, wrapLoopBody)
import Phpurs.CodeGen.TcoHelpers (flattenApp, peelType)
import Phpurs.CodeGen.Types (extractFuncType, getRetTypeWith, zipArgsWithTypes)
import Phpurs.PhpAst (PhpExpr(..))
import Phpurs.PhpAst.FreeVars (freeVars)
import Phpurs.PhpAst.Names (safeName)
import Phpurs.PhpAst.Traversal (children)
import PureScript.Backend.Optimizer.Codegen.Tco (TcoExpr(..), TcoRef(..), tcoAnalysisOf)
import PureScript.Backend.Optimizer.CoreFn (Ident)
import PureScript.Backend.Optimizer.FreeVars (localId)
import PureScript.Backend.Optimizer.Syntax (BackendSyntax(..), Level)

type LoopBinding =
  { ident :: Ident
  , name :: String
  , value :: TcoExpr
  , fn :: { args :: Array String, body :: TcoExpr }
  }

translateLetRec
  :: Translate
  -> TranslationContext
  -> Int
  -> TcoExpr
  -> Level
  -> NonEmptyArray (Tuple Ident TcoExpr)
  -> TcoExpr
  -> TranslationResult
translateLetRec translate ctx nextId tcoExpr lvl binds body =
  let
    bindings = toArray binds :: Array (Tuple Ident TcoExpr)
    oldNewPairs = map
      ( \(Tuple ident _) ->
          let
            oldName = localId (Just ident) lvl
          in
            { oldName, newName: oldName <> "_" <> show nextId }
      )
      bindings
    recCtx = (bindLocalVars (map (\p -> Tuple p.oldName p.newName) oldNewPairs) ctx)
      { recursiveVars = ctx.recursiveVars <> map _.newName oldNewPairs }
    initStmts = map (\pair -> PhpAssign pair.newName PhpNull) oldNewPairs
    -- Loop lowering handles a single recursive function. Match that shape
    -- directly rather than constructing and searching a singleton loop table.
    loopBinding = case bindings of
      [ Tuple ident value ] | (unwrap (tcoAnalysisOf tcoExpr)).role.isLoop ->
        map (\fn -> { ident, name: renameLocal recCtx (localId (Just ident) lvl), value, fn })
          (extractUncurriedAbs value)
      _ -> Nothing
  in
    case loopBinding of
      Just lb -> translateLoopBinding translate ctx recCtx lvl nextId initStmts lb body
      Nothing -> translateLetRecBindings translate recCtx lvl nextId initStmts bindings body

translateLoopBinding
  :: Translate
  -> TranslationContext
  -> TranslationContext
  -> Level
  -> Int
  -> Array PhpExpr
  -> LoopBinding
  -> TcoExpr
  -> TranslationResult
translateLoopBinding translate ctx recCtx lvl nextId initStmts lb body =
  case extractImmediateSelfCall lb.ident lvl (Array.length lb.fn.args) body of
    Just initArgs ->
      case tryEmitInlineLoop translate ctx recCtx nextId lb initArgs of
        Just lowered -> lowered
        Nothing -> emitLoopClosure translate ctx recCtx nextId initStmts lb body
    Nothing -> emitLoopClosure translate ctx recCtx nextId initStmts lb body

tryEmitInlineLoop
  :: Translate
  -> TranslationContext
  -> TranslationContext
  -> Int
  -> LoopBinding
  -> Array TcoExpr
  -> Maybe TranslationResult
tryEmitInlineLoop translate ctx recCtx nextId lb initArgs =
  let
    resInit = translateValues translate ctx nextId initArgs
    inlineParams = Array.mapWithIndex
      (\i p -> p <> "_il_" <> show nextId <> "_" <> show i)
      lb.fn.args
    inlineLoop =
      { ident: lb.name
      , params: inlineParams
      , varPrefix: "__tco_var_" <> lb.name <> "_" <> show nextId <> "_"
      , labelName: "tco_loop_" <> lb.name <> "_" <> show nextId
      , direct: ctx.allowDirect && not (containsNestedLoop lb.fn.body)
      , effectLoop: false
      }
    inlineCtx = (bindLocalVars (Array.zip lb.fn.args inlineParams) recCtx)
      { loops = [ inlineLoop ]
      , isTail = true
      , inEffectBlock = false
      , inEffectTail = false
      }
    resInline = translate inlineCtx resInit.nextId lb.fn.body
  in
    if not (mentionsVar lb.name resInline.stmts) && not (mentionsVar lb.name [ resInline.expr ]) then
      Just (buildInlineLoopResult inlineLoop inlineParams resInit resInline)
    else Nothing

buildInlineLoopResult
  :: LoopContext
  -> Array String
  -> TranslatedValues
  -> TranslationResult
  -> TranslationResult
buildInlineLoopResult inlineLoop inlineParams resInit resInline =
  let
    initAssigns =
      if inlineLoop.direct then
        Array.zipWith PhpAssign inlineParams resInit.exprs
      else
        Array.zipWith (\p e -> PhpAssign (inlineLoop.varPrefix <> p) e) inlineParams resInit.exprs
    prologue =
      if inlineLoop.direct then [ PhpLabel inlineLoop.labelName ]
      else
        [ PhpLabel inlineLoop.labelName ]
          <> map (\p -> PhpAssign p (PhpVar (inlineLoop.varPrefix <> p))) inlineParams
  in
    { stmts: resInit.stmts <> initAssigns <> prologue <> resInline.stmts
    , expr: resInline.expr
    , nextId: resInline.nextId
    }

emitLoopClosure
  :: Translate
  -> TranslationContext
  -> TranslationContext
  -> Int
  -> Array PhpExpr
  -> LoopBinding
  -> TcoExpr
  -> TranslationResult
emitLoopClosure translate ctx recCtx nextId initStmts lb body =
  let
    loop =
      { ident: lb.name
      , params: lb.fn.args
      , varPrefix: "__tco_var_" <> lb.name <> "_" <> show nextId <> "_"
      , labelName: "tco_loop_" <> lb.name <> "_" <> show nextId
      , direct: ctx.allowDirect && Array.null ctx.loops && not (containsNestedLoop lb.fn.body)
      , effectLoop: false
      }
    loopBound = foldl (flip Map.delete) recCtx.boundVars lb.fn.args
    fnBodyCtx = (clearDeforested recCtx)
      { boundVars = loopBound
      , loops = [ loop ]
      , isTail = true
      , inEffectBlock = false
      , inEffectTail = false
      }
    resFnBody = translate fnBodyCtx (nextId + 1) lb.fn.body
    loopBodyStmts = wrapLoopBody loop resFnBody
    allCaptures = loopClosureCaptures ctx recCtx lb loopBodyStmts
    types = extractFuncType lb.value
    params = zipArgsWithTypes lb.fn.args types
    returnType = getRetTypeWith ctx.knownDataAdts (Array.length lb.fn.args) types
    wrapper = PhpAssign lb.name (PhpFunction allCaptures params returnType loopBodyStmts)
    resBody = translate recCtx resFnBody.nextId body
  in
    { stmts: initStmts <> [ wrapper ] <> resBody.stmts
    , expr: resBody.expr
    , nextId: resBody.nextId
    }

loopClosureCaptures
  :: TranslationContext -> TranslationContext -> LoopBinding -> Array PhpExpr -> Array String
loopClosureCaptures ctx recCtx lb loopBodyStmts =
  let
    fvs = Array.fromFoldable (freeVars lb.value)
    mappedFvs = Array.filter
      (\v -> not (Array.elem v lb.fn.args) && (v /= lb.name || mentionsVar lb.name loopBodyStmts))
      (map (renameLocal recCtx) fvs)
    captures = Array.nub (map (captureVariable recCtx) mappedFvs)
    outerLoopCaptures = foldMap
      ( \outer -> map
          (\param -> "&" <> (if outer.direct then param else outer.varPrefix <> param))
          outer.params
      )
      ctx.loops
  in
    outerLoopCaptures <> captures

extractImmediateSelfCall :: Ident -> Level -> Int -> TcoExpr -> Maybe (Array TcoExpr)
extractImmediateSelfCall ident lvl arity body =
  if totalUsagesOf (TcoLocal (Just ident) lvl) (tcoAnalysisOf body) /= 1 then Nothing
  else case peelType body of
    TcoExpr _ (App _ _) ->
      let
        Tuple head allArgs = flattenApp body
      in
        if Array.length allArgs == arity && isSelfLocal ident lvl head then Just allArgs
        else Nothing
    TcoExpr _ (UncurriedApp fnExpr args)
      | Array.length args == arity && isSelfLocal ident lvl fnExpr -> Just args
    _ -> Nothing

isSelfLocal :: Ident -> Level -> TcoExpr -> Boolean
isSelfLocal targetId targetLvl expr = case peelType expr of
  TcoExpr _ (Local (Just id) l) -> id == targetId && l == targetLvl
  TcoExpr _ (Local Nothing l) -> l == targetLvl
  _ -> false

mentionsVar :: String -> Array PhpExpr -> Boolean
mentionsVar target = Array.any go
  where
  safeTarget = safeName target
  go = case _ of
    PhpVar v -> v == target
    PhpRaw raw ->
      String.contains (Pattern ("$" <> target)) raw
        || String.contains (Pattern ("$" <> safeTarget)) raw
    PhpFunction caps _ _ body ->
      Array.any (\c -> c == target || c == ("&" <> target)) caps || Array.any go body
    PhpCompactFunction caps _ _ body ->
      Array.any (\c -> c == target || c == ("&" <> target)) caps || Array.any go body
    other -> Array.any go (children other)

translateLetRecBindings
  :: Translate
  -> TranslationContext
  -> Level
  -> Int
  -> Array PhpExpr
  -> Array (Tuple Ident TcoExpr)
  -> TcoExpr
  -> TranslationResult
translateLetRecBindings translate recCtx lvl nextId initStmts bindings body =
  let
    accBinds = foldl
      ( \acc (Tuple ident val) ->
          let
            newName = renameLocal recCtx (localId (Just ident) lvl)
            res = translateValue translate recCtx acc.nextId val
          in
            { stmts: acc.stmts <> res.stmts <> [ PhpAssign newName res.expr ]
            , nextId: res.nextId
            }
      )
      { stmts: initStmts, nextId: nextId + 1 }
      bindings
    resBody = translate recCtx accBinds.nextId body
  in
    { stmts: accBinds.stmts <> resBody.stmts, expr: resBody.expr, nextId: resBody.nextId }
