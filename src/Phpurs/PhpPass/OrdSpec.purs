-- | General specialization of polymorphic `Ord` workers for the canonical
-- | primitive comparators (`ordInt`, `ordString`, `ordChar`, `ordBoolean`).
-- |
-- | In `Data.Ord.php`, the canonical comparators for `Int`, `String`, `Char`
-- | and `Boolean` all compute `$x < $y ? LT : ($x === $y ? EQ : GT)` and
-- | register their singleton closures in `$GLOBALS['__phpurs_ord_*_cmp']`.
-- |
-- | This pass identifies:
-- |   A. Closed sets of intra-module functions (`PhpNativeFunction`,
-- |      `PhpUncurriedFunction`, `PhpPrivateFunction`) taking a comparator
-- |      parameter `$c` that is used only in `($c)($a, $b)` ordering tests
-- |      (`instanceof LT / EQ / GT`) or forwarded unchanged to peer functions
-- |      in the set (when the component contains a loop or recursion).
-- |   B. Functions whose leading statement extracts `$c = ($dict)->{'compare'}`
-- |      and uses `$c` exclusively in `Ordering` comparisons inside a loop
-- |      (e.g. `Data.Map.Internal.lookup`, `member`).
-- |
-- | For each specialized function, we emit a `PhpPrivateFunction` clone
-- | (`<name>__phpurs_ord_native`) without `$c`, replacing ordering calls with
-- | bit-exact native PHP `<` / `===` / `!==` comparisons and redirecting peer
-- | calls to their clones. Entry functions dispatch once via a single pointer
-- | identity guard before entering any loop or recursion.
module Phpurs.PhpPass.OrdSpec (optimize) where

import Prelude

import Data.Array as A
import Data.Foldable (all, any, foldl)
import Data.Map (Map)
import Data.Map as Map
import Data.Maybe (Maybe(..), fromMaybe)
import Data.Set (Set)
import Data.Set as Set
import Data.String as String
import Data.String.Pattern (Pattern(..))
import Data.Tuple (Tuple(..))
import Phpurs.PhpAst (PhpDecl, PhpExpr(..), PhpFile)
import Phpurs.PhpAst.Traversal (children, mapChildren)
import Phpurs.Printer.Support (flattenCalls)

ordLT :: String
ordLT = "\\Data\\Ordering\\Data_Ordering_LT"

ordEQ :: String
ordEQ = "\\Data\\Ordering\\Data_Ordering_EQ"

ordGT :: String
ordGT = "\\Data\\Ordering\\Data_Ordering_GT"

cloneSuffix :: String
cloneSuffix = "__phpurs_ord_native"

pairCloneSuffix :: String
pairCloneSuffix = "__phpurs_ord_pair"

pairCmpSlot :: String
pairCmpSlot = "__phpurs_ord_pair_prim_cmp"

data OrdMode
  = OrdPrim
  | OrdPair

modeSuffix :: OrdMode -> String
modeSuffix OrdPrim = cloneSuffix
modeSuffix OrdPair = pairCloneSuffix

type FnInfo =
  { declId :: String
  , localName :: String
  , funcName :: String
  , args :: Array { name :: String, type_ :: String }
  , retType :: String
  , body :: Array PhpExpr
  }

type SpecTarget =
  { paramIdx :: Int
  , localName :: String
  , arity :: Int
  }

optimize :: PhpFile -> PhpFile
optimize file =
  if A.null file.namespace then file
  else
    let
      modPrefix = String.joinWith "_" file.namespace <> "_"
      existingIds = Set.fromFoldable (map _.identifier file.decls)
      fnList = A.mapMaybe (extractFnInfo modPrefix existingIds) file.decls
      fnMap = Map.fromFoldable (map (\f -> Tuple f.declId f) fnList)
      localToId = Map.fromFoldable (map (\f -> Tuple f.localName f.declId) fnList)

      -- Phase A: interprocedural comparator-parameter specialization.
      specA = findSpecMap file.namespace localToId fnMap fnList

      -- Phase B: leading `$c = ($dict)->{'compare'}` loop specialization
      -- for functions not already specialized in Phase A.
      specB = findLeadingExtractSpecs file.namespace localToId specA fnList

      baseDecls =
        if Map.isEmpty specA && Map.isEmpty specB then file.decls
        else
          let
            clonesA = A.mapMaybe (buildCloneA OrdPrim file.namespace localToId specA) fnList
            clonesB = A.mapMaybe (buildCloneB OrdPrim file.namespace localToId specA specB) fnList
            pairClonesA = A.mapMaybe (buildCloneA OrdPair file.namespace localToId specA) fnList
            pairClonesB = A.mapMaybe (buildCloneB OrdPair file.namespace localToId specA specB)
              fnList
            rewrittenDecls = map (guardDecl file.namespace specA specB) file.decls
          in
            clonesA <> clonesB <> pairClonesA <> pairClonesB <> rewrittenDecls

      -- Phase C: closure-level `($dict)->{'compare'}($a, $b)` specialization
      -- (e.g. `ordTuple`, `ordMaybe`, `ordEither`, composite `Ord` instances).
      finalDecls = map (\d -> d { expression = specializeClosureOrd d.expression }) baseDecls
    in
      file { decls = finalDecls }

extractFnInfo :: String -> Set String -> PhpDecl -> Maybe FnInfo
extractFnInfo modPrefix existingIds decl =
  let
    cloneId = decl.identifier <> cloneSuffix
  in
    if Set.member cloneId existingIds then Nothing
    else case String.stripPrefix (Pattern modPrefix) decl.identifier of
      Nothing -> Nothing
      Just localName -> case decl.expression of
        PhpNativeFunction funcName args retType body
          | A.length args >= 2 && not (A.any (\a -> a.type_ == "&") args) && not (hasTryCatch body) ->
              Just { declId: decl.identifier, localName, funcName, args, retType, body }
        PhpUncurriedFunction funcName args retType body
          | A.length args >= 2 && not (A.any (\a -> a.type_ == "&") args) && not (hasTryCatch body) ->
              Just { declId: decl.identifier, localName, funcName, args, retType, body }
        PhpPrivateFunction funcName args retType body
          | A.length args >= 2 && not (A.any (\a -> a.type_ == "&") args) && not (hasTryCatch body) ->
              Just { declId: decl.identifier, localName, funcName, args, retType, body }
        _ -> Nothing
  where
  hasTryCatch = any go
    where
    go = case _ of
      PhpTryCatch _ _ _ -> true
      PhpFunction _ _ _ _ -> false
      PhpCompactFunction _ _ _ _ -> false
      other -> any go (children other)

