-- | General return-product unboxing for intra-module workers.
-- |
-- | Identifies module functions (`PhpPrivateFunction`, `PhpUncurriedFunction`,
-- | `PhpNativeFunction`) whose every return path constructs the same product
-- | class (`new Cls($e0, ..., $ek)` with `2 <= k+1 <= 4`), either directly, via
-- | a constant-field hoisted CAF, or by forwarding another function proven to
-- | return the same product.
-- |
-- | When at least one intra-module call site consumes the returned product
-- | strictly via `->value0 .. ->valueK` projections (never letting the object
-- | escape), this pass emits a `PhpPrivateFunction` sibling
-- | (`<name>__phpurs_unboxed(..., &$__phpurs_ro_1, ..., &$__phpurs_ro_k)`) that
-- | returns field 0 directly and writes fields `1..k` into `&` out-parameters,
-- | and rewrites every non-escaping intra-module call site (including recursive
-- | self-calls) to call the unboxed worker with zero heap allocation.
module Phpurs.PhpPass.ReturnUnbox (optimize) where

import Prelude

import Data.Array as A
import Data.Foldable (all, any, foldl)
import Data.Map (Map)
import Data.Map as Map
import Data.Maybe (Maybe(..))
import Data.Set (Set)
import Data.Set as Set
import Data.String as String
import Data.String.Pattern (Pattern(..))
import Data.Tuple (Tuple(..))
import Phpurs.PhpAst (PhpDecl, PhpExpr(..), PhpFile)
import Phpurs.PhpAst.Traversal (children)
import Phpurs.Printer.Names (safeFuncName)
import Phpurs.Printer.Support (flattenCalls)

unboxSuffix :: String
unboxSuffix = "__phpurs_unboxed"

outParamPrefix :: String
outParamPrefix = "__phpurs_ro_"

type FnInfo =
  { declId :: String
  , localName :: String
  , funcName :: String
  , args :: Array { name :: String, type_ :: String }
  , body :: Array PhpExpr
  , cafs :: Map String { cls :: String, args :: Array PhpExpr }
  }

type ProductSig =
  { cls :: String
  , numFields :: Int
  }

type UnboxTarget =
  { declId :: String
  , localName :: String
  , funcName :: String
  , unboxedPhpName :: String
  , arity :: Int
  , sig :: ProductSig
  }

optimize :: PhpFile -> PhpFile
optimize file =
  if A.null file.namespace then file
  else
    let
      modPrefix = String.joinWith "_" file.namespace <> "_"
      nsPath = "\\" <> String.joinWith "\\" file.namespace <> "\\"
      existingIds = Set.fromFoldable (map _.identifier file.decls)
      fnList = A.mapMaybe (extractFnInfo modPrefix existingIds) file.decls
      localToId = Map.fromFoldable (map (\f -> Tuple f.localName f.declId) fnList)
      sigMap = computeProductSigs file.namespace localToId fnList
    in
      if Map.isEmpty sigMap then file
      else
        let
          targets :: Map String UnboxTarget
          targets = Map.fromFoldable
            ( A.mapMaybe
                ( \fn -> case Map.lookup fn.declId sigMap of
                    Nothing -> Nothing
                    Just sig ->
                      let
                        unboxedFuncName = fn.funcName <> unboxSuffix
                      in
                        Just
                          ( Tuple fn.declId
                              { declId: fn.declId
                              , localName: fn.localName
                              , funcName: fn.funcName
                              , unboxedPhpName: nsPath <> safeFuncName unboxedFuncName
                              , arity: A.length fn.args
                              , sig
                              }
                          )
                )
                fnList
            )

          -- Build candidate unboxed clones (with internal call sites rewritten too).
          candidateClones :: Array { declId :: String, decl :: PhpDecl, used :: Set String }
          candidateClones = A.mapMaybe (buildUnboxedClone file.namespace localToId targets) fnList

          -- Rewrite non-escaping call sites across all original declarations.
          rewrittenOrig = map (rewriteDeclCalls file.namespace localToId targets) file.decls

          -- Only keep unboxed clones that are actually called by at least one
          -- rewritten original decl or reachable from one (fixed-point reachability).
          directUsed = foldl (\acc r -> Set.union acc r.used) Set.empty rewrittenOrig
          cloneUsedMap = Map.fromFoldable (map (\c -> Tuple c.declId c.used) candidateClones)
          reachable = closeReachable cloneUsedMap directUsed
          keptClones = A.mapMaybe
            (\c -> if Set.member c.declId reachable then Just c.decl else Nothing)
            candidateClones
        in
          if A.null keptClones then file
          else file { decls = keptClones <> map _.decl rewrittenOrig }

closeReachable :: Map String (Set String) -> Set String -> Set String
closeReachable edges = go
  where
  go acc =
    let
      next = foldl
        ( \s id -> case Map.lookup id edges of
            Just deps -> Set.union s deps
            Nothing -> s
        )
        acc
        (Set.toUnfoldable acc :: Array String)
    in
      if Set.size next == Set.size acc then acc else go next

extractFnInfo :: String -> Set String -> PhpDecl -> Maybe FnInfo
extractFnInfo modPrefix existingIds decl =
  let
    cloneId = decl.identifier <> unboxSuffix
  in
    if Set.member cloneId existingIds then Nothing
    else case String.stripPrefix (Pattern modPrefix) decl.identifier of
      Nothing -> Nothing
      Just localName -> case decl.expression of
        PhpPrivateFunction funcName args _ body -> checkFn localName funcName args body
        PhpUncurriedFunction funcName args _ body -> checkFn localName funcName args body
        PhpNativeFunction funcName args _ body -> checkFn localName funcName args body
        _ -> Nothing
  where
  checkFn localName funcName args body =
    if
      A.null args
        || A.any (\a -> a.type_ == "&") args
        || A.any (\a -> isOutParamName a.name) args
        || mentionsOutParam body
        || containsTryCatch body then Nothing
    else
      Just
        { declId: decl.identifier
        , localName
        , funcName
        , args
        , body
        , cafs: collectConstNewCafs body
        }

containsTryCatch :: Array PhpExpr -> Boolean
containsTryCatch = any go
  where
  go = case _ of
    PhpTryCatch _ _ _ -> true
    PhpFunction _ _ _ _ -> false
    PhpCompactFunction _ _ _ _ -> false
    other -> any go (children other)

isOutParamName :: String -> Boolean
isOutParamName s = String.take (String.length outParamPrefix) s == outParamPrefix

mentionsOutParam :: Array PhpExpr -> Boolean
mentionsOutParam = any go
  where
  go = case _ of
    PhpVar v -> isOutParamName v
    PhpAssign v rhs -> isOutParamName v || go rhs
    PhpFunction _ _ _ _ -> false
    PhpCompactFunction _ _ _ _ -> false
    other -> any go (children other)

