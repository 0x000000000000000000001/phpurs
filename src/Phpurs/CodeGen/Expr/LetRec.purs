-- | Lower local `LetRec` bindings into inline TCO loops, loop closures, or
-- | mutually recursive PHP local assignments.
module Phpurs.CodeGen.Expr.LetRec
  ( translateLetRec
  ) where

import Prelude

import Data.Array as Array
import Data.Array.NonEmpty (toArray)
import Data.Array.NonEmpty as NEA
import Data.Foldable (foldMap, foldl)
import Data.Map as Map
import Data.Maybe (Maybe(..))
import Data.Newtype (unwrap)
import Data.Tuple (Tuple(..))
import Phpurs.CodeGen.Bindings (extractUncurriedAbs)
import Phpurs.CodeGen.Context (LoopContext, TranslationContext, TranslationResult)
import Phpurs.CodeGen.Expr.Support
  ( Translate
  , captureVariable
  , renameLocal
  , totalUsagesOf
  , translateValue
  , translateValues
  )
import Phpurs.CodeGen.Tco (containsNestedLoop, wrapLoopBody)
import Phpurs.CodeGen.Types (extractFuncType, getRetTypeWith, zipArgsWithTypes)
import Phpurs.PhpAst (PhpExpr(..))
import Phpurs.PhpAst.Traversal (children)
import PureScript.Backend.Optimizer.Codegen.Tco (TcoExpr(..), TcoRef(..), tcoAnalysisOf)
import PureScript.Backend.Optimizer.CoreFn (Ident)
import PureScript.Backend.Optimizer.FreeVars (localId)
import PureScript.Backend.Optimizer.Syntax (BackendSyntax(..), Level)

type LoopBinding =
  { ident :: Ident
  , name :: String
  , value :: TcoExpr
  , fn :: { args :: Array String, body :: TcoExpr, fvs :: Array String }
  }

translateLetRec
  :: Translate
  -> TranslationContext
  -> Int
  -> TcoExpr
  -> Level
  -> NEA.NonEmptyArray (Tuple Ident TcoExpr)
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
    newBound = foldl (\acc pair -> Map.insert pair.oldName pair.newName acc) ctx.boundVars
      oldNewPairs
    recCtx = ctx
      { recursiveVars = ctx.recursiveVars <> map _.newName oldNewPairs
      , boundVars = newBound
      }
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
    inlineBound = foldl
      (\m (Tuple oldP newP) -> Map.insert oldP newP m)
      recCtx.boundVars
      (Array.zip lb.fn.args inlineParams)
    inlineLoop =
      { ident: lb.name
      , params: inlineParams
      , varPrefix: "__tco_var_" <> lb.name <> "_" <> show nextId <> "_"
      , labelName: "tco_loop_" <> lb.name <> "_" <> show nextId
      , direct: ctx.allowDirect && not (containsNestedLoop lb.fn.body)
      , effectLoop: false
      }
    resInline = translate
      ( recCtx
          { boundVars = inlineBound
          , loops = [ inlineLoop ]
          , isTail = true
          , inEffectBlock = false
          }
      )
      resInit.nextId
      lb.fn.body
  in
    if not (mentionsVar lb.name resInline.stmts) && not (mentionsVar lb.name [ resInline.expr ]) then
      Just (buildInlineLoopResult inlineLoop inlineParams resInit resInline)
    else Nothing

buildInlineLoopResult
  :: LoopContext
  -> Array String
  -> { stmts :: Array PhpExpr, exprs :: Array PhpExpr, nextId :: Int }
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
    resFnBody = translate
      (recCtx { boundVars = loopBound, loops = [ loop ], isTail = true, inEffectBlock = false })
      nextId
      lb.fn.body
    loopBodyStmts = wrapLoopBody loop resFnBody
    allCaptures = loopClosureCaptures ctx recCtx lb loopBodyStmts
    types = extractFuncType lb.value
    params = zipArgsWithTypes lb.fn.args types
    returnType = getRetTypeWith ctx.knownDataAdts (Array.length lb.fn.args) types
    wrapper = PhpAssign lb.name (PhpFunction allCaptures params returnType loopBodyStmts)
    resBody = translate recCtx (nextId + 1) body
  in
    { stmts: initStmts <> [ wrapper ] <> resBody.stmts
    , expr: resBody.expr
    , nextId: resBody.nextId
    }

loopClosureCaptures
  :: TranslationContext -> TranslationContext -> LoopBinding -> Array PhpExpr -> Array String
loopClosureCaptures ctx recCtx lb loopBodyStmts =
  let
    mappedFvs = Array.filter
      (\v -> not (Array.elem v lb.fn.args) && (v /= lb.name || mentionsVar lb.name loopBodyStmts))
      (map (renameLocal recCtx) lb.fn.fvs)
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
  else case peelTco body of
    App _ _ ->
      let
        Tuple head allArgs = collectFlatTcoApps body
      in
        if Array.length allArgs == arity && isSelfLocal ident lvl head then Just allArgs
        else Nothing
    UncurriedApp fnExpr args
      | Array.length args == arity && isSelfLocal ident lvl fnExpr -> Just args
    _ -> Nothing

collectFlatTcoApps :: TcoExpr -> Tuple TcoExpr (Array TcoExpr)
collectFlatTcoApps e = case peelTco e of
  App fnExpr args ->
    let
      Tuple h earlier = collectFlatTcoApps fnExpr
    in
      Tuple h (earlier <> toArray args)
  _ -> Tuple e []

peelTco :: TcoExpr -> BackendSyntax TcoExpr
peelTco (TcoExpr _ s) = case s of
  Typed _ inner -> peelTco inner
  TypeApp inner _ -> peelTco inner
  _ -> s

isSelfLocal :: Ident -> Level -> TcoExpr -> Boolean
isSelfLocal targetId targetLvl expr = case peelTco expr of
  Local (Just id) l -> id == targetId && l == targetLvl
  Local Nothing l -> l == targetLvl
  _ -> false

mentionsVar :: String -> Array PhpExpr -> Boolean
mentionsVar target = Array.any go
  where
  go = case _ of
    PhpVar v -> v == target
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