-- | Greatest fixed point finding `(declId, paramIdx)` pairs whose comparator
-- | parameter is exclusively consumed by valid `Ordering` tests or forwarded
-- | to specialized peers in the same module.
findSpecMap
  :: Array String
  -> Map String String
  -> Map String FnInfo
  -> Array FnInfo
  -> Map String SpecTarget
findSpecMap ns localToId fnMap fnList =
  let
    initCands :: Map String (Set Int)
    initCands = Map.fromFoldable
      ( A.mapMaybe
          ( \fn ->
              let
                idxs = A.mapMaybe identity
                  ( A.mapWithIndex
                      ( \i a ->
                          if
                            not (isAssignedInStmts a.name fn.body)
                              && not (isCapturedInStmts a.name fn.body)
                              && mentionsVarInStmts a.name fn.body then Just i
                          else Nothing
                      )
                      fn.args
                  )
              in
                if A.null idxs then Nothing
                else Just (Tuple fn.declId (Set.fromFoldable idxs))
          )
          fnList
      )

    step :: Map String (Set Int) -> Map String (Set Int)
    step cands =
      Map.fromFoldable
        ( A.mapMaybe
            ( \(Tuple declId idxs) -> case Map.lookup declId fnMap of
                Nothing -> Nothing
                Just fn ->
                  let
                    validIdxs = Set.filter
                      ( \i -> case A.index fn.args i of
                          Nothing -> false
                          Just a -> isValidComparatorParam ns localToId fnMap cands fn a.name
                      )
                      idxs
                  in
                    if Set.isEmpty validIdxs then Nothing
                    else Just (Tuple declId validIdxs)
            )
            (Map.toUnfoldable cands :: Array (Tuple String (Set Int)))
        )

    fixpoint :: Map String (Set Int) -> Map String (Set Int)
    fixpoint cur =
      let
        next = step cur
      in
        if next == cur then cur else fixpoint next

    validAll = fixpoint initCands

    -- Pick at most one comparator parameter per function (prefer one that
    -- directly performs an Ordering comparison, else the first valid index).
    picked :: Map String SpecTarget
    picked = Map.fromFoldable
      ( A.mapMaybe
          ( \(Tuple declId idxs) -> case Map.lookup declId fnMap of
              Nothing -> Nothing
              Just fn ->
                let
                  arr = Set.toUnfoldable idxs :: Array Int
                  directIdx = A.find
                    ( \i -> case A.index fn.args i of
                        Just a -> hasDirectOrdUse a.name fn.body
                        Nothing -> false
                    )
                    arr
                  chosen = case directIdx of
                    Just i -> Just i
                    Nothing -> A.head arr
                in
                  map
                    ( \i -> Tuple declId
                        { paramIdx: i, localName: fn.localName, arity: A.length fn.args }
                    )
                    chosen
          )
          (Map.toUnfoldable validAll :: Array (Tuple String (Set Int)))
      )

    -- Re-validate after committing to a single parameter per function.
    pickedSingle = recheckSingle picked

    recheckSingle :: Map String SpecTarget -> Map String SpecTarget
    recheckSingle cur =
      let
        asSets = map (\t -> Set.singleton t.paramIdx) cur
        next = Map.fromFoldable
          ( A.filter
              ( \(Tuple declId t) -> case Map.lookup declId fnMap of
                  Nothing -> false
                  Just fn -> case A.index fn.args t.paramIdx of
                    Nothing -> false
                    Just a -> isValidComparatorParam ns localToId fnMap asSets fn a.name
              )
              (Map.toUnfoldable cur :: Array (Tuple String SpecTarget))
          )
      in
        if Map.size next == Map.size cur then cur else recheckSingle next

    -- Keep only functions that reach at least one direct Ordering comparison
    -- AND belong to a component with a loop or recursion (avoiding bloat on
    -- trivial 1-call non-recursive helpers).
    edges :: Map String (Set String)
    edges = Map.fromFoldable
      ( A.mapMaybe
          ( \(Tuple declId t) -> case Map.lookup declId fnMap of
              Nothing -> Nothing
              Just fn -> case A.index fn.args t.paramIdx of
                Nothing -> Nothing
                Just a -> Just (Tuple declId (peerCallsOf ns localToId pickedSingle a.name fn.body))
          )
          (Map.toUnfoldable pickedSingle :: Array (Tuple String SpecTarget))
      )

    hasDirect :: Set String
    hasDirect = Set.fromFoldable
      ( A.mapMaybe
          ( \(Tuple declId t) -> case Map.lookup declId fnMap of
              Nothing -> Nothing
              Just fn -> case A.index fn.args t.paramIdx of
                Just a | hasDirectOrdUse a.name fn.body -> Just declId
                _ -> Nothing
          )
          (Map.toUnfoldable pickedSingle :: Array (Tuple String SpecTarget))
      )

    hasLoop :: Set String
    hasLoop = Set.fromFoldable
      ( A.mapMaybe
          ( \(Tuple declId _) -> case Map.lookup declId fnMap of
              Just fn | containsLoop fn.body -> Just declId
              _ -> Nothing
          )
          (Map.toUnfoldable pickedSingle :: Array (Tuple String SpecTarget))
      )

    reaches :: Set String -> Set String
    reaches seeds = go seeds
      where
      go acc =
        let
          added = Set.fromFoldable
            ( A.mapMaybe
                ( \(Tuple src dsts) ->
                    if not (Set.member src acc) && any (\d -> Set.member d acc) dsts then Just src
                    else Nothing
                )
                (Map.toUnfoldable edges :: Array (Tuple String (Set String)))
            )
          next = Set.union acc added
        in
          if Set.size next == Set.size acc then acc else go next

    -- A node is recursive if it can reach itself along `edges` in >= 1 step.
    canReachSelf :: String -> Boolean
    canReachSelf start = go Set.empty (fromMaybe Set.empty (Map.lookup start edges))
      where
      go visited frontier
        | Set.isEmpty frontier = false
        | Set.member start frontier = true
        | otherwise =
            let
              visited' = Set.union visited frontier
              next = foldl
                ( \acc n ->
                    Set.union acc (fromMaybe Set.empty (Map.lookup n edges))
                )
                Set.empty
                (Set.toUnfoldable frontier :: Array String)
            in
              go visited' (Set.difference next visited')

    recursOrLoops = Set.union hasLoop
      ( Set.fromFoldable
          (A.filter canReachSelf (Set.toUnfoldable (Map.keys pickedSingle) :: Array String))
      )

    reachesDirect = reaches hasDirect
    reachesHot = reaches recursOrLoops
    keepIds = Set.intersection reachesDirect reachesHot
  in
    Map.fromFoldable
      ( A.filter (\(Tuple id _) -> Set.member id keepIds)
          (Map.toUnfoldable pickedSingle :: Array (Tuple String SpecTarget))
      )

