-- | Unboxed worker clone construction: rewrites product return paths into
-- | field-0 return + `&` out-parameter writes, strips now-dead CAF inits, and
-- | rewrites internal non-escaping call sites.
module Phpurs.PhpPass.ReturnUnbox.UnboxBody
  ( buildUnboxedClone
  ) where

import Prelude

import Data.Array as A
import Data.Foldable (any, foldl)
import Data.Map (Map)
import Data.Map as Map
import Data.Maybe (Maybe(..))
import Data.Set (Set)
import Data.Set as Set
import Phpurs.PhpAst (PhpDecl, PhpExpr(..))
import Phpurs.PhpPass.ReturnUnbox.CafCleanup (stripDeadCafs)
import Phpurs.PhpPass.ReturnUnbox.RewriteCalls (rewriteCallStmts)
import Phpurs.PhpPass.ReturnUnbox.Support
  ( FnInfo
  , ProductSig
  , UnboxTarget
  , collectTopReturns
  , collectTrackedVars
  , matchLocalCall
  , mentionsVarInExpr
  , outParamPrefix
  , unboxSuffix
  )

type UnboxCtx =
  { ns :: Array String
  , localToId :: Map String String
  , targets :: Map String UnboxTarget
  , fn :: FnInfo
  , tracked :: Set String
  , sig :: ProductSig
  , outNames :: Array String
  , outVars :: Array PhpExpr
  }

type UnboxResult =
  { stmts :: Array PhpExpr
  , used :: Set String
  }

-- | Build the unboxed `PhpPrivateFunction` clone for a proven product-returning function.
buildUnboxedClone
  :: Array String
  -> Map String String
  -> Map String UnboxTarget
  -> FnInfo
  -> Maybe { declId :: String, decl :: PhpDecl, used :: Set String }
buildUnboxedClone ns localToId targets fn = case Map.lookup fn.declId targets of
  Nothing -> Nothing
  Just target ->
    let
      paramSet = Set.fromFoldable (map _.name fn.args)
      returns = collectTopReturns fn.body
    in
      case collectTrackedVars paramSet fn returns of
        Nothing -> Nothing
        Just { tracked } ->
          let
            numOut = target.sig.numFields - 1
            outNames = map (\i -> outParamPrefix <> show i) (A.range 1 numOut)
            outParams = map (\name -> { name, type_: "&" }) outNames
            outVars = map PhpVar outNames
            cloneArgs = map (\a -> a { type_ = "" }) fn.args <> outParams
            ctx = { ns, localToId, targets, fn, tracked, sig: target.sig, outNames, outVars }
            -- Step 1: rewrite return sites & tracked assignments in body to write
            -- field 0 into the return value and fields 1..k into out-parameters.
            unboxedRes = unboxBodyStmts ctx fn.body
            -- Drop dead CAF init statements for CAF vars no longer referenced.
            cleanedStmts = stripDeadCafs fn.cafs unboxedRes.stmts
            -- Step 2: rewrite non-escaping intra-module call sites inside the clone body.
            cloneOutside = Set.fromFoldable (map _.name cloneArgs)
            rewritten = rewriteCallStmts ns localToId targets cloneOutside 0 cleanedStmts
          in
            Just
              { declId: fn.declId
              , decl:
                  { identifier: fn.declId <> unboxSuffix
                  , expression: PhpPrivateFunction (fn.funcName <> unboxSuffix) cloneArgs ""
                      rewritten.stmts
                  }
              , used: Set.union unboxedRes.used rewritten.used
              }

unboxBodyStmts :: UnboxCtx -> Array PhpExpr -> UnboxResult
unboxBodyStmts ctx = foldl (unboxStmt ctx) { stmts: [], used: Set.empty }

