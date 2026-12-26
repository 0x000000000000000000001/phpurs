-- | Specialized clone construction and ordering comparison rewriting for
-- | `Phpurs.PhpPass.OrdSpec`.
module Phpurs.PhpPass.OrdSpec.Rewrite
  ( buildCloneA
  , buildCloneB
  ) where

import Prelude

import Data.Array as A
import Data.Foldable (foldl)
import Data.Map (Map)
import Data.Map as Map
import Data.Maybe (Maybe(..))
import Data.Set (Set)
import Data.Set as Set
import Phpurs.PhpAst (PhpDecl, PhpExpr(..))
import Phpurs.PhpAst.Analysis (allMentionedVars)
import Phpurs.PhpAst.Traversal (mapChildren)
import Phpurs.PhpPass.OrdSpec.Pairs (modeOrdCond, modeOrdCondNeg)
import Phpurs.PhpPass.OrdSpec.Subst (substOrdVar)
import Phpurs.PhpPass.OrdSpec.Support
  ( FnInfo
  , LeadingSpec
  , OrdExtra(..)
  , OrdMode(..)
  , SpecTarget
  , dropAt
  , isAssignedInStmts
  , isOrdClass
  , matchCall2
  , matchPeerCall
  , modeSuffix
  )

type RewriteCtx =
  { mode :: OrdMode
  , ns :: Array String
  , localToId :: Map String String
  , specA :: Map String SpecTarget
  , cVar :: String
  , usedVars :: Set String
  }

-- | Build a specialized `PhpPrivateFunction` clone for a Phase A function.
buildCloneA
  :: OrdMode
  -> Array String
  -> Map String String
  -> Map String SpecTarget
  -> FnInfo
  -> Maybe PhpDecl
buildCloneA mode ns localToId specA fn = case Map.lookup fn.declId specA of
  Nothing -> Nothing
  Just t -> case A.index fn.args t.paramIdx of
    Nothing -> Nothing
    Just cArg ->
      let
        suffix = modeSuffix mode
        cloneArgs = map (\a -> a { type_ = "" }) (dropAt t.paramIdx fn.args)
        usedVars = Set.union (Set.fromFoldable (map _.name fn.args)) (allMentionedVars fn.body)
        ctx = { mode, ns, localToId, specA, cVar: cArg.name, usedVars }
        cloneBody = (rewriteBlock ctx 0 fn.body).stmts
      in
        Just
          { identifier: fn.declId <> suffix
          , expression: PhpPrivateFunction (fn.funcName <> suffix) cloneArgs "" cloneBody
          }

-- | Build a specialized `PhpPrivateFunction` clone for a Phase B function.
buildCloneB
  :: OrdMode
  -> Array String
  -> Map String String
  -> Map String SpecTarget
  -> Map String LeadingSpec
  -> FnInfo
  -> Maybe PhpDecl
buildCloneB mode ns localToId specA specB fn = case Map.lookup fn.declId specB of
  Nothing -> Nothing
  Just b ->
    let
      suffix = modeSuffix mode
      cloneArgs = map (\a -> a { type_ = "" }) b.usedArgs
      usedVars = Set.union (Set.fromFoldable (map _.name b.usedArgs)) (allMentionedVars b.restStmts)
      ctx = { mode, ns, localToId, specA, cVar: b.cVar, usedVars }
      cloneBody = (rewriteBlock ctx 0 b.restStmts).stmts
    in
      Just
        { identifier: fn.declId <> suffix
        , expression: PhpPrivateFunction (b.funcName <> suffix) cloneArgs "" cloneBody
        }

freshOrdVar :: Set String -> String -> Int -> { name :: String, nextId :: Int }
freshOrdVar used prefix = go
  where
  go n =
    let
      cand = prefix <> show n
    in
      if Set.member cand used then go (n + 1)
      else { name: cand, nextId: n + 1 }

