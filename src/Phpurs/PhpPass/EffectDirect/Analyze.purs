-- | Candidate discovery for `Phpurs.PhpPass.EffectDirect`: finds module-level
-- | functions returning zero-arg `Effect`/`ST` thunks (both single-return and
-- | multi-return branch/prologue shapes) and identifies compact non-recursive
-- | leaves eligible for statement-level inlining.
module Phpurs.PhpPass.EffectDirect.Analyze
  ( collectEffectTargets
  , collectInlineCandidates
  ) where

import Prelude

import Data.Array as A
import Data.Foldable (all, foldl)
import Data.Map (Map)
import Data.Map as Map
import Data.Maybe (Maybe(..), maybe)
import Data.Set (Set)
import Data.Set as Set
import Data.String as String
import Data.String.Pattern (Pattern(..))
import Data.Tuple (Tuple(..))
import Phpurs.Budget as Budget
import Phpurs.PhpAst (PhpDecl, PhpExpr(..))
import Phpurs.PhpAst.Analysis
  ( astNodeCount
  , blockTerminates
  , hasTryCatch
  , stripRef
  )
import Phpurs.PhpAst.Names (safeFuncName)
import Phpurs.PhpPass.BranchClean.TailBranches (lowerTailBranches, stripDeadAfterJump)
import Phpurs.PhpPass.EffectDirect.Support
  ( EffectTarget
  , InlineCandidate
  , effSuffix
  , execHelperName
  , hasForbiddenInlineForm
  , hasLoopLabel
  , matchEffectTargetCall
  , mentionsDeclInStmts
  , mentionsEffNameInStmts
  , splitSingleReturn
  )

type RawDeclInfo =
  { declId :: String
  , localName :: String
  , funcName :: String
  , args :: Array { name :: String, type_ :: String }
  , body :: Array PhpExpr
  , isPrivate :: Boolean
  }

-- | Extract every `PhpNativeFunction` or `PhpPrivateFunction` in the module
-- | that returns a zero-argument `Effect`/`ST` thunk on every return path
-- | (directly or via another proven effect target in the same module).
collectEffectTargets
  :: Array String
  -> Array PhpDecl
  -> { localToId :: Map String String, targets :: Map String EffectTarget }
collectEffectTargets ns decls =
  let
    modPrefix = String.joinWith "_" ns <> "_"
    nsPath = "\\" <> String.joinWith "\\" ns <> "\\"
    existingIds = Set.fromFoldable (map _.identifier decls)
    raws = A.mapMaybe (extractRawDecl modPrefix existingIds) decls
    singleTargets = A.mapMaybe (extractSingleTarget nsPath) raws
    initTargets = Map.fromFoldable (map (\t -> Tuple t.declId t) singleTargets)
    initLocalToId = Map.fromFoldable (map (\t -> Tuple t.localName t.declId) singleTargets)
    remaining = A.filter (\r -> not (Map.member r.declId initTargets)) raws
    final = fixpointMulti ns nsPath Budget.effectDirectFixpointRounds remaining
      { localToId: initLocalToId, targets: initTargets }
  in
    final

extractRawDecl :: String -> Set String -> PhpDecl -> Maybe RawDeclInfo
extractRawDecl modPrefix existingIds decl =
  let
    effId = decl.identifier <> effSuffix
  in
    if Set.member effId existingIds then Nothing
    else case String.stripPrefix (Pattern modPrefix) decl.identifier of
      Nothing -> Nothing
      Just localName -> case decl.expression of
        PhpNativeFunction funcName args _ body
          | not (A.null args) && not (A.any (\a -> a.type_ == "&") args) ->
              Just { declId: decl.identifier, localName, funcName, args, body, isPrivate: false }
        PhpPrivateFunction funcName args _ body
          | not (A.null args) && not (A.any (\a -> a.type_ == "&") args) ->
              Just { declId: decl.identifier, localName, funcName, args, body, isPrivate: true }
        _ -> Nothing

extractSingleTarget :: String -> RawDeclInfo -> Maybe EffectTarget
extractSingleTarget nsPath r = case extractThunkBody r.body of
  Just { captures, innerBody } ->
    let
      paramSet = Set.fromFoldable (map _.name r.args)
      validCapture c = stripRef c == c && Set.member c paramSet
      effFuncName = r.funcName <> effSuffix
      effPhpName = nsPath <> safeFuncName effFuncName
    in
      if all validCapture captures then
        Just
          { declId: r.declId
          , localName: r.localName
          , funcName: r.funcName
          , effFuncName
          , effPhpName
          , args: r.args
          , body: innerBody
          , isPrivate: r.isPrivate
          , isSingleThunk: true
          }
      else Nothing
  Nothing -> Nothing