type LeadingSpec =
  { cVar :: String
  , usedArgs :: Array { name :: String, type_ :: String }
  , initStmt :: PhpExpr
  , restStmts :: Array PhpExpr
  , funcName :: String
  , localName :: String
  , retType :: String
  }

-- | Phase B: detect functions whose first statement extracts `$c = ($dict)->{'compare'}`
-- | and uses `$c` exclusively in `Ordering` tests / specialized peer calls inside a loop.
findLeadingExtractSpecs
  :: Array String
  -> Map String String
  -> Map String SpecTarget
  -> Array FnInfo
  -> Map String LeadingSpec
findLeadingExtractSpecs ns localToId specA fnList =
  let
    specASets = map (\t -> Set.singleton t.paramIdx) specA
    fnMap = Map.fromFoldable (map (\f -> Tuple f.declId f) fnList)
  in
    Map.fromFoldable (A.mapMaybe (checkFn specASets fnMap) fnList)
  where
  checkFn specASets fnMap fn
    | Map.member fn.declId specA = Nothing
    | otherwise = case A.uncons fn.body of
        Just { head: initStmt@(PhpAssign cVar rhs), tail: restStmts }
          | Just dictParam <- matchCompareAccess rhs
          , A.any (\a -> a.name == dictParam) fn.args
          , not (A.any (\a -> a.name == cVar) fn.args)
          , containsLoop restStmts
          , not (isAssignedInStmts cVar restStmts)
          , not (isCapturedInStmts cVar restStmts)
          , hasDirectOrdUse cVar restStmts
          , isValidComparatorStmts ns localToId fnMap specASets restStmts cVar restStmts ->
              let
                usedArgs = A.filter (\a -> mentionsVarInStmts a.name restStmts) fn.args
              in
                if A.null usedArgs then Nothing
                else Just
                  ( Tuple fn.declId
                      { cVar
                      , usedArgs
                      , initStmt
                      , restStmts
                      , funcName: fn.funcName
                      , localName: fn.localName
                      , retType: fn.retType
                      }
                  )
        _ -> Nothing

  matchCompareAccess = case _ of
    PhpRecordAccess (PhpVar v) "compare" -> Just v
    PhpPropertyAccess (PhpVar v) "compare" -> Just v
    _ -> Nothing

-- | Check whether every occurrence of `cVar` in `fn.body` is a valid Ordering
-- | comparison or a forwarding call to a candidate peer in `cands`.
isValidComparatorParam
  :: Array String
  -> Map String String
  -> Map String FnInfo
  -> Map String (Set Int)
  -> FnInfo
  -> String
  -> Boolean
isValidComparatorParam ns localToId fnMap cands fn cVar =
  isValidComparatorStmts ns localToId fnMap cands fn.body cVar fn.body

isValidComparatorStmts
  :: Array String
  -> Map String String
  -> Map String FnInfo
  -> Map String (Set Int)
  -> Array PhpExpr
  -> String
  -> Array PhpExpr
  -> Boolean
isValidComparatorStmts ns localToId fnMap cands fullBody cVar = checkBlock
  where
  checkBlock :: Array PhpExpr -> Boolean
  checkBlock stmts = go 0
    where
    len = A.length stmts
    go i
      | i >= len = true
      | otherwise = case A.index stmts i of
          Nothing -> true
          Just stmt -> case stmt of
            PhpAssign ordVar rhs | Just { a, b } <- matchCall2 cVar rhs ->
              let
                rest = A.drop (i + 1) stmts
              in
                ordVar /= cVar
                  && not (mentionsVarInExpr cVar a)
                  && not (mentionsVarInExpr cVar b)
                  && not (mentionsVarInExpr ordVar a)
                  && not (mentionsVarInExpr ordVar b)
                  && countAssignsInStmts ordVar fullBody == 1
                  && not (isCapturedInStmts ordVar fullBody)
                  && countMentionsInStmts ordVar fullBody == countValidOrdTestsInStmts ordVar rest
                  && checkBlock rest
            _ -> checkStmt stmt && go (i + 1)

  checkStmt :: PhpExpr -> Boolean
  checkStmt = case _ of
    PhpIf cond t e -> checkExpr cond && checkBlock t && checkBlock e
    PhpWhile cond b -> checkExpr cond && checkBlock b
    PhpSwitch subj cases def ->
      checkExpr subj
        && all (\c -> all checkExpr c.matchCases && checkBlock c.stmts) cases
        && case def of
          Just d -> checkBlock d
          Nothing -> true
    other -> checkExpr other

  checkExpr :: PhpExpr -> Boolean
  checkExpr expr = case expr of
    PhpVar v -> v /= cVar
    PhpUnaryOp "!" (PhpInstanceOf inner cls)
      | isOrdClass cls
      , Just { a, b } <- matchCall2 cVar inner ->
          isPureRepeatable a && isPureRepeatable b
            && not (mentionsVarInExpr cVar a)
            && not (mentionsVarInExpr cVar b)
    PhpInstanceOf inner cls
      | isOrdClass cls
      , Just { a, b } <- matchCall2 cVar inner ->
          (cls /= ordGT || (isPureRepeatable a && isPureRepeatable b))
            && not (mentionsVarInExpr cVar a)
            && not (mentionsVarInExpr cVar b)
    PhpFunction caps _ _ body ->
      not (any (\c -> c == cVar || c == ("&" <> cVar)) caps) && checkBlock body
    PhpCompactFunction caps _ _ body ->
      not (any (\c -> c == cVar || c == ("&" <> cVar)) caps) && checkBlock body
    PhpCall _ _ ->
      case matchPeerCall ns localToId expr of
        Just { targetId, args }
          | Just targetFn <- Map.lookup targetId fnMap
          , A.length args == A.length targetFn.args
          , Just validIdxs <- Map.lookup targetId cands
          , Just argIdx <- findSoleVarArg cVar args
          , Set.member argIdx validIdxs ->
              all checkExpr (dropAt argIdx args)
        _ -> all checkExpr (children expr)
    other -> all checkExpr (children other)

