-- | Candidate discovery for `Phpurs.PhpPass.EffectDirect`: finds module-level
-- | functions returning zero-arg `Effect`/`ST` thunks and identifies compact
-- | non-recursive leaves eligible for statement-level inlining.
module Phpurs.PhpPass.EffectDirect.Analyze
  ( collectEffectTargets
  , collectInlineCandidates
  ) where

import Prelude

import Data.Array as A
import Data.Foldable (all)
import Data.Map (Map)
import Data.Map as Map
import Data.Maybe (Maybe(..))
import Data.Set (Set)
import Data.Set as Set
import Data.String as String
import Data.String.Pattern (Pattern(..))
import Data.Tuple (Tuple(..))
import Phpurs.Budget as Budget
import Phpurs.PhpAst (PhpDecl, PhpExpr(..))
import Phpurs.PhpAst.Analysis (astNodeCount, stripRef)
import Phpurs.PhpAst.Names (safeFuncName)
import Phpurs.PhpPass.EffectDirect.Support
  ( EffectTarget
  , InlineCandidate
  , effSuffix
  , hasForbiddenInlineForm
  , hasLoopLabel
  , mentionsDeclInStmts
  , mentionsEffNameInStmts
  , splitSingleReturn
  )

-- | Extract every `PhpNativeFunction` or `PhpPrivateFunction` in the module
-- | whose body is `[ PhpReturn (PhpFunction captures [] "" innerBody) ]`, where
-- | every capture is a by-value parameter of the enclosing function.
collectEffectTargets
  :: Array String
  -> Array PhpDecl
  -> { localToId :: Map String String, targets :: Map String EffectTarget }
collectEffectTargets ns decls =
  let
    modPrefix = String.joinWith "_" ns <> "_"
    nsPath = "\\" <> String.joinWith "\\" ns <> "\\"
    existingIds = Set.fromFoldable (map _.identifier decls)
    extracted = A.mapMaybe (extractTarget modPrefix nsPath existingIds) decls
    localToId = Map.fromFoldable (map (\t -> Tuple t.localName t.declId) extracted)
    targets = Map.fromFoldable (map (\t -> Tuple t.declId t) extracted)
  in
    { localToId, targets }

extractTarget :: String -> String -> Set String -> PhpDecl -> Maybe EffectTarget
extractTarget modPrefix nsPath existingIds decl =
  let
    effId = decl.identifier <> effSuffix
  in
    if Set.member effId existingIds then Nothing
    else case String.stripPrefix (Pattern modPrefix) decl.identifier of
      Nothing -> Nothing
      Just localName -> case decl.expression of
        PhpNativeFunction funcName args _ body ->
          checkThunk false decl.identifier localName nsPath funcName args body
        PhpPrivateFunction funcName args _ body ->
          checkThunk true decl.identifier localName nsPath funcName args body
        _ -> Nothing

checkThunk
  :: Boolean
  -> String
  -> String
  -> String
  -> String
  -> Array { name :: String, type_ :: String }
  -> Array PhpExpr
  -> Maybe EffectTarget
checkThunk isPrivate declId localName nsPath funcName args body =
  if A.any (\a -> a.type_ == "&") args then Nothing
  else case extractThunkBody body of
    Just { captures, innerBody } ->
      let
        paramSet = Set.fromFoldable (map _.name args)
        validCapture c = stripRef c == c && Set.member c paramSet
        effFuncName = funcName <> effSuffix
        effPhpName = nsPath <> safeFuncName effFuncName
      in
        if all validCapture captures then
          Just
            { declId
            , localName
            , funcName
            , effFuncName
            , effPhpName
            , args
            , body: innerBody
            , isPrivate
            }
        else Nothing
    Nothing -> Nothing

extractThunkBody :: Array PhpExpr -> Maybe { captures :: Array String, innerBody :: Array PhpExpr }
extractThunkBody = case _ of
  [ PhpReturn (PhpFunction captures [] "" innerBody) ] -> Just { captures, innerBody }
  [ PhpLabel _, PhpReturn (PhpFunction captures [] "" innerBody) ] -> Just { captures, innerBody }
  _ -> Nothing

-- | Identify compact, straight-line, non-recursive `__phpurs_eff` bodies
-- | eligible for statement-level inlining at direct call sites.
collectInlineCandidates
  :: Array String
  -> Array { target :: EffectTarget, body :: Array PhpExpr }
  -> Map String InlineCandidate
collectInlineCandidates ns effEntries =
  let
    allEffNames = Set.fromFoldable (map (\e -> e.target.effPhpName) effEntries)
  in
    Map.fromFoldable (A.mapMaybe (buildInlineCandidate ns allEffNames) effEntries)

buildInlineCandidate
  :: Array String
  -> Set String
  -> { target :: EffectTarget, body :: Array PhpExpr }
  -> Maybe (Tuple String InlineCandidate)
buildInlineCandidate ns allEffNames { target, body } =
  if hasForbiddenInlineForm body || hasLoopLabel body then Nothing
  else if astNodeCount body > Budget.effectDirectInlineMaxNodes then Nothing
  else if mentionsDeclInStmts ns target.localName body then Nothing
  else if mentionsAnyEff allEffNames body then Nothing
  else case splitSingleReturn body of
    Nothing -> Nothing
    Just { prefix, ret } ->
      Just
        ( Tuple target.effPhpName
            { params: map _.name target.args
            , prefixStmts: prefix
            , returnExpr: ret
            }
        )

mentionsAnyEff :: Set String -> Array PhpExpr -> Boolean
mentionsAnyEff names body =
  A.any (\effName -> mentionsEffNameInStmts effName body) (Set.toUnfoldable names :: Array String)