unboxStmt :: UnboxCtx -> UnboxResult -> PhpExpr -> UnboxResult
unboxStmt ctx acc stmt = case stmt of
  PhpAssign v PhpNull | Set.member v ctx.tracked ->
    acc { stmts = A.snoc acc.stmts stmt }
  PhpAssign v rhs | Set.member v ctx.tracked -> case emitFieldWrites ctx (Just v) rhs of
    Just res -> { stmts: acc.stmts <> res.stmts, used: Set.union acc.used res.used }
    Nothing -> acc { stmts = A.snoc acc.stmts stmt }
  PhpReturn (PhpVar v) | Set.member v ctx.tracked ->
    acc { stmts = A.snoc acc.stmts stmt }
  PhpReturn rhs -> case emitFieldWrites ctx Nothing rhs of
    Just res -> { stmts: acc.stmts <> res.stmts, used: Set.union acc.used res.used }
    Nothing -> acc { stmts = A.snoc acc.stmts stmt }
  PhpIf cond t e ->
    let
      rt = unboxBodyStmts ctx t
      re = unboxBodyStmts ctx e
    in
      { stmts: A.snoc acc.stmts (PhpIf cond rt.stmts re.stmts)
      , used: Set.union acc.used (Set.union rt.used re.used)
      }
  PhpWhile cond b ->
    let
      rb = unboxBodyStmts ctx b
    in
      { stmts: A.snoc acc.stmts (PhpWhile cond rb.stmts)
      , used: Set.union acc.used rb.used
      }
  PhpSwitch subj cases def -> unboxSwitch ctx acc subj cases def
  other -> acc { stmts = A.snoc acc.stmts other }

unboxSwitch
  :: UnboxCtx
  -> UnboxResult
  -> PhpExpr
  -> Array { matchCases :: Array PhpExpr, stmts :: Array PhpExpr }
  -> Maybe (Array PhpExpr)
  -> UnboxResult
unboxSwitch ctx acc subj cases def =
  let
    rc = foldl
      ( \a c ->
          let
            r = unboxBodyStmts ctx c.stmts
          in
            { cases: A.snoc a.cases (c { stmts = r.stmts }), used: Set.union a.used r.used }
      )
      { cases: [], used: acc.used }
      cases
    rdef = case def of
      Just d ->
        let
          rd = unboxBodyStmts ctx d
        in
          { def: Just rd.stmts, used: Set.union rc.used rd.used }
      Nothing -> { def: Nothing, used: rc.used }
  in
    { stmts: A.snoc acc.stmts (PhpSwitch subj rc.cases rdef.def), used: rdef.used }

emitFieldWrites :: UnboxCtx -> Maybe String -> PhpExpr -> Maybe UnboxResult
emitFieldWrites ctx mbTarget rhs = case rhs of
  PhpNew cls args | cls == ctx.sig.cls && A.length args == ctx.sig.numFields ->
    emitArgs ctx mbTarget args
  PhpVar v | Just caf <- Map.lookup v ctx.fn.cafs, caf.cls == ctx.sig.cls ->
    emitArgs ctx mbTarget caf.args
  PhpVar v | Set.member v ctx.tracked -> case mbTarget of
    Just tv -> Just { stmts: [ PhpAssign tv (PhpVar v) ], used: Set.empty }
    Nothing -> Just { stmts: [ PhpReturn (PhpVar v) ], used: Set.empty }
  _ -> case matchLocalCall ctx.ns ctx.localToId rhs of
    Just { targetId, args }
      | Just peer <- Map.lookup targetId ctx.targets
      , peer.sig == ctx.sig
      , A.length args == peer.arity ->
          let
            call = PhpNamedCall peer.unboxedPhpName (args <> ctx.outVars)
            stmt = case mbTarget of
              Just tv -> PhpAssign tv call
              Nothing -> PhpReturn call
          in
            Just { stmts: [ stmt ], used: Set.singleton targetId }
    _ -> Nothing

emitArgs :: UnboxCtx -> Maybe String -> Array PhpExpr -> Maybe UnboxResult
emitArgs ctx mbTarget args = case A.uncons args of
  Nothing -> Nothing
  Just { head: e0, tail: restArgs } ->
    let
      outWrites = A.zipWith PhpAssign ctx.outNames restArgs
    in
      case mbTarget of
        Just tv ->
          if any (mentionsVarInExpr tv) restArgs then
            let
              tmp = outParamPrefix <> "0"
            in
              Just
                { stmts: [ PhpAssign tmp e0 ] <> outWrites <> [ PhpAssign tv (PhpVar tmp) ]
                , used: Set.empty
                }
          else
            Just { stmts: [ PhpAssign tv e0 ] <> outWrites, used: Set.empty }
        Nothing ->
          let
            tmp = outParamPrefix <> "0"
          in
            Just
              { stmts: [ PhpAssign tmp e0 ] <> outWrites <> [ PhpReturn (PhpVar tmp) ]
              , used: Set.empty
              }