-- | Recognize constant `new Cls(c0, ..., ck)` CAF slots emitted by `HoistCafs`
-- | whose constructor arguments are all trivial pure constants.
collectConstNewCafs :: Array PhpExpr -> Map String { cls :: String, args :: Array PhpExpr }
collectConstNewCafs stmts =
  let
    raw = collectFromBlock stmts
    -- Keep only CAF variables whose ONLY assignments in the body are the CAF init itself
    -- (null init + PhpNew in the init guard).
    allAssignCounts = countAssigns stmts
  in
    Map.fromFoldable
      ( A.filter
          ( \(Tuple v _) -> case Map.lookup v allAssignCounts of
              Just n -> n <= 2
              Nothing -> false
          )
          raw
      )
  where
  collectFromBlock :: Array PhpExpr -> Array (Tuple String { cls :: String, args :: Array PhpExpr })
  collectFromBlock xs = go 0 []
    where
    len = A.length xs
    go i acc
      | i >= len = acc
      | otherwise = case A.index xs i of
          Just (PhpRaw s)
            | Just v <- parseStaticNull s ->
                case A.index xs (i + 1), A.index xs (i + 2) of
                  Just (PhpRaw s2),
                  Just
                    ( PhpIf (PhpUnaryOp "!" (PhpVar f))
                        [ PhpAssign v2 (PhpNew cls args), PhpAssign f2 (PhpBoolean true) ]
                        []
                    )
                    | Just fName <- parseStaticFalse s2
                    , f == fName && f2 == fName && v2 == v
                    , isEligibleNew cls args && all isTrivialConst args ->
                        go (i + 3) (A.snoc acc (Tuple v { cls, args }))
                  Just
                    ( PhpIf (PhpBinOp "===" (PhpVar v1) PhpNull) [ PhpAssign v2 (PhpNew cls args) ]
                        []
                    ),
                  _
                    | v1 == v && v2 == v
                    , isEligibleNew cls args && all isTrivialConst args ->
                        go (i + 2) (A.snoc acc (Tuple v { cls, args }))
                  _, _ -> go (i + 1) acc
          Just (PhpIf _ t e) ->
            go (i + 1) (acc <> collectFromBlock t <> collectFromBlock e)
          Just (PhpWhile _ b) ->
            go (i + 1) (acc <> collectFromBlock b)
          Just (PhpSwitch _ cases def) ->
            let
              fromCases = A.concatMap (\c -> collectFromBlock c.stmts) cases
              fromDef = case def of
                Just d -> collectFromBlock d
                Nothing -> []
            in
              go (i + 1) (acc <> fromCases <> fromDef)
          _ -> go (i + 1) acc

  parseStaticNull s = do
    rest <- String.stripPrefix (Pattern "static $") s
    String.stripSuffix (Pattern " = null") rest

  parseStaticFalse s = do
    rest <- String.stripPrefix (Pattern "static $") s
    String.stripSuffix (Pattern " = false") rest

  countAssigns :: Array PhpExpr -> Map String Int
  countAssigns = foldl step Map.empty
    where
    step acc = case _ of
      PhpAssign v rhs ->
        let
          acc1 = Map.alter
            ( \mb -> Just case mb of
                Just n -> n + 1
                Nothing -> 1
            )
            v
            acc
        in
          step acc1 rhs
      PhpFunction _ _ _ _ -> acc
      PhpCompactFunction _ _ _ _ -> acc
      other -> foldl step acc (children other)

isTrivialConst :: PhpExpr -> Boolean
isTrivialConst = case _ of
  PhpInt _ -> true
  PhpNumber _ -> true
  PhpString _ -> true
  PhpBoolean _ -> true
  PhpNull -> true
  PhpNew _ [] -> true
  PhpRaw s -> case String.stripSuffix (Pattern "::$instance") s of
    Just _ -> true
    Nothing -> false
  _ -> false

isEligibleNew :: String -> Array PhpExpr -> Boolean
isEligibleNew cls args =
  cls /= "" && A.length args >= 2 && A.length args <= 4

-- | Fixed-point analysis computing the exact product signature `(cls, numFields)`
-- | returned along every non-throwing path of each eligible function.
computeProductSigs
  :: Array String
  -> Map String String
  -> Array FnInfo
  -> Map String ProductSig
computeProductSigs ns localToId fnList = go Map.empty
  where
  go known =
    let
      next = Map.fromFoldable
        ( A.mapMaybe
            (\fn -> map (\sig -> Tuple fn.declId sig) (analyzeFnProduct ns localToId known fn))
            fnList
        )
    in
      if next == known then known else go next

data RetAnalysis
  = RetInvalid
  | RetEmpty
  | RetConcrete ProductSig
  | RetForwardOnly ProductSig

mergeAnalysis :: RetAnalysis -> RetAnalysis -> RetAnalysis
mergeAnalysis RetInvalid _ = RetInvalid
mergeAnalysis _ RetInvalid = RetInvalid
mergeAnalysis RetEmpty b = b
mergeAnalysis a RetEmpty = a
mergeAnalysis (RetConcrete s1) (RetConcrete s2) =
  if s1 == s2 then RetConcrete s1 else RetInvalid
mergeAnalysis (RetConcrete s1) (RetForwardOnly s2) =
  if s1 == s2 then RetConcrete s1 else RetInvalid
mergeAnalysis (RetForwardOnly s1) (RetConcrete s2) =
  if s1 == s2 then RetConcrete s1 else RetInvalid
mergeAnalysis (RetForwardOnly s1) (RetForwardOnly s2) =
  if s1 == s2 then RetForwardOnly s1 else RetInvalid

analyzeFnProduct
  :: Array String
  -> Map String String
  -> Map String ProductSig
  -> FnInfo
  -> Maybe ProductSig
analyzeFnProduct ns localToId known fn =
  let
    paramSet = Set.fromFoldable (map _.name fn.args)
    returns = collectTopReturns fn.body
  in
    if A.null returns then Nothing
    else
      case collectTrackedVars paramSet fn returns of
        Nothing -> Nothing
        Just { tracked, retExprs } ->
          let
            -- Verify tracked variables are never captured, never read outside
            -- `return $v` or `$parent = $v` (where parent is tracked), and never
            -- assigned null except as dead-after-throw or pre-branch init.
            validUses = all (\v -> isSafeTrackedVar tracked v fn.body)
              (Set.toUnfoldable tracked :: Array String)
          in
            if not validUses then Nothing
            else
              let
                resFromReturns = foldl
                  (\acc e -> mergeAnalysis acc (classifyRhs ns localToId known fn tracked e))
                  RetEmpty
                  retExprs
                resFromAssigns = checkBlockAssigns ns localToId known fn tracked fn.body
                combined = mergeAnalysis resFromReturns resFromAssigns
              in
                case combined of
                  RetConcrete sig -> Just sig
                  RetForwardOnly sig -> Just sig
                  _ -> Nothing

