-- | Specialized clone construction, dispatch-guard insertion, and ordering
-- | comparison rewriting for `Phpurs.PhpPass.OrdSpec`.
module Phpurs.PhpPass.OrdSpec.Rewrite
  ( buildCloneA
  , buildCloneB
  , guardDecl
  ) where

import Prelude

import Data.Array as A
import Data.Foldable (foldl)
import Data.Map (Map)
import Data.Map as Map
import Data.Maybe (Maybe(..))
import Data.Set as Set
import Phpurs.PhpAst (PhpDecl, PhpExpr(..))
import Phpurs.PhpAst.Traversal (mapChildren)
import Phpurs.PhpPass.OrdSpec.Pairs (modeOrdCond, modeOrdCondNeg)
import Phpurs.PhpPass.OrdSpec.Subst (substOrdVar)
import Phpurs.PhpPass.OrdSpec.Support
  ( FnInfo
  , LeadingSpec
  , OrdMode(..)
  , SpecTarget
  , cloneSuffix
  , dropAt
  , isAssignedInStmts
  , isOrdClass
  , matchCall2
  , matchPeerCall
  , mentionsVarInExpr
  , modeSuffix
  , nativeCmpCheck
  , pairCloneSuffix
  , pairCmpCheck
  )

type RewriteCtx =
  { mode :: OrdMode
  , ns :: Array String
  , localToId :: Map String String
  , specA :: Map String SpecTarget
  , cVar :: String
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
        ctx = { mode, ns, localToId, specA, cVar: cArg.name }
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
      ctx = { mode, ns, localToId, specA, cVar: b.cVar }
      cloneBody = (rewriteBlock ctx 0 b.restStmts).stmts
    in
      Just
        { identifier: fn.declId <> suffix
        , expression: PhpPrivateFunction (b.funcName <> suffix) cloneArgs "" cloneBody
        }

-- | Insert the single pointer-identity dispatch guard at the entry of an
-- | original function specialized in Phase A or Phase B, or hoist dispatch into
-- | a 2-statement dictionary-unwrapping wrapper calling a Phase A peer.
guardDecl
  :: Array String
  -> Map String String
  -> Map String SpecTarget
  -> Map String LeadingSpec
  -> PhpDecl
  -> PhpDecl
guardDecl ns localToId specA specB decl = case Map.lookup decl.identifier specA of
  Just t -> case decl.expression of
    PhpNativeFunction name args ret body ->
      decl { expression = PhpNativeFunction name args ret (prependGuardA ns t args body) }
    PhpUncurriedFunction name args ret body ->
      decl { expression = PhpUncurriedFunction name args ret (prependGuardA ns t args body) }
    PhpPrivateFunction name args ret body ->
      decl { expression = PhpPrivateFunction name args ret (prependGuardA ns t args body) }
    _ -> decl
  Nothing -> case Map.lookup decl.identifier specB of
    Just b -> case decl.expression of
      PhpNativeFunction name args ret _ ->
        decl { expression = PhpNativeFunction name args ret (prependGuardB ns b) }
      PhpUncurriedFunction name args ret _ ->
        decl { expression = PhpUncurriedFunction name args ret (prependGuardB ns b) }
      PhpPrivateFunction name args ret _ ->
        decl { expression = PhpPrivateFunction name args ret (prependGuardB ns b) }
      _ -> decl
    Nothing -> guardForwardWrapper ns localToId specA decl

guardForwardWrapper
  :: Array String -> Map String String -> Map String SpecTarget -> PhpDecl -> PhpDecl
guardForwardWrapper ns localToId specA decl = case decl.expression of
  PhpNativeFunction name args ret body ->
    case tryGuardForwardBody ns localToId specA args body of
      Just body' -> decl { expression = PhpNativeFunction name args ret body' }
      Nothing -> decl
  PhpUncurriedFunction name args ret body ->
    case tryGuardForwardBody ns localToId specA args body of
      Just body' -> decl { expression = PhpUncurriedFunction name args ret body' }
      Nothing -> decl
  _ -> decl

tryGuardForwardBody
  :: Array String
  -> Map String String
  -> Map String SpecTarget
  -> Array { name :: String, type_ :: String }
  -> Array PhpExpr
  -> Maybe (Array PhpExpr)
tryGuardForwardBody ns localToId specA args = case _ of
  [ initStmt@(PhpAssign cVar rhs), retStmt@(PhpReturn call) ]
    | Just dictParam <- matchCompareProp rhs
    , A.any (\a -> a.name == dictParam) args
    , not (A.any (\a -> a.name == cVar) args)
    , Just { targetId, args: flatArgs } <- matchPeerCall ns localToId call
    , Just t <- Map.lookup targetId specA
    , A.length flatArgs == t.arity
    , A.index flatArgs t.paramIdx == Just (PhpVar cVar) ->
        let
          otherArgs = dropAt t.paramIdx flatArgs
          cloneTarget = PhpGlobalVar (Just ns) (t.localName <> cloneSuffix)
          pairTarget = PhpGlobalVar (Just ns) (t.localName <> pairCloneSuffix)
          guard = PhpIf (nativeCmpCheck cVar) [ PhpReturn (PhpCall cloneTarget otherArgs) ] []
          pairGuard = PhpIf (pairCmpCheck cVar) [ PhpReturn (PhpCall pairTarget otherArgs) ] []
        in
          if A.any (mentionsVarInExpr cVar) otherArgs then Nothing
          else Just [ initStmt, guard, pairGuard, retStmt ]
  _ -> Nothing
  where
  matchCompareProp = case _ of
    PhpRecordAccess (PhpVar v) "compare" -> Just v
    PhpPropertyAccess (PhpVar v) "compare" -> Just v
    _ -> Nothing