-- | Rewrite a statement block for the specialized comparator clone, threading an
-- | explicit temporary counter without monadic boxing.
rewriteBlock :: RewriteCtx -> Int -> Array PhpExpr -> { stmts :: Array PhpExpr, nextId :: Int }
rewriteBlock ctx nextId stmts = case A.uncons stmts of
  Nothing -> { stmts: [], nextId }
  Just { head: stmt, tail: rest } -> case stmt of
    PhpAssign ordVar rhs | Just { a, b } <- matchCall2 ctx.cVar rhs ->
      rewriteOrdAssign ctx nextId ordVar a b rest
    _ ->
      let
        rStmt = rewriteStmt ctx nextId stmt
        rRest = rewriteBlock ctx rStmt.nextId rest
      in
        { stmts: A.cons rStmt.stmt rRest.stmts, nextId: rRest.nextId }

rewriteOrdAssign
  :: RewriteCtx
  -> Int
  -> String
  -> PhpExpr
  -> PhpExpr
  -> Array PhpExpr
  -> { stmts :: Array PhpExpr, nextId :: Int }
rewriteOrdAssign ctx nextId ordVar a b rest =
  let
    a' = rewriteExpr ctx a
    b' = rewriteExpr ctx b
  in
    case ctx.mode of
      OrdStr ->
        let
          cmpRes = freshOrdVar ctx.usedVars "__ord_c_" nextId
          cmpBind = [ PhpAssign cmpRes.name (PhpNamedCall "\\strcmp" [ a', b' ]) ]
          subbed = substOrdVar
            { mode: OrdStr, ordVar, aRef: a', bRef: b', extra: StrCmp (PhpVar cmpRes.name) }
            rest
          rRest = rewriteBlock ctx cmpRes.nextId subbed
        in
          { stmts: cmpBind <> rRest.stmts, nextId: rRest.nextId }
      OrdPrim ->
        let
          ra = bindIfNeeded ctx.usedVars "a" nextId a' rest
          rb = bindIfNeeded ctx.usedVars "b" ra.nextId b' rest
          subbed = substOrdVar
            { mode: OrdPrim, ordVar, aRef: ra.ref, bRef: rb.ref, extra: NoExtra }
            rest
          rRest = rewriteBlock ctx rb.nextId subbed
        in
          { stmts: ra.bind <> rb.bind <> rRest.stmts, nextId: rRest.nextId }
      OrdPair ->
        let
          ra = bindIfNeeded ctx.usedVars "a" nextId a' rest
          rb = bindIfNeeded ctx.usedVars "b" ra.nextId b' rest
          a0Res = freshOrdVar ctx.usedVars "__ord_a0_" rb.nextId
          b0Res = freshOrdVar ctx.usedVars "__ord_b0_" a0Res.nextId
          pairBinds =
            [ PhpAssign a0Res.name (PhpPropertyAccess ra.ref "value0")
            , PhpAssign b0Res.name (PhpPropertyAccess rb.ref "value0")
            ]
          extra = PairHead { a0: PhpVar a0Res.name, b0: PhpVar b0Res.name }
          subbed = substOrdVar
            { mode: OrdPair, ordVar, aRef: ra.ref, bRef: rb.ref, extra }
            rest
          rRest = rewriteBlock ctx b0Res.nextId subbed
        in
          { stmts: ra.bind <> rb.bind <> pairBinds <> rRest.stmts, nextId: rRest.nextId }

bindIfNeeded
  :: Set String
  -> String
  -> Int
  -> PhpExpr
  -> Array PhpExpr
  -> { bind :: Array PhpExpr, ref :: PhpExpr, nextId :: Int }
bindIfNeeded usedVars tag nextId expr rest = case expr of
  PhpVar v | not (isAssignedInStmts v rest) -> { bind: [], ref: expr, nextId }
  PhpInt _ -> { bind: [], ref: expr, nextId }
  PhpNumber _ -> { bind: [], ref: expr, nextId }
  PhpString _ -> { bind: [], ref: expr, nextId }
  PhpBoolean _ -> { bind: [], ref: expr, nextId }
  PhpNull -> { bind: [], ref: expr, nextId }
  _ ->
    let
      res = freshOrdVar usedVars ("__ord_" <> tag <> "_") nextId
    in
      { bind: [ PhpAssign res.name expr ], ref: PhpVar res.name, nextId: res.nextId }