collectTopReturns :: Array PhpExpr -> Array PhpExpr
collectTopReturns = A.concatMap go
  where
  go = case _ of
    PhpReturn e -> [ e ]
    PhpIf _ t e -> collectTopReturns t <> collectTopReturns e
    PhpWhile _ b -> collectTopReturns b
    PhpSwitch _ cases def ->
      A.concatMap (\c -> collectTopReturns c.stmts) cases
        <> case def of
          Just d -> collectTopReturns d
          Nothing -> []
    _ -> []

-- | Discover the transitive closure of branch-temporary variables flowing into
-- | `return $v`, while checking that every `return` is either a tracked var,
-- | a `PhpNew`, a const CAF var, or a known product-returning peer call.
collectTrackedVars
  :: Set String
  -> FnInfo
  -> Array PhpExpr
  -> Maybe { tracked :: Set String, retExprs :: Array PhpExpr }
collectTrackedVars paramSet fn returns =
  let
    initStep acc e = case e of
      PhpVar v | not (Set.member v paramSet) && not (Map.member v fn.cafs) ->
        { tracked: Set.insert v acc.tracked, retExprs: acc.retExprs }
      _ ->
        { tracked: acc.tracked, retExprs: A.snoc acc.retExprs e }
    init = foldl initStep { tracked: Set.empty, retExprs: [] } returns
    expand tracked =
      let
        added = findCopiedSources paramSet fn.cafs tracked fn.body
        next = Set.union tracked added
      in
        if Set.size next == Set.size tracked then tracked else expand next
  in
    Just { tracked: expand init.tracked, retExprs: init.retExprs }

findCopiedSources
  :: Set String
  -> Map String { cls :: String, args :: Array PhpExpr }
  -> Set String
  -> Array PhpExpr
  -> Set String
findCopiedSources paramSet cafs tracked = foldl step Set.empty
  where
  step acc = case _ of
    PhpAssign lhs (PhpVar rhs)
      | Set.member lhs tracked
      , not (Set.member rhs paramSet)
      , not (Map.member rhs cafs) -> Set.insert rhs acc
    PhpIf _ t e -> Set.union acc
      ( Set.union (findCopiedSources paramSet cafs tracked t)
          (findCopiedSources paramSet cafs tracked e)
      )
    PhpWhile _ b -> Set.union acc (findCopiedSources paramSet cafs tracked b)
    PhpSwitch _ cases def ->
      let
        fromCases = foldl (\s c -> Set.union s (findCopiedSources paramSet cafs tracked c.stmts))
          acc
          cases
      in
        case def of
          Just d -> Set.union fromCases (findCopiedSources paramSet cafs tracked d)
          Nothing -> fromCases
    _ -> acc

-- | Check that a tracked return variable is never captured, never passed to
-- | arbitrary expressions, and never left `null` on a live path.
isSafeTrackedVar :: Set String -> String -> Array PhpExpr -> Boolean
isSafeTrackedVar tracked target stmts =
  checkStmts stmts
  where
  checkStmts xs = go 0
    where
    len = A.length xs
    go i
      | i >= len = true
      | otherwise = case A.index xs i of
          Nothing -> true
          Just stmt -> case stmt of
            PhpAssign v PhpNull | v == target ->
              -- Allowed either before a branching statement (branch init)
              -- or immediately after `PhpThrow` (unreachable dead code).
              let
                prevIsThrow = case A.index xs (i - 1) of
                  Just (PhpThrow _) -> true
                  _ -> false
                nextIsBranch = hasLaterBranchBeforeRead target (A.drop (i + 1) xs)
              in
                (prevIsThrow || nextIsBranch) && go (i + 1)
            PhpAssign v rhs | v == target ->
              not (mentionsVarInExpr target rhs) && go (i + 1)
            PhpAssign lhs (PhpVar rhs) | rhs == target ->
              Set.member lhs tracked && go (i + 1)
            PhpAssign _ rhs ->
              not (mentionsVarInExpr target rhs) && go (i + 1)
            PhpReturn (PhpVar v) | v == target -> go (i + 1)
            PhpReturn e -> not (mentionsVarInExpr target e) && go (i + 1)
            PhpIf cond t e ->
              not (mentionsVarInExpr target cond)
                && checkStmts t
                && checkStmts e
                && go (i + 1)
            PhpWhile cond b ->
              not (mentionsVarInExpr target cond)
                && checkStmts b
                && go (i + 1)
            PhpSwitch subj cases def ->
              not (mentionsVarInExpr target subj)
                && all
                  (\c -> not (any (mentionsVarInExpr target) c.matchCases) && checkStmts c.stmts)
                  cases
                &&
                  ( case def of
                      Just d -> checkStmts d
                      Nothing -> true
                  )
                && go (i + 1)
            other ->
              not (mentionsVarInExpr target other) && go (i + 1)

  hasLaterBranchBeforeRead v ys = case A.uncons ys of
    Nothing -> false
    Just { head: s, tail: r } -> case s of
      PhpIf _ _ _ -> true
      PhpSwitch _ _ _ -> true
      PhpReturn _ -> false
      other -> not (mentionsVarInExpr v other) && hasLaterBranchBeforeRead v r

classifyRhs
  :: Array String
  -> Map String String
  -> Map String ProductSig
  -> FnInfo
  -> Set String
  -> PhpExpr
  -> RetAnalysis
classifyRhs ns localToId known fn tracked expr = case expr of
  PhpNew cls args
    | isEligibleNew cls args -> RetConcrete { cls, numFields: A.length args }
  PhpVar v
    | Just caf <- Map.lookup v fn.cafs ->
        RetConcrete { cls: caf.cls, numFields: A.length caf.args }
    | Set.member v tracked -> RetEmpty
  _ -> case matchLocalCall ns localToId expr of
    Just { targetId, args } ->
      if targetId == fn.declId && A.length args == A.length fn.args then
        -- Self-recursive tail return; requires another concrete path in `fn`.
        RetEmpty
      else case Map.lookup targetId known of
        Just sig -> RetForwardOnly sig
        Nothing -> RetInvalid
    Nothing -> RetInvalid

checkBlockAssigns
  :: Array String
  -> Map String String
  -> Map String ProductSig
  -> FnInfo
  -> Set String
  -> Array PhpExpr
  -> RetAnalysis