-- | Find the unique index where `args[i] == PhpVar cVar`, if `cVar` does not
-- | appear anywhere in any other argument.
findSoleVarArg :: String -> Array PhpExpr -> Maybe Int
findSoleVarArg cVar args =
  let
    matches = A.mapMaybe identity
      (A.mapWithIndex (\i e -> if e == PhpVar cVar then Just i else Nothing) args)
  in
    case matches of
      [ idx ] | all (\e -> not (mentionsVarInExpr cVar e)) (dropAt idx args) -> Just idx
      _ -> Nothing

peerCallsOf
  :: Array String
  -> Map String String
  -> Map String SpecTarget
  -> String
  -> Array PhpExpr
  -> Set String
peerCallsOf ns localToId specMap cVar = foldl (\acc s -> Set.union acc (goExpr s)) Set.empty
  where
  goExpr expr = case expr of
    PhpCall _ _ ->
      let
        here = case matchPeerCall ns localToId expr of
          Just { targetId, args }
            | Just t <- Map.lookup targetId specMap
            , A.length args == t.arity
            , A.index args t.paramIdx == Just (PhpVar cVar) -> Set.singleton targetId
          _ -> Set.empty
      in
        foldl (\acc c -> Set.union acc (goExpr c)) here (children expr)
    other -> foldl (\acc c -> Set.union acc (goExpr c)) Set.empty (children other)

matchPeerCall
  :: Array String
  -> Map String String
  -> PhpExpr
  -> Maybe { targetId :: String, args :: Array PhpExpr }
matchPeerCall ns localToId expr =
  let
    Tuple fn args = flattenCalls expr
  in
    if A.null args then Nothing
    else case fn of
      PhpGlobalVar (Just callNs) localName | callNs == ns ->
        map (\targetId -> { targetId, args }) (Map.lookup localName localToId)
      PhpGlobalVar Nothing localName ->
        map (\targetId -> { targetId, args }) (Map.lookup localName localToId)
      _ -> Nothing

matchCall2 :: String -> PhpExpr -> Maybe { a :: PhpExpr, b :: PhpExpr }
matchCall2 cVar expr = case expr of
  PhpCall (PhpVar v) [ a, b ] | v == cVar -> Just { a, b }
  PhpCall (PhpCall (PhpVar v) [ a ]) [ b ] | v == cVar -> Just { a, b }
  _ -> Nothing