rewriteStmt :: RewriteCtx -> Int -> PhpExpr -> { stmt :: PhpExpr, nextId :: Int }
rewriteStmt ctx nextId = case _ of
  PhpIf cond t e ->
    let
      rt = rewriteBlock ctx nextId t
      re = rewriteBlock ctx rt.nextId e
    in
      { stmt: PhpIf (rewriteExpr ctx cond) rt.stmts re.stmts, nextId: re.nextId }
  PhpWhile cond b ->
    let
      rb = rewriteBlock ctx nextId b
    in
      { stmt: PhpWhile (rewriteExpr ctx cond) rb.stmts, nextId: rb.nextId }
  PhpSwitch subj cases def -> rewriteSwitchStmt ctx nextId subj cases def
  other -> { stmt: rewriteExpr ctx other, nextId }

rewriteSwitchStmt
  :: RewriteCtx
  -> Int
  -> PhpExpr
  -> Array { matchCases :: Array PhpExpr, stmts :: Array PhpExpr }
  -> Maybe (Array PhpExpr)
  -> { stmt :: PhpExpr, nextId :: Int }
rewriteSwitchStmt ctx nextId subj cases def =
  let
    rCases = foldl
      ( \acc c ->
          let
            r = rewriteBlock ctx acc.nextId c.stmts
          in
            { cases: A.snoc acc.cases
                { matchCases: map (rewriteExpr ctx) c.matchCases, stmts: r.stmts }
            , nextId: r.nextId
            }
      )
      { cases: [], nextId }
      cases
    rDef = case def of
      Just d ->
        let
          r = rewriteBlock ctx rCases.nextId d
        in
          { def: Just r.stmts, nextId: r.nextId }
      Nothing -> { def: Nothing, nextId: rCases.nextId }
  in
    { stmt: PhpSwitch (rewriteExpr ctx subj) rCases.cases rDef.def, nextId: rDef.nextId }

rewriteExpr :: RewriteCtx -> PhpExpr -> PhpExpr
rewriteExpr ctx = go
  where
  suffix = modeSuffix ctx.mode
  go expr = case expr of
    PhpUnaryOp "!" (PhpInstanceOf inner cls)
      | isOrdClass cls
      , Just { a, b } <- matchCall2 ctx.cVar inner ->
          modeOrdCondNeg ctx.mode cls (go a) (go b) NoExtra
    PhpInstanceOf inner cls
      | isOrdClass cls
      , Just { a, b } <- matchCall2 ctx.cVar inner ->
          modeOrdCond ctx.mode Set.empty cls (go a) (go b) NoExtra
    PhpCall fn args -> case matchPeerCall ctx.ns ctx.localToId expr of
      Just { targetId, args: flatArgs }
        | Just t <- Map.lookup targetId ctx.specA
        , A.length flatArgs == t.arity
        , A.index flatArgs t.paramIdx == Just (PhpVar ctx.cVar) ->
            let
              newArgs = map go (dropAt t.paramIdx flatArgs)
              target = PhpGlobalVar (Just ctx.ns) (t.localName <> suffix)
            in
              PhpCall target newArgs
      _ -> PhpCall (go fn) (map go args)
    -- `Detect`/`Validate` guarantee `ctx.cVar` is never captured by nested
    -- closures, so closures are strict scope barriers (avoiding shadowing bugs).
    PhpFunction _ _ _ _ -> expr
    PhpCompactFunction _ _ _ _ -> expr
    PhpTryCatch _ _ _ -> expr
    PhpCompactLoop _ _ _ _ -> expr
    PhpNativeFunction _ _ _ _ -> expr
    PhpUncurriedFunction _ _ _ _ -> expr
    PhpPrivateFunction _ _ _ _ -> expr
    PhpGlobalAssign _ _ -> expr
    _ -> mapChildren go expr