checkBlockAssigns ns localToId known fn tracked = foldl step RetEmpty
  where
  step acc stmt = case acc of
    RetInvalid -> RetInvalid
    _ -> case stmt of
      PhpAssign v PhpNull | Set.member v tracked -> acc
      PhpAssign v rhs | Set.member v tracked ->
        mergeAnalysis acc (classifyRhs ns localToId known fn tracked rhs)
      PhpIf _ t e ->
        mergeAnalysis
          (mergeAnalysis acc (checkBlockAssigns ns localToId known fn tracked t))
          (checkBlockAssigns ns localToId known fn tracked e)
      PhpWhile _ b ->
        mergeAnalysis acc (checkBlockAssigns ns localToId known fn tracked b)
      PhpSwitch _ cases def ->
        let
          acc1 = foldl
            (\a c -> mergeAnalysis a (checkBlockAssigns ns localToId known fn tracked c.stmts))
            acc
            cases
        in
          case def of
            Just d -> mergeAnalysis acc1 (checkBlockAssigns ns localToId known fn tracked d)
            Nothing -> acc1
      _ -> acc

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

            -- Step 1: rewrite return sites & tracked assignments in body to write
            -- field 0 into the return value and fields 1..k into out-parameters.
            unboxedRes = unboxBodyStmts ns localToId targets fn tracked target.sig outNames outVars
              fn.body
            -- Drop dead CAF init statements for CAF vars no longer referenced.
            cleanedStmts = stripDeadCafs fn.cafs unboxedRes.stmts

            -- Step 2: rewrite non-escaping intra-module call sites inside the clone body.
            cloneOutside = Set.fromFoldable (map _.name cloneArgs)
            rewritten = rewriteCallStmts ns localToId targets cloneOutside 0 cleanedStmts
            cloneId = fn.declId <> unboxSuffix
            cloneFuncName = fn.funcName <> unboxSuffix
          in
            Just
              { declId: fn.declId
              , decl:
                  { identifier: cloneId
                  , expression: PhpPrivateFunction cloneFuncName cloneArgs "" rewritten.stmts
                  }
              , used: Set.union unboxedRes.used rewritten.used
              }

unboxBodyStmts
  :: Array String
  -> Map String String
  -> Map String UnboxTarget
  -> FnInfo
  -> Set String
  -> ProductSig
  -> Array String
  -> Array PhpExpr
  -> Array PhpExpr
  -> { stmts :: Array PhpExpr, used :: Set String }
unboxBodyStmts ns localToId targets fn tracked sig outNames outVars = goBlock
  where
  goBlock stmts = foldl step { stmts: [], used: Set.empty } stmts
  step acc stmt = case stmt of
    PhpAssign v PhpNull | Set.member v tracked ->
      acc { stmts = A.snoc acc.stmts stmt }
    PhpAssign v rhs | Set.member v tracked ->
      case emitFieldWrites (Just v) rhs of
        Just res ->
          { stmts: acc.stmts <> res.stmts, used: Set.union acc.used res.used }
        Nothing ->
          acc { stmts = A.snoc acc.stmts stmt }
    PhpReturn (PhpVar v) | Set.member v tracked ->
      acc { stmts = A.snoc acc.stmts stmt }
    PhpReturn rhs ->
      case emitFieldWrites Nothing rhs of
        Just res ->
          { stmts: acc.stmts <> res.stmts, used: Set.union acc.used res.used }
        Nothing ->
          acc { stmts = A.snoc acc.stmts stmt }
    PhpIf cond t e ->
      let
        rt = goBlock t
        re = goBlock e
      in
        { stmts: A.snoc acc.stmts (PhpIf cond rt.stmts re.stmts)
        , used: Set.union acc.used (Set.union rt.used re.used)
        }
    PhpWhile cond b ->
      let
        rb = goBlock b
      in
        { stmts: A.snoc acc.stmts (PhpWhile cond rb.stmts)
        , used: Set.union acc.used rb.used
        }
    PhpSwitch subj cases def ->
      let
        rc = foldl
          ( \a c ->
              let
                r = goBlock c.stmts
              in
                { cases: A.snoc a.cases (c { stmts = r.stmts }), used: Set.union a.used r.used }
          )
          { cases: [], used: acc.used }
          cases
        rdef = case def of
          Just d ->
            let
              rd = goBlock d
            in
              { def: Just rd.stmts, used: Set.union rc.used rd.used }
          Nothing -> { def: Nothing, used: rc.used }
      in
        { stmts: A.snoc acc.stmts (PhpSwitch subj rc.cases rdef.def)
        , used: rdef.used
        }
    other -> acc { stmts = A.snoc acc.stmts other }

  emitFieldWrites :: Maybe String -> PhpExpr -> Maybe { stmts :: Array PhpExpr, used :: Set String }
  emitFieldWrites mbTarget rhs = case rhs of
    PhpNew cls args | cls == sig.cls && A.length args == sig.numFields ->
      emitArgs mbTarget args
    PhpVar v | Just caf <- Map.lookup v fn.cafs, caf.cls == sig.cls ->
      emitArgs mbTarget caf.args
    PhpVar v | Set.member v tracked ->
      case mbTarget of
        Just tv -> Just { stmts: [ PhpAssign tv (PhpVar v) ], used: Set.empty }
        Nothing -> Just { stmts: [ PhpReturn (PhpVar v) ], used: Set.empty }
    _ -> case matchLocalCall ns localToId rhs of
      Just { targetId, args }
        | Just peer <- Map.lookup targetId targets
        , peer.sig == sig
        , A.length args == peer.arity ->
            let
              call = PhpNamedCall peer.unboxedPhpName (args <> outVars)
              stmt = case mbTarget of
                Just tv -> PhpAssign tv call
                Nothing -> PhpReturn call
            in
              Just { stmts: [ stmt ], used: Set.singleton targetId }
      _ -> Nothing

  emitArgs :: Maybe String -> Array PhpExpr -> Maybe { stmts :: Array PhpExpr, used :: Set String }
  emitArgs mbTarget args = case A.uncons args of
    Nothing -> Nothing
    Just { head: e0, tail: restArgs } ->
      let
        outWrites = A.zipWith PhpAssign outNames restArgs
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
              Just
                { stmts: [ PhpAssign tv e0 ] <> outWrites
                , used: Set.empty
                }
          Nothing ->
            let
              tmp = outParamPrefix <> "0"
            in
              Just
                { stmts: [ PhpAssign tmp e0 ] <> outWrites <> [ PhpReturn (PhpVar tmp) ]
                , used: Set.empty
                }

-- | Remove hoisted `static $__phpurs_caf_N` init sequences whose variable is no
-- | longer referenced after unboxing constant product returns.
stripDeadCafs
  :: Map String { cls :: String, args :: Array PhpExpr } -> Array PhpExpr -> Array PhpExpr