hasDirectOrdUse :: String -> Array PhpExpr -> Boolean
hasDirectOrdUse cVar = any goStmt
  where
  goStmt = case _ of
    PhpAssign _ rhs | Just _ <- matchCall2 cVar rhs -> true
    PhpIf cond t e -> goExpr cond || any goStmt t || any goStmt e
    PhpWhile cond b -> goExpr cond || any goStmt b
    PhpSwitch subj cases def ->
      goExpr subj
        || any (\c -> any goExpr c.matchCases || any goStmt c.stmts) cases
        || case def of
          Just d -> any goStmt d
          Nothing -> false
    other -> goExpr other

  goExpr = case _ of
    PhpInstanceOf inner cls | isOrdClass cls, Just _ <- matchCall2 cVar inner -> true
    PhpUnaryOp "!" (PhpInstanceOf inner cls) | isOrdClass cls, Just _ <- matchCall2 cVar inner ->
      true
    other -> any goExpr (children other)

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
        cloneBody = (rewriteBlock mode ns localToId specA cArg.name 0 fn.body).stmts
        cloneId = fn.declId <> suffix
        cloneFuncName = fn.funcName <> suffix
      in
        Just
          { identifier: cloneId
          , expression: PhpPrivateFunction cloneFuncName cloneArgs "" cloneBody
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
      cloneBody = (rewriteBlock mode ns localToId specA b.cVar 0 b.restStmts).stmts
      cloneId = fn.declId <> suffix
      cloneFuncName = b.funcName <> suffix
    in
      Just
        { identifier: cloneId
        , expression: PhpPrivateFunction cloneFuncName cloneArgs "" cloneBody
        }

-- | Insert the single pointer-identity dispatch guard at the entry of an
-- | original function specialized in Phase A or Phase B.
guardDecl
  :: Array String
  -> Map String SpecTarget
  -> Map String LeadingSpec
  -> PhpDecl
  -> PhpDecl
guardDecl ns specA specB decl = case Map.lookup decl.identifier specA of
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
    Nothing -> decl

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
      guard = PhpIf (nativeCmpCheck cArg.name)
        [ PhpReturn (PhpCall cloneTarget callArgs) ]
        []
      pairGuard = PhpIf (pairCmpCheck cArg.name)
        [ PhpReturn (PhpCall pairTarget callArgs) ]
        []
    in
      [ guard, pairGuard ] <> body

prependGuardB :: Array String -> LeadingSpec -> Array PhpExpr
prependGuardB ns b =
  let
    callArgs = map (PhpVar <<< _.name) b.usedArgs
    cloneTarget = PhpGlobalVar (Just ns) (b.localName <> cloneSuffix)
    pairTarget = PhpGlobalVar (Just ns) (b.localName <> pairCloneSuffix)
    guard = PhpIf (nativeCmpCheck b.cVar)
      [ PhpReturn (PhpCall cloneTarget callArgs) ]
      []
    pairGuard = PhpIf (pairCmpCheck b.cVar)
      [ PhpReturn (PhpCall pairTarget callArgs) ]
      []
  in
    [ b.initStmt, guard, pairGuard ] <> b.restStmts

pairCmpCheck :: String -> PhpExpr
pairCmpCheck cVar =
  PhpBinOp "===" (PhpVar cVar) (PhpRaw ("($GLOBALS['" <> pairCmpSlot <> "'] ?? false)"))

nativeCmpCheck :: String -> PhpExpr
nativeCmpCheck cVar = nativeCmpCheckExpr (PhpVar cVar)

nativeCmpCheckExpr :: PhpExpr -> PhpExpr
nativeCmpCheckExpr cmpExpr =
  let
    eqSlot key = PhpBinOp "===" cmpExpr (PhpRaw ("($GLOBALS['" <> key <> "'] ?? false)"))
  in
    PhpBinOp "||"
      (PhpBinOp "||" (eqSlot "__phpurs_ord_int_cmp") (eqSlot "__phpurs_ord_str_cmp"))
      (PhpBinOp "||" (eqSlot "__phpurs_ord_char_cmp") (eqSlot "__phpurs_ord_bool_cmp"))

-- | Phase C: specialize closures capturing 1 or 2 `Ord` dictionaries whose
-- | sole usage inside the closure is `(($dict)->{'compare'})($a, $b)` on pure
-- | repeatable operands. Dispatched once when the closure is created.
specializeClosureOrd :: PhpExpr -> PhpExpr
specializeClosureOrd expr = case expr of
  PhpFunction caps args ret body ->
    let
      body0 = map specializeClosureOrd body
    in
      if A.null args || A.null caps then PhpFunction caps args ret body0
      else
        let
          paramNames = Set.fromFoldable (map _.name args)
          specDicts = A.filter
            ( \c ->
                String.take 1 c /= "&"
                  && not (Set.member c paramNames)
                  && not (isAssignedInStmts c body0)
                  && not (isCapturedInStmts c body0)
                  && mentionsVarInStmts c body0
                  && onlyUsedAsPureDictCompare c body0
            )
            caps
        in
          if A.length specDicts >= 1 && A.length specDicts <= 2 then
            let
              specSet = Set.fromFoldable specDicts
              fastCaps = A.filter (\c -> not (Set.member c specSet)) caps
              fastBody = map (rewriteDictCompareCalls specSet) body0
              guards = map (\d -> nativeCmpCheckExpr (PhpRecordAccess (PhpVar d) "compare"))
                specDicts
              cond = case guards of
                [ g0 ] -> g0
                [ g0, g1 ] -> PhpBinOp "&&" g0 g1
                _ -> PhpBoolean false
              fastFn = PhpFunction fastCaps args ret fastBody
              taggedFastFn = case args of
                [ xArg, yArg ]
                  | A.null fastCaps
                  , A.length specDicts == 2
                  , isLexicographicPairBody xArg.name yArg.name fastBody ->
                      PhpBinOp "??=" (PhpGlobalSlot pairCmpSlot) fastFn
                _ -> fastFn
            in
              PhpTernary cond
                taggedFastFn
                (PhpFunction caps args ret body0)
          else PhpFunction caps args ret body0
  other -> mapChildren specializeClosureOrd other

matchDictCompareCall :: String -> PhpExpr -> Maybe { a :: PhpExpr, b :: PhpExpr }
matchDictCompareCall dictVar expr = case expr of
  PhpCall fn [ a, b ] | isDictCompare fn -> Just { a, b }
  PhpCall (PhpCall fn [ a ]) [ b ] | isDictCompare fn -> Just { a, b }
  _ -> Nothing
  where
  isDictCompare = case _ of
    PhpRecordAccess (PhpVar v) "compare" -> v == dictVar
    PhpPropertyAccess (PhpVar v) "compare" -> v == dictVar
    _ -> false

onlyUsedAsPureDictCompare :: String -> Array PhpExpr -> Boolean
onlyUsedAsPureDictCompare dictVar = all go
  where
  go expr = case expr of
    PhpVar v -> v /= dictVar
    PhpFunction caps _ _ body ->
      not (any (\c -> c == dictVar || c == ("&" <> dictVar)) caps) && all go body
    PhpCompactFunction caps _ _ body ->
      not (any (\c -> c == dictVar || c == ("&" <> dictVar)) caps) && all go body
    PhpCall _ _ | Just { a, b } <- matchDictCompareCall dictVar expr ->
      isPureRepeatable a && isPureRepeatable b
        && not (mentionsVarInExpr dictVar a)
        && not (mentionsVarInExpr dictVar b)
    other -> all go (children other)

rewriteDictCompareCalls :: Set String -> PhpExpr -> PhpExpr
rewriteDictCompareCalls specSet = go
  where
  go expr = case expr of
    PhpCall _ _ | Just { a, b } <- matchAnyDictCompare expr ->
      let
        a' = go a
        b' = go b
      in
        PhpTernary (PhpBinOp "<" a' b') (PhpRaw (ordLT <> "::$instance"))
          ( PhpTernary (PhpBinOp "===" a' b') (PhpRaw (ordEQ <> "::$instance"))
              (PhpRaw (ordGT <> "::$instance"))
          )
    other -> mapChildren go other

  matchAnyDictCompare expr = case expr of
    PhpCall fn [ a, b ] | isSpecDictCompare fn -> Just { a, b }
    PhpCall (PhpCall fn [ a ]) [ b ] | isSpecDictCompare fn -> Just { a, b }
    _ -> Nothing

  isSpecDictCompare = case _ of
    PhpRecordAccess (PhpVar v) "compare" -> Set.member v specSet
    PhpPropertyAccess (PhpVar v) "compare" -> Set.member v specSet
    _ -> false

isLexicographicPairBody :: String -> String -> Array PhpExpr -> Boolean
isLexicographicPairBody xVar yVar = case _ of
  [ PhpAssign cmp0 rhs0
  , PhpAssign tVar PhpNull
  , PhpIf (PhpInstanceOf (PhpVar cmp0') eqCls)
      [ PhpAssign tVar1 rhs1, PhpGoto lbl ]
      []
  , PhpAssign tVar2 (PhpVar cmp0'')
  , PhpLabel lbl'
  , PhpReturn (PhpVar tVar3)
  ] ->
    cmp0' == cmp0
      && cmp0'' == cmp0
      && eqCls == ordEQ
      && tVar1 == tVar
      && tVar2 == tVar
      && tVar3 == tVar
      && lbl' == lbl
      && isPrimCmpTernary (PhpPropertyAccess (PhpVar xVar) "value0")
        (PhpPropertyAccess (PhpVar yVar) "value0")
        rhs0
      && isPrimCmpTernary (PhpPropertyAccess (PhpVar xVar) "value1")
        (PhpPropertyAccess (PhpVar yVar) "value1")
        rhs1
  _ -> false
  where
  isPrimCmpTernary a b = case _ of
    PhpTernary (PhpBinOp "<" a1 b1) (PhpRaw lt)
      (PhpTernary (PhpBinOp "===" a2 b2) (PhpRaw eq) (PhpRaw gt)) ->
      a1 == a && b1 == b && a2 == a && b2 == b
        && lt == (ordLT <> "::$instance")
        && eq == (ordEQ <> "::$instance")
        && gt == (ordGT <> "::$instance")
    _ -> false

-- | Rewrite a statement block for the specialized comparator clone, threading an
-- | explicit temporary counter without monadic boxing.
rewriteBlock
  :: OrdMode
  -> Array String
  -> Map String String
  -> Map String SpecTarget
  -> String
  -> Int
  -> Array PhpExpr
  -> { stmts :: Array PhpExpr, nextId :: Int }
rewriteBlock mode ns localToId specA cVar = go
  where
  go nextId stmts = case A.uncons stmts of
    Nothing -> { stmts: [], nextId }
    Just { head: stmt, tail: rest } -> case stmt of
      PhpAssign ordVar rhs | Just { a, b } <- matchCall2 cVar rhs ->
        let
          a' = rewriteExpr mode ns localToId specA cVar a
          b' = rewriteExpr mode ns localToId specA cVar b
          ra = bindIfNeeded "a" nextId a' rest
          rb = bindIfNeeded "b" ra.nextId b' rest
          rPair = case mode of
            OrdPrim ->
              { bind: []
              , subbed: substOrdVar OrdPrim ordVar ra.ref rb.ref Nothing rest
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
                , subbed: substOrdVar OrdPair ordVar ra.ref rb.ref pairInfo rest
                , nextId: rb.nextId + 2
                }
          rRest = go rPair.nextId rPair.subbed
        in
          { stmts: ra.bind <> rb.bind <> rPair.bind <> rRest.stmts, nextId: rRest.nextId }
      _ ->
        let
          rStmt = rewriteStmt mode ns localToId specA cVar nextId stmt
          rRest = go rStmt.nextId rest
        in
          { stmts: A.cons rStmt.stmt rRest.stmts, nextId: rRest.nextId }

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

rewriteStmt
  :: OrdMode
  -> Array String
  -> Map String String
  -> Map String SpecTarget
  -> String
  -> Int
  -> PhpExpr
  -> { stmt :: PhpExpr, nextId :: Int }
rewriteStmt mode ns localToId specA cVar nextId = case _ of
  PhpIf cond t e ->
    let
      rt = rewriteBlock mode ns localToId specA cVar nextId t
      re = rewriteBlock mode ns localToId specA cVar rt.nextId e
    in
      { stmt: PhpIf (rewriteExpr mode ns localToId specA cVar cond) rt.stmts re.stmts
      , nextId: re.nextId
      }
  PhpWhile cond b ->
    let
      rb = rewriteBlock mode ns localToId specA cVar nextId b
    in
      { stmt: PhpWhile (rewriteExpr mode ns localToId specA cVar cond) rb.stmts
      , nextId: rb.nextId
      }
  PhpSwitch subj cases def ->
    let
      rCases = foldl
        ( \acc c ->
            let
              r = rewriteBlock mode ns localToId specA cVar acc.nextId c.stmts
            in
              { cases: A.snoc acc.cases
                  { matchCases: map (rewriteExpr mode ns localToId specA cVar) c.matchCases
                  , stmts: r.stmts
                  }
              , nextId: r.nextId
              }
        )
        { cases: [], nextId }
        cases
      rDef = case def of
        Just d ->
          let
            r = rewriteBlock mode ns localToId specA cVar rCases.nextId d
          in
            { def: Just r.stmts, nextId: r.nextId }
        Nothing -> { def: Nothing, nextId: rCases.nextId }
    in
      { stmt: PhpSwitch (rewriteExpr mode ns localToId specA cVar subj) rCases.cases rDef.def
      , nextId: rDef.nextId
      }
  other -> { stmt: rewriteExpr mode ns localToId specA cVar other, nextId }

rewriteExpr
  :: OrdMode
  -> Array String
  -> Map String String
  -> Map String SpecTarget
  -> String
  -> PhpExpr
  -> PhpExpr
rewriteExpr mode ns localToId specA cVar = go
  where
  suffix = modeSuffix mode
  go expr = case expr of
    PhpUnaryOp "!" (PhpInstanceOf inner cls)
      | isOrdClass cls
      , Just { a, b } <- matchCall2 cVar inner ->
          modeOrdCondNeg mode cls (go a) (go b)
    PhpInstanceOf inner cls
      | isOrdClass cls
      , Just { a, b } <- matchCall2 cVar inner ->
          modeOrdCond mode Set.empty cls (go a) (go b) Nothing
    PhpCall fn args ->
      case matchPeerCall ns localToId expr of
        Just { targetId, args: flatArgs }
          | Just t <- Map.lookup targetId specA
          , A.length flatArgs == t.arity
          , A.index flatArgs t.paramIdx == Just (PhpVar cVar) ->
              let
                newArgs = map go (dropAt t.paramIdx flatArgs)
                target = PhpGlobalVar (Just ns) (t.localName <> suffix)
              in
                PhpCall target newArgs
        _ -> PhpCall (go fn) (map go args)
    PhpFunction caps args ret body ->
      PhpFunction caps args ret (rewriteBlock mode ns localToId specA cVar 0 body).stmts
    PhpCompactFunction caps args ret body ->
      PhpCompactFunction caps args ret (rewriteBlock mode ns localToId specA cVar 0 body).stmts
    PhpAssign name val -> PhpAssign name (go val)
    PhpAssignExpr lhs val -> PhpAssignExpr (go lhs) (go val)
    PhpReturn val -> PhpReturn (go val)
    PhpBinOp op l r -> PhpBinOp op (go l) (go r)
    PhpUnaryOp op v -> PhpUnaryOp op (go v)
    PhpTernary c t f -> PhpTernary (go c) (go t) (go f)
    PhpInstanceOf v cls -> PhpInstanceOf (go v) cls
    PhpPropertyAccess e p -> PhpPropertyAccess (go e) p
    PhpRecordAccess e p -> PhpRecordAccess (go e) p
    PhpArrayIndex arr i -> PhpArrayIndex (go arr) (go i)
    PhpClone e -> PhpClone (go e)
    PhpArray arr -> PhpArray (map go arr)
    PhpAssocArray arr -> PhpAssocArray (map (\it -> it { value = go it.value }) arr)
    PhpNew cls args -> PhpNew cls (map go args)
    PhpDirectCall name args -> PhpDirectCall name (map go args)
    PhpNamedCall name args -> PhpNamedCall name (map go args)
    PhpThrow v -> PhpThrow (go v)
    PhpMatch subj cases def ->
      PhpMatch (go subj)
        (map (\c -> { val: go c.val, body: go c.body }) cases)
        (go def)
    PhpIf cond t e ->
      PhpIf (go cond) (map go t) (map go e)
    PhpWhile cond b -> PhpWhile (go cond) (map go b)
    PhpSwitch subj cases def ->
      PhpSwitch (go subj)
        (map (\c -> { matchCases: map go c.matchCases, stmts: map go c.stmts }) cases)
        (map (map go) def)
    other -> other

-- | Substitute all `instanceof LT/EQ/GT` tests on `ordVar` in `restStmts`,
-- | tracking ordering tags already excluded by earlier unconditionally-exiting
-- | branches in the same sequential block.
substOrdVar
  :: OrdMode
  -> String
  -> PhpExpr
  -> PhpExpr
  -> Maybe { a0 :: PhpExpr, b0 :: PhpExpr }
  -> Array PhpExpr
  -> Array PhpExpr
substOrdVar mode ordVar aRef bRef mbPair0 = goBlock Set.empty
  where
  goBlock :: Set String -> Array PhpExpr -> Array PhpExpr
  goBlock excluded stmts = case A.uncons stmts of
    Nothing -> []
    Just { head: stmt, tail: rest } -> case stmt of
      PhpLabel _ -> A.cons stmt (goBlock Set.empty rest)
      PhpIf (PhpInstanceOf (PhpVar v) cls) t [] | v == ordVar && isOrdClass cls ->
        let
          t' = goBlock Set.empty t
          otherTwo = Set.delete cls allOrdTags
        in
          if Set.subset otherTwo excluded then
            -- Both other ordering outcomes already unconditionally exited, so
            -- this branch is guaranteed taken (exact semantics preserved).
            t' <> goBlock (Set.insert cls excluded) rest
          else
            let
              cond' = modeOrdCond mode excluded cls aRef bRef mbPair0
              excluded' = if endsWithExit t' then Set.insert cls excluded else excluded
            in
              A.cons (PhpIf cond' t' []) (goBlock excluded' rest)
      PhpIf cond t e ->
        let
          cond' = goExpr excluded cond
          t' = goBlock Set.empty t
          e' = goBlock Set.empty e
        in
          A.cons (PhpIf cond' t' e') (goBlock excluded rest)
      PhpWhile cond b ->
        A.cons (PhpWhile (goExpr Set.empty cond) (goBlock Set.empty b)) (goBlock excluded rest)
      PhpSwitch subj cases def ->
        A.cons
          ( PhpSwitch (goExpr excluded subj)
              ( map
                  ( \c ->
                      { matchCases: map (goExpr Set.empty) c.matchCases
                      , stmts: goBlock Set.empty c.stmts
                      }
                  )
                  cases
              )
              (map (goBlock Set.empty) def)
          )
          (goBlock excluded rest)
      other -> A.cons (goExpr excluded other) (goBlock excluded rest)

  goExpr :: Set String -> PhpExpr -> PhpExpr
  goExpr excluded = go
    where
    go = case _ of
      PhpUnaryOp "!" (PhpInstanceOf (PhpVar v) cls) | v == ordVar && isOrdClass cls ->
        modeOrdCondNeg mode cls aRef bRef
      PhpInstanceOf (PhpVar v) cls | v == ordVar && isOrdClass cls ->
        modeOrdCond mode excluded cls aRef bRef mbPair0
      PhpAssign name val -> PhpAssign name (go val)
      PhpAssignExpr lhs val -> PhpAssignExpr (go lhs) (go val)
      PhpReturn val -> PhpReturn (go val)
      PhpBinOp op l r -> PhpBinOp op (go l) (go r)
      PhpUnaryOp op v -> PhpUnaryOp op (go v)
      PhpTernary c t f -> PhpTernary (go c) (go t) (go f)
      PhpInstanceOf v cls -> PhpInstanceOf (go v) cls
      PhpCall fn args -> PhpCall (go fn) (map go args)
      PhpDirectCall name args -> PhpDirectCall name (map go args)
      PhpNamedCall name args -> PhpNamedCall name (map go args)
      PhpPropertyAccess e p -> PhpPropertyAccess (go e) p
      PhpRecordAccess e p -> PhpRecordAccess (go e) p
      PhpArrayIndex arr i -> PhpArrayIndex (go arr) (go i)
      PhpClone e -> PhpClone (go e)
      PhpArray arr -> PhpArray (map go arr)
      PhpAssocArray arr -> PhpAssocArray (map (\it -> it { value = go it.value }) arr)
      PhpNew cls args -> PhpNew cls (map go args)
      PhpThrow v -> PhpThrow (go v)
      PhpMatch subj cases def ->
        PhpMatch (go subj)
          (map (\c -> { val: go c.val, body: go c.body }) cases)
          (go def)
      PhpIf cond t e -> PhpIf (go cond) (goBlock Set.empty t) (goBlock Set.empty e)
      PhpWhile cond b -> PhpWhile (go cond) (goBlock Set.empty b)
      PhpSwitch subj cases def ->
        PhpSwitch (go subj)
          (map (\c -> { matchCases: map go c.matchCases, stmts: goBlock Set.empty c.stmts }) cases)
          (map (goBlock Set.empty) def)
      other -> other

modeOrdCond
  :: OrdMode
  -> Set String
  -> String
  -> PhpExpr
  -> PhpExpr
  -> Maybe { a0 :: PhpExpr, b0 :: PhpExpr }
  -> PhpExpr
modeOrdCond OrdPrim excluded cls a b _ = nativeOrdCond excluded cls a b
modeOrdCond OrdPair excluded cls a b mbPair0 =
  let
    a0 = case mbPair0 of
      Just p -> p.a0
      Nothing -> PhpPropertyAccess a "value0"
    b0 = case mbPair0 of
      Just p -> p.b0
      Nothing -> PhpPropertyAccess b "value0"
    a1 = PhpPropertyAccess a "value1"
    b1 = PhpPropertyAccess b "value1"
  in
    if cls == ordLT then
      PhpBinOp "||" (PhpBinOp "<" a0 b0) (PhpBinOp "&&" (PhpBinOp "===" a0 b0) (PhpBinOp "<" a1 b1))
    else if cls == ordEQ then
      PhpBinOp "&&" (PhpBinOp "===" a0 b0) (PhpBinOp "===" a1 b1)
    else if Set.member ordLT excluded then
      PhpBinOp "||" (PhpBinOp "!==" a0 b0) (PhpBinOp "!==" a1 b1)
    else
      PhpBinOp "||"
        (PhpBinOp "&&" (PhpBinOp "!==" a0 b0) (PhpUnaryOp "!" (PhpBinOp "<" a0 b0)))
        ( PhpBinOp "&&" (PhpBinOp "===" a0 b0)
            (PhpBinOp "&&" (PhpBinOp "!==" a1 b1) (PhpUnaryOp "!" (PhpBinOp "<" a1 b1)))
        )

modeOrdCondNeg :: OrdMode -> String -> PhpExpr -> PhpExpr -> PhpExpr
modeOrdCondNeg OrdPrim cls a b = nativeOrdCondNeg cls a b
modeOrdCondNeg OrdPair cls a b =
  PhpUnaryOp "!" (modeOrdCond OrdPair Set.empty cls a b Nothing)

-- | Exact native PHP equivalents of `($x < $y ? LT : ($x === $y ? EQ : GT))`,
-- | preserving bit-identical behavior even on PHP numeric strings (`"01"` vs `"1"`).
nativeOrdCond :: Set String -> String -> PhpExpr -> PhpExpr -> PhpExpr
nativeOrdCond excluded cls a b
  | cls == ordLT = PhpBinOp "<" a b
  | cls == ordEQ = PhpBinOp "===" a b
  | Set.member ordLT excluded = PhpBinOp "!==" a b
  | otherwise = PhpBinOp "&&" (PhpBinOp "!==" a b) (PhpUnaryOp "!" (PhpBinOp "<" a b))

nativeOrdCondNeg :: String -> PhpExpr -> PhpExpr -> PhpExpr
nativeOrdCondNeg cls a b
  | cls == ordGT = PhpBinOp "||" (PhpBinOp "<" a b) (PhpBinOp "===" a b)
  | cls == ordLT = PhpUnaryOp "!" (PhpBinOp "<" a b)
  | otherwise = PhpBinOp "!==" a b

allOrdTags :: Set String
allOrdTags = Set.fromFoldable [ ordLT, ordEQ, ordGT ]

isOrdClass :: String -> Boolean
isOrdClass cls = cls == ordLT || cls == ordEQ || cls == ordGT

endsWithExit :: Array PhpExpr -> Boolean
endsWithExit stmts = case A.last stmts of
  Just (PhpReturn _) -> true
  Just (PhpGoto _) -> true
  Just (PhpThrow _) -> true
  _ -> false

isPureRepeatable :: PhpExpr -> Boolean
isPureRepeatable = case _ of
  PhpVar _ -> true
  PhpInt _ -> true
  PhpNumber _ -> true
  PhpString _ -> true
  PhpBoolean _ -> true
  PhpNull -> true
  PhpPropertyAccess e _ -> isPureRepeatable e
  PhpRecordAccess e _ -> isPureRepeatable e
  _ -> false

containsLoop :: Array PhpExpr -> Boolean
containsLoop = any go
  where
  go = case _ of
    PhpLabel _ -> true
    PhpWhile _ _ -> true
    PhpFunction _ _ _ _ -> false
    PhpCompactFunction _ _ _ _ -> false
    other -> any go (children other)

isAssignedInStmts :: String -> Array PhpExpr -> Boolean
isAssignedInStmts target = any go
  where
  go = case _ of
    PhpAssign v rhs -> v == target || go rhs
    other -> any go (children other)

countAssignsInStmts :: String -> Array PhpExpr -> Int
countAssignsInStmts target = foldl (\acc s -> acc + go s) 0
  where
  go = case _ of
    PhpAssign v rhs -> (if v == target then 1 else 0) + go rhs
    other -> foldl (\acc c -> acc + go c) 0 (children other)

isCapturedInStmts :: String -> Array PhpExpr -> Boolean
isCapturedInStmts target = any go
  where
  go = case _ of
    PhpFunction caps _ _ body ->
      any (\c -> c == target || c == ("&" <> target)) caps || any go body
    PhpCompactFunction caps _ _ body ->
      any (\c -> c == target || c == ("&" <> target)) caps || any go body
    other -> any go (children other)

mentionsVarInStmts :: String -> Array PhpExpr -> Boolean
mentionsVarInStmts target = any (mentionsVarInExpr target)

mentionsVarInExpr :: String -> PhpExpr -> Boolean
mentionsVarInExpr target = go
  where
  go = case _ of
    PhpVar v -> v == target
    PhpFunction caps _ _ body ->
      any (\c -> c == target || c == ("&" <> target)) caps || any go body
    PhpCompactFunction caps _ _ body ->
      any (\c -> c == target || c == ("&" <> target)) caps || any go body
    other -> any go (children other)

countMentionsInStmts :: String -> Array PhpExpr -> Int
countMentionsInStmts target = foldl (\acc s -> acc + go s) 0
  where
  go = case _ of
    PhpVar v -> if v == target then 1 else 0
    PhpFunction caps _ _ body ->
      (if any (\c -> c == target || c == ("&" <> target)) caps then 1 else 0)
        + foldl (\acc c -> acc + go c) 0 body
    PhpCompactFunction caps _ _ body ->
      (if any (\c -> c == target || c == ("&" <> target)) caps then 1 else 0)
        + foldl (\acc c -> acc + go c) 0 body
    other -> foldl (\acc c -> acc + go c) 0 (children other)

countValidOrdTestsInStmts :: String -> Array PhpExpr -> Int
countValidOrdTestsInStmts target = foldl (\acc s -> acc + go s) 0
  where
  go = case _ of
    PhpInstanceOf (PhpVar v) cls | v == target && isOrdClass cls -> 1
    PhpUnaryOp "!" (PhpInstanceOf (PhpVar v) cls) | v == target && isOrdClass cls -> 1
    PhpFunction _ _ _ _ -> 0
    PhpCompactFunction _ _ _ _ -> 0
    other -> foldl (\acc c -> acc + go c) 0 (children other)

dropAt :: forall a. Int -> Array a -> Array a
dropAt idx arr = A.take idx arr <> A.drop (idx + 1) arr