extractThunkBody :: Array PhpExpr -> Maybe { captures :: Array String, innerBody :: Array PhpExpr }
extractThunkBody = case _ of
  [ PhpReturn (PhpFunction captures [] "" innerBody) ] -> Just { captures, innerBody }
  [ PhpLabel _, PhpReturn (PhpFunction captures [] "" innerBody) ] -> Just { captures, innerBody }
  _ -> Nothing

fixpointMulti
  :: Array String
  -> String
  -> Int
  -> Array RawDeclInfo
  -> { localToId :: Map String String, targets :: Map String EffectTarget }
  -> { localToId :: Map String String, targets :: Map String EffectTarget }
fixpointMulti ns nsPath rounds remaining state
  | rounds <= 0 || A.null remaining = state
  | otherwise =
      let
        found = A.mapMaybe (extractMultiTarget ns nsPath state.localToId state.targets) remaining
      in
        if A.null found then state
        else
          let
            targets' = foldl (\m t -> Map.insert t.declId t m) state.targets found
            localToId' = foldl (\m t -> Map.insert t.localName t.declId m) state.localToId found
            remaining' = A.filter (\r -> not (Map.member r.declId targets')) remaining
          in
            fixpointMulti ns nsPath (rounds - 1) remaining'
              { localToId: localToId', targets: targets' }

extractMultiTarget
  :: Array String
  -> String
  -> Map String String
  -> Map String EffectTarget
  -> RawDeclInfo
  -> Maybe EffectTarget
extractMultiTarget ns nsPath localToId targets r =
  let
    cleanStep s = stripDeadAfterJump (lowerTailBranches (stripDeadAfterJump s))
    pass1 = cleanStep r.body
    cleaned = if pass1 == r.body then pass1 else cleanStep pass1
  in
    if hasTryCatch cleaned || not (blockTerminates cleaned) then Nothing
    else case unwrapMultiBlock ns localToId targets 0 cleaned of
      Just { stmts: unwrapped, hasThunk }
        | hasThunk && noDuplicateLabels unwrapped ->
            let
              effFuncName = r.funcName <> effSuffix
              effPhpName = nsPath <> safeFuncName effFuncName
            in
              Just
                { declId: r.declId
                , localName: r.localName
                , funcName: r.funcName
                , effFuncName
                , effPhpName
                , args: r.args
                , body: unwrapped
                , isPrivate: r.isPrivate
                , isSingleThunk: false
                }
      _ -> Nothing

type UnwrapRes = { stmts :: Array PhpExpr, hasThunk :: Boolean, nextId :: Int }

unwrapMultiBlock
  :: Array String
  -> Map String String
  -> Map String EffectTarget
  -> Int
  -> Array PhpExpr
  -> Maybe UnwrapRes
unwrapMultiBlock ns localToId targets nid0 = foldl step
  (Just { stmts: [], hasThunk: false, nextId: nid0 })
  where
  step Nothing _ = Nothing
  step (Just acc) stmt = do
    res <- unwrapMultiStmt ns localToId targets acc.nextId stmt
    Just
      { stmts: acc.stmts <> res.stmts
      , hasThunk: acc.hasThunk || res.hasThunk
      , nextId: res.nextId
      }

unwrapReturnExpr
  :: Array String
  -> Map String String
  -> Map String EffectTarget
  -> Int
  -> PhpExpr
  -> Maybe UnwrapRes