stripDeadCafs cafs stmts =
  if Map.isEmpty cafs then stmts
  else
    let
      deadVars = Set.fromFoldable
        ( A.filter (\v -> not (isReadOutsideCafInit v stmts))
            (Set.toUnfoldable (Map.keys cafs) :: Array String)
        )
    in
      if Set.isEmpty deadVars then stmts
      else stripBlock deadVars stmts
  where
  isReadOutsideCafInit :: String -> Array PhpExpr -> Boolean
  isReadOutsideCafInit v xs = go 0
    where
    len = A.length xs
    go i
      | i >= len = false
      | otherwise = case A.index xs i of
          Nothing -> false
          Just (PhpRaw s)
            | s == ("static $" <> v <> " = null") ->
                case A.index xs (i + 1), A.index xs (i + 2) of
                  Just (PhpRaw s2),
                  Just
                    ( PhpIf (PhpUnaryOp "!" (PhpVar f))
                        [ PhpAssign v2 (PhpNew _ _), PhpAssign f2 (PhpBoolean true) ]
                        []
                    )
                    | s2 == ("static $" <> f <> " = false") && v2 == v && f2 == f ->
                        go (i + 3)
                  Just (PhpIf (PhpBinOp "===" (PhpVar v1) PhpNull) [ PhpAssign v2 (PhpNew _ _) ] []),
                  _
                    | v1 == v && v2 == v ->
                        go (i + 2)
                  _, _ -> go (i + 1)
          Just (PhpIf cond t e) ->
            mentionsVarInExpr v cond || isReadOutsideCafInit v t || isReadOutsideCafInit v e || go
              (i + 1)
          Just (PhpWhile cond b) ->
            mentionsVarInExpr v cond || isReadOutsideCafInit v b || go (i + 1)
          Just (PhpSwitch subj cases def) ->
            mentionsVarInExpr v subj
              || any
                (\c -> any (mentionsVarInExpr v) c.matchCases || isReadOutsideCafInit v c.stmts)
                cases
              ||
                ( case def of
                    Just d -> isReadOutsideCafInit v d
                    Nothing -> false
                )
              || go (i + 1)
          Just other -> mentionsVarInExpr v other || go (i + 1)

  stripBlock :: Set String -> Array PhpExpr -> Array PhpExpr
  stripBlock dead xs = go 0 []
    where
    len = A.length xs
    go i acc
      | i >= len = acc
      | otherwise = case A.index xs i of
          Nothing -> acc
          Just stmt@(PhpRaw s) ->
            case
              String.stripPrefix (Pattern "static $") s >>= String.stripSuffix (Pattern " = null")
              of
              Just v | Set.member v dead ->
                case A.index xs (i + 1), A.index xs (i + 2) of
                  Just (PhpRaw s2),
                  Just
                    ( PhpIf (PhpUnaryOp "!" (PhpVar f))
                        [ PhpAssign v2 (PhpNew _ _), PhpAssign f2 (PhpBoolean true) ]
                        []
                    )
                    | s2 == ("static $" <> f <> " = false") && v2 == v && f2 == f ->
                        go (i + 3) acc
                  Just (PhpIf (PhpBinOp "===" (PhpVar v1) PhpNull) [ PhpAssign v2 (PhpNew _ _) ] []),
                  _
                    | v1 == v && v2 == v ->
                        go (i + 2) acc
                  _, _ -> go (i + 1) (A.snoc acc stmt)
              _ -> go (i + 1) (A.snoc acc stmt)
          Just (PhpIf cond t e) ->
            go (i + 1) (A.snoc acc (PhpIf cond (stripBlock dead t) (stripBlock dead e)))
          Just (PhpWhile cond b) ->
            go (i + 1) (A.snoc acc (PhpWhile cond (stripBlock dead b)))
          Just (PhpSwitch subj cases def) ->
            let
              cases' = map (\c -> c { stmts = stripBlock dead c.stmts }) cases
              def' = map (stripBlock dead) def
            in
              go (i + 1) (A.snoc acc (PhpSwitch subj cases' def'))
          Just other -> go (i + 1) (A.snoc acc other)

-- | Rewrite non-escaping call sites inside an original declaration (including
-- | nested closures inside top-level `PhpGlobalAssign` thunks!).
rewriteDeclCalls
  :: Array String
  -> Map String String
  -> Map String UnboxTarget
  -> PhpDecl
  -> { decl :: PhpDecl, used :: Set String }
rewriteDeclCalls ns localToId targets decl = case decl.expression of
  PhpNativeFunction name args ret body ->
    let
      r = rewriteCallStmts ns localToId targets (Set.fromFoldable (map _.name args)) 0 body
    in
      { decl: decl { expression = PhpNativeFunction name args ret r.stmts }, used: r.used }
  PhpUncurriedFunction name args ret body ->
    let
      r = rewriteCallStmts ns localToId targets (Set.fromFoldable (map _.name args)) 0 body
    in
      { decl: decl { expression = PhpUncurriedFunction name args ret r.stmts }, used: r.used }
  PhpPrivateFunction name args ret body ->
    let
      r = rewriteCallStmts ns localToId targets (Set.fromFoldable (map _.name args)) 0 body
    in
      { decl: decl { expression = PhpPrivateFunction name args ret r.stmts }, used: r.used }
  PhpCompactLoop name args ret body ->
    let
      r = rewriteCallStmts ns localToId targets (Set.fromFoldable (map _.name args)) 0 body
    in
      { decl: decl { expression = PhpCompactLoop name args ret r.stmts }, used: r.used }
  PhpGlobalAssign name expr ->
    let
      r = rewriteInExpr ns localToId targets 0 expr
    in
      { decl: decl { expression = PhpGlobalAssign name r.expr }, used: r.used }
  _ -> { decl, used: Set.empty }

type RewriteResult =
  { stmts :: Array PhpExpr
  , nextId :: Int
  , used :: Set String
  }

rewriteCallStmts
  :: Array String
  -> Map String String
  -> Map String UnboxTarget
  -> Set String
  -> Int
  -> Array PhpExpr
  -> RewriteResult
