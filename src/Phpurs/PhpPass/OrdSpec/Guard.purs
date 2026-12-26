-- | Dispatch-guard insertion for `Phpurs.PhpPass.OrdSpec`: prepends single
-- | pointer-identity guards at Phase A/B entry points and hoists dispatch into
-- | 2-statement dictionary-unwrapping wrappers calling Phase A peers.
module Phpurs.PhpPass.OrdSpec.Guard
  ( guardDecl
  ) where

import Prelude

import Data.Array as A
import Data.Map (Map)
import Data.Map as Map
import Data.Maybe (Maybe(..))
import Phpurs.PhpAst (PhpDecl, PhpExpr(..))
import Phpurs.PhpPass.OrdSpec.Support
  ( LeadingSpec
  , SpecTarget
  , cloneSuffix
  , dropAt
  , matchCompareProp
  , matchPeerCall
  , mentionsVarInExpr
  , nativeCmpCheck
  , pairCloneSuffix
  , pairCmpCheck
  , strCloneSuffix
  , strCmpCheck
  )

-- | Build the pointer-identity dispatch guards (non-string primitive, string
-- | via `\strcmp`, then lexicographic primitive pair) delegating to specialized clones.
buildDispatchGuards
  :: Array String -> String -> String -> Array PhpExpr -> Array PhpExpr
buildDispatchGuards ns localName cVar callArgs =
  let
    cloneTarget = PhpGlobalVar (Just ns) (localName <> cloneSuffix)
    strTarget = PhpGlobalVar (Just ns) (localName <> strCloneSuffix)
    pairTarget = PhpGlobalVar (Just ns) (localName <> pairCloneSuffix)
    nativeGuard = PhpIf (nativeCmpCheck cVar) [ PhpReturn (PhpCall cloneTarget callArgs) ] []
    strGuard = PhpIf (strCmpCheck cVar) [ PhpReturn (PhpCall strTarget callArgs) ] []
    pairGuard = PhpIf (pairCmpCheck cVar) [ PhpReturn (PhpCall pairTarget callArgs) ] []
  in
    [ nativeGuard, strGuard, pairGuard ]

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
  Just t -> mapDeclBody (prependGuardA ns t) decl
  Nothing -> case Map.lookup decl.identifier specB of
    Just b -> mapDeclBody (\_ _ -> prependGuardB ns b) decl
    Nothing -> guardForwardWrapper ns localToId specA decl

mapDeclBody
  :: (Array { name :: String, type_ :: String } -> Array PhpExpr -> Array PhpExpr)
  -> PhpDecl
  -> PhpDecl
mapDeclBody f decl = case decl.expression of
  PhpNativeFunction name args ret body ->
    decl { expression = PhpNativeFunction name args ret (f args body) }
  PhpUncurriedFunction name args ret body ->
    decl { expression = PhpUncurriedFunction name args ret (f args body) }
  PhpPrivateFunction name args ret body ->
    decl { expression = PhpPrivateFunction name args ret (f args body) }
  _ -> decl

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
          guards = buildDispatchGuards ns t.localName cVar otherArgs
        in
          if A.any (mentionsVarInExpr cVar) otherArgs then Nothing
          else Just ([ initStmt ] <> guards <> [ retStmt ])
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
    in
      buildDispatchGuards ns t.localName cArg.name callArgs <> body

prependGuardB :: Array String -> LeadingSpec -> Array PhpExpr
prependGuardB ns b =
  let
    callArgs = map (PhpVar <<< _.name) b.usedArgs
  in
    [ b.initStmt ] <> buildDispatchGuards ns b.localName b.cVar callArgs <> b.restStmts