unwrapReturnExpr ns localToId targets nid = case _ of
  PhpFunction caps [] "" innerBody
    | all (\c -> stripRef c == c) caps ->
        let
          body' =
            if blockTerminates innerBody then innerBody
            else A.snoc innerBody (PhpReturn PhpNull)
        in
          Just { stmts: body', hasThunk: true, nextId: nid }
  PhpTernary cond tExpr eExpr -> do
    rT <- unwrapReturnExpr ns localToId targets nid tExpr
    rE <- unwrapReturnExpr ns localToId targets rT.nextId eExpr
    Just
      { stmts: [ PhpIf cond rT.stmts rE.stmts ]
      , hasThunk: rT.hasThunk || rE.hasThunk
      , nextId: rE.nextId
      }
  PhpMatch subj cases defExpr -> unwrapReturnMatch ns localToId targets nid subj cases defExpr
  rhs -> case matchEffectTargetCall ns localToId targets rhs of
    Just _ ->
      Just
        { stmts: [ PhpReturn (PhpNamedCall execHelperName [ rhs ]) ]
        , hasThunk: true
        , nextId: nid
        }
    Nothing -> Nothing

unwrapReturnMatch
  :: Array String
  -> Map String String
  -> Map String EffectTarget
  -> Int
  -> PhpExpr
  -> Array { val :: PhpExpr, body :: PhpExpr }
  -> PhpExpr
  -> Maybe UnwrapRes
unwrapReturnMatch ns localToId targets nid subj cases defExpr = do
  let
    simpleSubj = case subj of
      PhpVar _ -> true
      _ -> false
    subjVar = "__edm_" <> show nid
    subjRef = if simpleSubj then subj else PhpVar subjVar
    bindStmts = if simpleSubj then [] else [ PhpAssign subjVar subj ]
    startId = if simpleSubj then nid else nid + 1
  rCases <- foldl
    ( \acc c -> do
        a <- acc
        r <- unwrapReturnExpr ns localToId targets a.nextId c.body
        Just
          { stmts: A.snoc a.stmts (PhpIf (PhpBinOp "===" subjRef c.val) r.stmts [])
          , hasThunk: a.hasThunk || r.hasThunk
          , nextId: r.nextId
          }
    )
    (Just { stmts: [], hasThunk: false, nextId: startId })
    cases
  rDef <- unwrapReturnExpr ns localToId targets rCases.nextId defExpr
  Just
    { stmts: bindStmts <> rCases.stmts <> rDef.stmts
    , hasThunk: rCases.hasThunk || rDef.hasThunk
    , nextId: rDef.nextId
    }

unwrapMultiStmt
  :: Array String
  -> Map String String
  -> Map String EffectTarget
  -> Int
  -> PhpExpr
  -> Maybe UnwrapRes
unwrapMultiStmt ns localToId targets nid = case _ of
  PhpReturn rhs -> unwrapReturnExpr ns localToId targets nid rhs
  PhpIf cond t e -> do
    rT <- unwrapMultiBlock ns localToId targets nid t
    rE <- unwrapMultiBlock ns localToId targets rT.nextId e
    Just
      { stmts: [ PhpIf cond rT.stmts rE.stmts ]
      , hasThunk: rT.hasThunk || rE.hasThunk
      , nextId: rE.nextId
      }
  PhpWhile cond b -> do
    rB <- unwrapMultiBlock ns localToId targets nid b
    Just { stmts: [ PhpWhile cond rB.stmts ], hasThunk: rB.hasThunk, nextId: rB.nextId }
  PhpSwitch subj cases mbDef -> do
    rC <- foldl
      ( \acc c -> do
          a <- acc
          r <- unwrapMultiBlock ns localToId targets a.nextId c.stmts
          Just
            { cases: A.snoc a.cases (c { stmts = r.stmts })
            , hasThunk: a.hasThunk || r.hasThunk
            , nextId: r.nextId
            }
      )
      (Just { cases: [], hasThunk: false, nextId: nid })
      cases
    case mbDef of
      Nothing ->
        Just
          { stmts: [ PhpSwitch subj rC.cases Nothing ], hasThunk: rC.hasThunk, nextId: rC.nextId }
      Just def -> do
        rD <- unwrapMultiBlock ns localToId targets rC.nextId def
        Just
          { stmts: [ PhpSwitch subj rC.cases (Just rD.stmts) ]
          , hasThunk: rC.hasThunk || rD.hasThunk
          , nextId: rD.nextId
          }
  PhpTryCatch _ _ _ -> Nothing
  other -> Just { stmts: [ other ], hasThunk: false, nextId: nid }

noDuplicateLabels :: Array PhpExpr -> Boolean
noDuplicateLabels stmts =
  let
    lbls = collectLabelList stmts
  in
    A.length lbls == Set.size (Set.fromFoldable lbls)

collectLabelList :: Array PhpExpr -> Array String
collectLabelList = A.concatMap go
  where
  go = case _ of
    PhpLabel l -> [ l ]
    PhpIf _ t e -> collectLabelList t <> collectLabelList e
    PhpWhile _ b -> collectLabelList b
    PhpSwitch _ cases mbDef ->
      A.concatMap (\c -> collectLabelList c.stmts) cases <> maybe [] collectLabelList mbDef
    _ -> []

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