rewriteCallStmts ns localToId targets initOutside initId = goBlock initOutside initId
  where
  goBlock :: Set String -> Int -> Array PhpExpr -> RewriteResult
  goBlock outside nid stmts = go outside nid stmts [] Set.empty

  go :: Set String -> Int -> Array PhpExpr -> Array PhpExpr -> Set String -> RewriteResult
  go outside nid xs acc used = case A.uncons xs of
    Nothing -> { stmts: acc, nextId: nid, used }
    Just { head: stmt, tail: rest } -> case stmt of
      -- Pattern A: `$v = f(args...)` where `$v` is strictly local to `rest`,
      -- projected at least once via `$v->valueI`, and never escapes or is reassigned.
      PhpAssign v rhs
        | not (isOutParamName v)
        , not (Set.member v outside)
        , Just { target, callArgs } <- matchTargetCall ns localToId targets rhs
        , not (A.null rest)
        , hasProjectedRead v target.sig.numFields rest
        , isOnlyProjectedIn v target.sig.numFields rest ->
            let
              rArgs = rewriteArgs nid callArgs
              uid = rArgs.nextId
              fieldVars = map (\i -> "__phpurs_ru_" <> show uid <> "_" <> show i)
                (A.range 0 (target.sig.numFields - 1))
              f0 = case A.head fieldVars of
                Just x -> x
                Nothing -> "__phpurs_ru_" <> show uid <> "_0"
              outVars = map PhpVar (A.drop 1 fieldVars)
              callStmt = PhpAssign f0 (PhpNamedCall target.unboxedPhpName (rArgs.args <> outVars))
              restSub = substProjectedVar v fieldVars rest
              used' = Set.insert target.declId (Set.union used rArgs.used)
              outside' = Set.union outside (varsInStmt callStmt)
            in
              go outside' (uid + 1) restSub (A.snoc acc callStmt) used'

      -- Pattern B1: `$v = (f(args...))->valueI`
      PhpAssign v (PhpPropertyAccess callExpr prop)
        | Just { target, callArgs } <- matchTargetCall ns localToId targets callExpr
        , Just idx <- parseValueFieldIndex prop target.sig.numFields ->
            let
              rArgs = rewriteArgs nid callArgs
              uid = rArgs.nextId
              fieldVars = map (\i -> "__phpurs_ru_" <> show uid <> "_" <> show i)
                (A.range 0 (target.sig.numFields - 1))
              f0 = case A.head fieldVars of
                Just x -> x
                Nothing -> "__phpurs_ru_" <> show uid <> "_0"
              fIdx = case A.index fieldVars idx of
                Just x -> x
                Nothing -> f0
              outVars = map PhpVar (A.drop 1 fieldVars)
              callStmt = PhpAssign f0 (PhpNamedCall target.unboxedPhpName (rArgs.args <> outVars))
              assignStmt =
                if idx == 0 then
                  PhpAssign v (PhpNamedCall target.unboxedPhpName (rArgs.args <> outVars))
                else
                  PhpAssign v (PhpVar fIdx)
              newStmts = if idx == 0 then [ assignStmt ] else [ callStmt, assignStmt ]
              used' = Set.insert target.declId (Set.union used rArgs.used)
              outside' = Set.union outside (varsInStmts newStmts)
            in
              go outside' (uid + 1) rest (acc <> newStmts) used'

      -- Pattern B2: `$v = fn((f(args...))->valueI, restArgs...)` where `fn` is side-effect-free lookup
      -- (first argument is evaluated immediately after pure callee lookup).
      PhpAssign v (PhpCall callee cArgs)
        | isPureCalleeExpr callee
        , Just { head: PhpPropertyAccess callExpr prop, tail: otherCArgs } <- A.uncons cArgs
        , Just { target, callArgs } <- matchTargetCall ns localToId targets callExpr
        , Just idx <- parseValueFieldIndex prop target.sig.numFields ->
            let
              rArgs = rewriteArgs nid callArgs
              rOther = rewriteArgs rArgs.nextId otherCArgs
              uid = rOther.nextId
              fieldVars = map (\i -> "__phpurs_ru_" <> show uid <> "_" <> show i)
                (A.range 0 (target.sig.numFields - 1))
              f0 = case A.head fieldVars of
                Just x -> x
                Nothing -> "__phpurs_ru_" <> show uid <> "_0"
              fIdx = case A.index fieldVars idx of
                Just x -> x
                Nothing -> f0
              outVars = map PhpVar (A.drop 1 fieldVars)
              callStmt = PhpAssign f0 (PhpNamedCall target.unboxedPhpName (rArgs.args <> outVars))
              rebuilt = PhpAssign v (PhpCall callee (A.cons (PhpVar fIdx) rOther.args))
              newStmts = [ callStmt, rebuilt ]
              used' = Set.insert target.declId (Set.union used (Set.union rArgs.used rOther.used))
              outside' = Set.union outside (varsInStmts newStmts)
            in
              go outside' (uid + 1) rest (acc <> newStmts) used'

      PhpReturn (PhpPropertyAccess callExpr prop)
        | Just { target, callArgs } <- matchTargetCall ns localToId targets callExpr
        , Just idx <- parseValueFieldIndex prop target.sig.numFields ->
            let
              rArgs = rewriteArgs nid callArgs
              uid = rArgs.nextId
              fieldVars = map (\i -> "__phpurs_ru_" <> show uid <> "_" <> show i)
                (A.range 0 (target.sig.numFields - 1))
              f0 = case A.head fieldVars of
                Just x -> x
                Nothing -> "__phpurs_ru_" <> show uid <> "_0"
              fIdx = case A.index fieldVars idx of
                Just x -> x
                Nothing -> f0
              outVars = map PhpVar (A.drop 1 fieldVars)
              newStmts =
                if idx == 0 then
                  [ PhpReturn (PhpNamedCall target.unboxedPhpName (rArgs.args <> outVars)) ]
                else
                  [ PhpAssign f0 (PhpNamedCall target.unboxedPhpName (rArgs.args <> outVars))
                  , PhpReturn (PhpVar fIdx)
                  ]
              used' = Set.insert target.declId (Set.union used rArgs.used)
              outside' = Set.union outside (varsInStmts newStmts)
            in
              go outside' (uid + 1) rest (acc <> newStmts) used'

      PhpIf cond t e ->
        let
          rc = rewriteInExpr ns localToId targets nid cond
          restVars = varsInStmts rest
          condVars = varsInStmt rc.expr
          tOutside = Set.union outside (Set.union condVars (Set.union (varsInStmts e) restVars))
          eOutside = Set.union outside (Set.union condVars (Set.union (varsInStmts t) restVars))
          rt = goBlock tOutside rc.nextId t
          re = goBlock eOutside rt.nextId e
          newStmt = PhpIf rc.expr rt.stmts re.stmts
          used' = Set.union used (Set.union rc.used (Set.union rt.used re.used))
          outside' = Set.union outside (varsInStmt newStmt)
        in
          go outside' re.nextId rest (A.snoc acc newStmt) used'

      PhpWhile cond b ->
        let
          rc = rewriteInExpr ns localToId targets nid cond
          bOutside = Set.union outside (Set.union (varsInStmt rc.expr) (varsInStmts rest))
          rb = goBlock bOutside rc.nextId b
          newStmt = PhpWhile rc.expr rb.stmts
          used' = Set.union used (Set.union rc.used rb.used)
          outside' = Set.union outside (varsInStmt newStmt)
        in
          go outside' rb.nextId rest (A.snoc acc newStmt) used'

      PhpTryCatch t errVar c ->
        let
          restVars = varsInStmts rest
          tOutside = Set.union outside (Set.insert errVar (Set.union (varsInStmts c) restVars))
          cOutside = Set.union outside (Set.insert errVar (Set.union (varsInStmts t) restVars))
          rt = goBlock tOutside nid t
          rc = goBlock cOutside rt.nextId c
          newStmt = PhpTryCatch rt.stmts errVar rc.stmts
          used' = Set.union used (Set.union rt.used rc.used)
          outside' = Set.union outside (varsInStmt newStmt)
        in
          go outside' rc.nextId rest (A.snoc acc newStmt) used'

      PhpSwitch subj cases def ->
        let
          rs = rewriteInExpr ns localToId targets nid subj
          baseOutside = Set.union outside (Set.union (varsInStmt rs.expr) (varsInStmts rest))
          allCaseVars = A.mapWithIndex (\i c -> Tuple i (varsInStmts c.stmts)) cases
          defVars = case def of
            Just d -> varsInStmts d
            Nothing -> Set.empty
          otherVarsExcept idx =
            foldl
              (\s (Tuple i vs) -> if i == idx then s else Set.union s vs)
              defVars
              allCaseVars
          rc = foldl
            ( \a (Tuple idx c) ->
                let
                  cOutside = Set.union baseOutside (otherVarsExcept idx)
                  rb = goBlock cOutside a.nextId c.stmts
                in
                  { cases: A.snoc a.cases (c { stmts = rb.stmts })
                  , nextId: rb.nextId
                  , used: Set.union a.used rb.used
                  }
            )
            { cases: [], nextId: rs.nextId, used: Set.union used rs.used }
            (A.mapWithIndex Tuple cases)
          rd = case def of
            Just d ->
              let
                dOutside = foldl (\s (Tuple _ vs) -> Set.union s vs) baseOutside allCaseVars
                rb = goBlock dOutside rc.nextId d
              in
                { def: Just rb.stmts, nextId: rb.nextId, used: Set.union rc.used rb.used }
            Nothing -> { def: Nothing, nextId: rc.nextId, used: rc.used }
          newStmt = PhpSwitch rs.expr rc.cases rd.def
          outside' = Set.union outside (varsInStmt newStmt)
        in
          go outside' rd.nextId rest (A.snoc acc newStmt) rd.used

      other ->
        let
          r = rewriteInExpr ns localToId targets nid other
          outside' = Set.union outside (varsInStmt r.expr)
        in
          go outside' r.nextId rest (A.snoc acc r.expr) (Set.union used r.used)

  rewriteArgs nid args = foldl
    ( \a arg ->
        let
          r = rewriteInExpr ns localToId targets a.nextId arg
        in
          { args: A.snoc a.args r.expr, nextId: r.nextId, used: Set.union a.used r.used }
    )
    { args: [], nextId: nid, used: Set.empty }
    args