prependGuardA
  :: Array String
  -> SpecTarget
  -> Array { name :: String, type_ :: String }
  -> Array PhpExpr
  -> Array PhpExpr
prependGuardA ns t args body = case A.index args t.paramIdx of
  Nothing -> body
  Just cArg ->
    let
      callArgs = map (PhpVar <<< _.name) (dropAt t.paramIdx args)
      cloneTarget = PhpGlobalVar (Just ns) (t.localName <> cloneSuffix)
      pairTarget = PhpGlobalVar (Just ns) (t.localName <> pairCloneSuffix)
      guard = PhpIf (nativeCmpCheck cArg.name) [ PhpReturn (PhpCall cloneTarget callArgs) ] []
      pairGuard = PhpIf (pairCmpCheck cArg.name) [ PhpReturn (PhpCall pairTarget callArgs) ] []
    in
      [ guard, pairGuard ] <> body

prependGuardB :: Array String -> LeadingSpec -> Array PhpExpr
prependGuardB ns b =
  let
    callArgs = map (PhpVar <<< _.name) b.usedArgs
    cloneTarget = PhpGlobalVar (Just ns) (b.localName <> cloneSuffix)
    pairTarget = PhpGlobalVar (Just ns) (b.localName <> pairCloneSuffix)
    guard = PhpIf (nativeCmpCheck b.cVar) [ PhpReturn (PhpCall cloneTarget callArgs) ] []
    pairGuard = PhpIf (pairCmpCheck b.cVar) [ PhpReturn (PhpCall pairTarget callArgs) ] []
  in
    [ b.initStmt, guard, pairGuard ] <> b.restStmts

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
    ra = bindIfNeeded "a" nextId a' rest
    rb = bindIfNeeded "b" ra.nextId b' rest
    rPair = case ctx.mode of
      OrdPrim ->
        { bind: []
        , subbed: substOrdVar
            { mode: OrdPrim, ordVar, aRef: ra.ref, bRef: rb.ref, mbPair0: Nothing }
            rest
        , nextId: rb.nextId
        }
      OrdPair ->
        let
          a0Var = "__ord_a0_" <> show rb.nextId
          b0Var = "__ord_b0_" <> show (rb.nextId + 1)
          pairBinds =
            [ PhpAssign a0Var (PhpPropertyAccess ra.ref "value0")
            , PhpAssign b0Var (PhpPropertyAccess rb.ref "value0")
            ]
          pairInfo = Just { a0: PhpVar a0Var, b0: PhpVar b0Var }
        in
          { bind: pairBinds
          , subbed: substOrdVar
              { mode: OrdPair, ordVar, aRef: ra.ref, bRef: rb.ref, mbPair0: pairInfo }
              rest
          , nextId: rb.nextId + 2
          }
    rRest = rewriteBlock ctx rPair.nextId rPair.subbed
  in
    { stmts: ra.bind <> rb.bind <> rPair.bind <> rRest.stmts, nextId: rRest.nextId }

bindIfNeeded
  :: String
  -> Int
  -> PhpExpr
  -> Array PhpExpr
  -> { bind :: Array PhpExpr, ref :: PhpExpr, nextId :: Int }
bindIfNeeded tag nextId expr rest = case expr of
  PhpVar v | not (isAssignedInStmts v rest) -> { bind: [], ref: expr, nextId }
  PhpInt _ -> { bind: [], ref: expr, nextId }
  PhpNumber _ -> { bind: [], ref: expr, nextId }
  PhpString _ -> { bind: [], ref: expr, nextId }
  PhpBoolean _ -> { bind: [], ref: expr, nextId }
  PhpNull -> { bind: [], ref: expr, nextId }
  _ ->
    let
      tmp = "__ord_" <> tag <> "_" <> show nextId
    in
      { bind: [ PhpAssign tmp expr ], ref: PhpVar tmp, nextId: nextId + 1 }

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
          modeOrdCondNeg ctx.mode cls (go a) (go b)
    PhpInstanceOf inner cls
      | isOrdClass cls
      , Just { a, b } <- matchCall2 ctx.cVar inner ->
          modeOrdCond ctx.mode Set.empty cls (go a) (go b) Nothing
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
    PhpFunction caps args ret body ->
      PhpFunction caps args ret (rewriteBlock ctx 0 body).stmts
    PhpCompactFunction caps args ret body ->
      PhpCompactFunction caps args ret (rewriteBlock ctx 0 body).stmts
    PhpTryCatch _ _ _ -> expr
    PhpCompactLoop _ _ _ _ -> expr
    PhpNativeFunction _ _ _ _ -> expr
    PhpUncurriedFunction _ _ _ _ -> expr
    PhpPrivateFunction _ _ _ _ -> expr
    PhpGlobalAssign _ _ -> expr
    _ -> mapChildren go expr