isPureCalleeExpr :: PhpExpr -> Boolean
isPureCalleeExpr = case _ of
  PhpVar _ -> true
  PhpGlobalVar _ _ -> true
  PhpCall (PhpGlobalVar (Just [ "Safe", "Coerce" ]) "coerce") [ PhpNull ] -> true
  _ -> false

rewriteInExpr
  :: Array String
  -> Map String String
  -> Map String UnboxTarget
  -> Int
  -> PhpExpr
  -> { expr :: PhpExpr, nextId :: Int, used :: Set String }
rewriteInExpr ns localToId targets initId = go initId
  where
  go nid expr = case expr of
    PhpFunction caps args ret body ->
      let
        outside = Set.fromFoldable (map _.name args <> map stripRef caps)
        r = rewriteCallStmts ns localToId targets outside nid body
      in
        { expr: PhpFunction caps args ret r.stmts, nextId: r.nextId, used: r.used }
    PhpCompactFunction caps args ret body ->
      let
        outside = Set.fromFoldable (map _.name args <> map stripRef caps)
        r = rewriteCallStmts ns localToId targets outside nid body
      in
        { expr: PhpCompactFunction caps args ret r.stmts, nextId: r.nextId, used: r.used }
    PhpAssign v rhs ->
      let
        r = go nid rhs
      in
        { expr: PhpAssign v r.expr, nextId: r.nextId, used: r.used }
    PhpAssignExpr lhs rhs ->
      let
        rl = go nid lhs
        rr = go rl.nextId rhs
      in
        { expr: PhpAssignExpr rl.expr rr.expr, nextId: rr.nextId, used: Set.union rl.used rr.used }
    PhpReturn e ->
      let
        r = go nid e
      in
        { expr: PhpReturn r.expr, nextId: r.nextId, used: r.used }
    PhpCall fn args ->
      let
        rf = go nid fn
        ra = goArr rf.nextId args
      in
        { expr: PhpCall rf.expr ra.exprs, nextId: ra.nextId, used: Set.union rf.used ra.used }
    PhpNamedCall name args ->
      let
        ra = goArr nid args
      in
        { expr: PhpNamedCall name ra.exprs, nextId: ra.nextId, used: ra.used }
    PhpDirectCall name args ->
      let
        ra = goArr nid args
      in
        { expr: PhpDirectCall name ra.exprs, nextId: ra.nextId, used: ra.used }
    PhpNew cls args ->
      let
        ra = goArr nid args
      in
        { expr: PhpNew cls ra.exprs, nextId: ra.nextId, used: ra.used }
    PhpArray args ->
      let
        ra = goArr nid args
      in
        { expr: PhpArray ra.exprs, nextId: ra.nextId, used: ra.used }
    PhpAssocArray props ->
      let
        rp = foldl
          ( \a p ->
              let
                r = go a.nextId p.value
              in
                { props: A.snoc a.props (p { value = r.expr })
                , nextId: r.nextId
                , used: Set.union a.used r.used
                }
          )
          { props: [], nextId: nid, used: Set.empty }
          props
      in
        { expr: PhpAssocArray rp.props, nextId: rp.nextId, used: rp.used }
    PhpPropertyAccess e p ->
      let
        r = go nid e
      in
        { expr: PhpPropertyAccess r.expr p, nextId: r.nextId, used: r.used }
    PhpRecordAccess e p ->
      let
        r = go nid e
      in
        { expr: PhpRecordAccess r.expr p, nextId: r.nextId, used: r.used }
    PhpArrayIndex a i ->
      let
        ra = go nid a
        ri = go ra.nextId i
      in
        { expr: PhpArrayIndex ra.expr ri.expr, nextId: ri.nextId, used: Set.union ra.used ri.used }
    PhpBinOp op l r ->
      let
        rl = go nid l
        rr = go rl.nextId r
      in
        { expr: PhpBinOp op rl.expr rr.expr, nextId: rr.nextId, used: Set.union rl.used rr.used }
    PhpUnaryOp op e ->
      let
        r = go nid e
      in
        { expr: PhpUnaryOp op r.expr, nextId: r.nextId, used: r.used }
    PhpInstanceOf e cls ->
      let
        r = go nid e
      in
        { expr: PhpInstanceOf r.expr cls, nextId: r.nextId, used: r.used }
    PhpClone e ->
      let
        r = go nid e
      in
        { expr: PhpClone r.expr, nextId: r.nextId, used: r.used }
    PhpTernary c t e ->
      let
        rc = go nid c
        rt = go rc.nextId t
        re = go rt.nextId e
      in
        { expr: PhpTernary rc.expr rt.expr re.expr
        , nextId: re.nextId
        , used: Set.union rc.used (Set.union rt.used re.used)
        }
    PhpThrow e ->
      let
        r = go nid e
      in
        { expr: PhpThrow r.expr, nextId: r.nextId, used: r.used }
    other -> { expr: other, nextId: nid, used: Set.empty }

  goArr nid xs = foldl
    ( \a x ->
        let
          r = go a.nextId x
        in
          { exprs: A.snoc a.exprs r.expr, nextId: r.nextId, used: Set.union a.used r.used }
    )
    { exprs: [], nextId: nid, used: Set.empty }
    xs

matchTargetCall
  :: Array String
  -> Map String String
  -> Map String UnboxTarget
  -> PhpExpr
  -> Maybe { target :: UnboxTarget, callArgs :: Array PhpExpr }
matchTargetCall ns localToId targets expr = case matchLocalCall ns localToId expr of
  Just { targetId, args } -> case Map.lookup targetId targets of
    Just target | A.length args == target.arity -> Just { target, callArgs: args }
    _ -> Nothing
  Nothing -> Nothing

matchLocalCall
  :: Array String
  -> Map String String
  -> PhpExpr
  -> Maybe { targetId :: String, args :: Array PhpExpr }
matchLocalCall ns localToId expr =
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

parseValueFieldIndex :: String -> Int -> Maybe Int
parseValueFieldIndex prop numFields = case prop of
  "value0" | 0 < numFields -> Just 0
  "value1" | 1 < numFields -> Just 1
  "value2" | 2 < numFields -> Just 2
  "value3" | 3 < numFields -> Just 3
  _ -> Nothing

-- | True iff `target` is read via `->valueI` at least once in `stmts`.
hasProjectedRead :: String -> Int -> Array PhpExpr -> Boolean
hasProjectedRead target numFields = any go
  where
  go = case _ of
    PhpPropertyAccess (PhpVar v) prop | v == target ->
      case parseValueFieldIndex prop numFields of
        Just _ -> true
        Nothing -> false
    PhpFunction _ _ _ _ -> false
    PhpCompactFunction _ _ _ _ -> false
    other -> any go (children other)

varsInStmts :: Array PhpExpr -> Set String
varsInStmts = foldl (\acc s -> Set.union acc (varsInStmt s)) Set.empty

varsInStmt :: PhpExpr -> Set String
varsInStmt = go
  where
  go = case _ of
    PhpVar v -> Set.singleton v
    PhpAssign v rhs -> Set.insert v (go rhs)
    PhpFunction caps _ _ _ -> Set.fromFoldable (map stripRef caps)
    PhpCompactFunction caps _ _ _ -> Set.fromFoldable (map stripRef caps)
    other -> foldl (\acc c -> Set.union acc (go c)) Set.empty (children other)

-- | True iff `target` is never reassigned, never captured by any nested closure,
-- | and every single read of `target` in `stmts` is `PhpPropertyAccess (PhpVar target) "valueI"`
-- | with `0 <= I < numFields`.
isOnlyProjectedIn :: String -> Int -> Array PhpExpr -> Boolean
isOnlyProjectedIn target numFields = all goStmt
  where
  goStmt = case _ of
    PhpAssign v rhs -> v /= target && goExpr rhs
    PhpAssignExpr (PhpVar v) _ | v == target -> false
    PhpAssignExpr lhs rhs -> goExpr lhs && goExpr rhs
    PhpIf cond t e -> goExpr cond && all goStmt t && all goStmt e
    PhpWhile cond b -> goExpr cond && all goStmt b
    PhpTryCatch t errVar c -> errVar /= target && all goStmt t && all goStmt c
    PhpSwitch subj cases def ->
      goExpr subj
        && all (\c -> all goExpr c.matchCases && all goStmt c.stmts) cases
        && case def of
          Just d -> all goStmt d
          Nothing -> true
    other -> goExpr other

  goExpr = case _ of
    PhpPropertyAccess (PhpVar v) prop | v == target ->
      case parseValueFieldIndex prop numFields of
        Just _ -> true
        Nothing -> false
    PhpVar v -> v /= target
    PhpFunction caps _ _ _ -> not (any (\c -> stripRef c == target) caps)
    PhpCompactFunction caps _ _ _ -> not (any (\c -> stripRef c == target) caps)
    other -> all goExpr (children other)

substProjectedVar :: String -> Array String -> Array PhpExpr -> Array PhpExpr
substProjectedVar target fieldVars = map go
  where
  numFields = A.length fieldVars
  go = case _ of
    PhpPropertyAccess (PhpVar v) prop
      | v == target
      , Just idx <- parseValueFieldIndex prop numFields
      , Just fv <- A.index fieldVars idx -> PhpVar fv
    PhpAssign v rhs -> PhpAssign v (go rhs)
    PhpAssignExpr lhs rhs -> PhpAssignExpr (go lhs) (go rhs)
    PhpReturn e -> PhpReturn (go e)
    PhpThrow e -> PhpThrow (go e)
    PhpCall fn args -> PhpCall (go fn) (map go args)
    PhpNamedCall name args -> PhpNamedCall name (map go args)
    PhpDirectCall name args -> PhpDirectCall name (map go args)
    PhpNew cls args -> PhpNew cls (map go args)
    PhpArray args -> PhpArray (map go args)
    PhpAssocArray props -> PhpAssocArray (map (\p -> p { value = go p.value }) props)
    PhpPropertyAccess e p -> PhpPropertyAccess (go e) p
    PhpRecordAccess e p -> PhpRecordAccess (go e) p
    PhpArrayIndex a i -> PhpArrayIndex (go a) (go i)
    PhpBinOp op l r -> PhpBinOp op (go l) (go r)
    PhpUnaryOp op e -> PhpUnaryOp op (go e)
    PhpInstanceOf e cls -> PhpInstanceOf (go e) cls
    PhpClone e -> PhpClone (go e)
    PhpTernary c t e -> PhpTernary (go c) (go t) (go e)
    PhpMatch s cs d -> PhpMatch (go s) (map (\c -> { val: go c.val, body: go c.body }) cs) (go d)
    PhpIf c t e -> PhpIf (go c) (map go t) (map go e)
    PhpWhile c b -> PhpWhile (go c) (map go b)
    PhpTryCatch t errVar c -> PhpTryCatch (map go t) errVar (map go c)
    PhpSwitch s cs d ->
      PhpSwitch (go s)
        (map (\c -> { matchCases: map go c.matchCases, stmts: map go c.stmts }) cs)
        (map (map go) d)
    PhpFunction caps args ret body -> PhpFunction caps args ret body
    PhpCompactFunction caps args ret body -> PhpCompactFunction caps args ret body
    other -> other

mentionsVarInExpr :: String -> PhpExpr -> Boolean
mentionsVarInExpr target = go
  where
  go = case _ of
    PhpVar v -> v == target
    PhpAssign v rhs -> v == target || go rhs
    PhpRaw s -> String.contains (Pattern ("$" <> target)) s
    PhpFunction caps _ _ _ -> any (\c -> stripRef c == target) caps
    PhpCompactFunction caps _ _ _ -> any (\c -> stripRef c == target) caps
    other -> any go (children other)

stripRef :: String -> String
stripRef s = if String.take 1 s == "&" then String.drop 1 s else s
