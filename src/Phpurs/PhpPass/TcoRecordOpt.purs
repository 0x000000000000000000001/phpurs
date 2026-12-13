-- | General PHP-AST TCO record optimizations:
-- | 1. Nested/flat record & product-constructor literal scalarization for
-- |    non-escaping TCO loop accumulators (`Scalarize`), covering both
-- |    function-level and inline `LetRec` `tco_loop_*` loops.
-- | 2. Clone-chain record scalarization (`CloneScalarize`) for rollback and
-- |    chained `clone` updates.
-- | 3. Unique-ownership single-clone fallback (`InPlace`).
-- | 4. Flat-record state scalarization for `Effect`/`ST` `tailRecM` loops
-- |    (`EffectLoop`).
module Phpurs.PhpPass.TcoRecordOpt (optimize) where

import Prelude

import Data.Array as A
import Data.Foldable (any, foldl)
import Data.Maybe (Maybe(..), isJust)
import Data.Set (Set)
import Data.Set as Set
import Data.String as String
import Data.String.Pattern (Pattern(..))
import Phpurs.PhpAst (PhpDecl, PhpExpr(..), PhpFile)
import Phpurs.PhpAst.Analysis (containsGoto, hasTryCatch, mentionsVar)
import Phpurs.PhpAst.Traversal (mapChildren)
import Phpurs.PhpPass.TcoRecordOpt.CloneScalarize (tryCloneScalarizeParam)
import Phpurs.PhpPass.TcoRecordOpt.EffectLoop (optimizeEffectLoops)
import Phpurs.PhpPass.TcoRecordOpt.InPlace (trySingleCloneParam)
import Phpurs.PhpPass.TcoRecordOpt.Scalarize (tryScalarizeParam, tryScalarizeParamWith)
import Phpurs.PhpPass.TcoRecordOpt.Support (hasLabel, parseTailJumpAt)

optimize :: PhpFile -> PhpFile
optimize file = file { decls = map optimizeDecl file.decls }

optimizeDecl :: PhpDecl -> PhpDecl
optimizeDecl decl = case decl.expression of
  PhpNativeFunction name args ret body ->
    decl { expression = PhpNativeFunction name args ret (optimizeBody args body) }
  PhpPrivateFunction name args ret body ->
    decl { expression = PhpPrivateFunction name args ret (optimizeBody args body) }
  PhpUncurriedFunction name args ret body ->
    decl { expression = PhpUncurriedFunction name args ret (optimizeBody args body) }
  PhpGlobalAssign name rhs ->
    decl { expression = PhpGlobalAssign name (optimizeNested rhs) }
  _ -> decl

optimizeNested :: PhpExpr -> PhpExpr
optimizeNested = case _ of
  PhpFunction caps args ret body ->
    PhpFunction caps args ret (optimizeInlineLoops (optimizeEffectLoops (map optimizeNested body)))
  PhpCompactFunction caps args ret body ->
    PhpCompactFunction caps args ret
      (optimizeInlineLoops (optimizeEffectLoops (map optimizeNested body)))
  other -> mapChildren optimizeNested other

optimizeBody :: Array { name :: String, type_ :: String } -> Array PhpExpr -> Array PhpExpr
optimizeBody args body =
  let
    effOpt = optimizeEffectLoops body
    topOpt = case A.uncons effOpt of
      Just { head: PhpLabel label, tail }
        | isTcoLabel label
        , not (any (hasLabel label) tail)
        , not (hasTryCatch tail) ->
            let
              paramNames = A.mapMaybe
                (\a -> if a.type_ == "&" then Nothing else Just a.name)
                args
              step acc p = case tryScalarizeParam label p acc of
                Just next -> next
                Nothing -> case tryCloneScalarizeParam label p acc of
                  Just next -> next
                  Nothing -> case trySingleCloneParam label p acc of
                    Just next -> next
                    Nothing -> acc
            in
              foldl step effOpt paramNames
      _ -> effOpt
  in
    optimizeInlineLoops topOpt

isTcoLabel :: String -> Boolean
isTcoLabel label = isJust (String.stripPrefix (Pattern "tco_loop_") label)

-- | Scalarizes nested inline `LetRec` `tco_loop_*` loops sitting at index > 0
-- | inside a block (e.g. an inner stream fold inside an outer benchmark loop).
optimizeInlineLoops :: Array PhpExpr -> Array PhpExpr
optimizeInlineLoops stmts =
  let
    labels = A.mapMaybe extractInlineLabel (A.drop 1 stmts)
  in
    foldl optimizeOneInlineLoop stmts labels
  where
  extractInlineLabel = case _ of
    PhpLabel l | isTcoLabel l -> Just l
    _ -> Nothing

optimizeOneInlineLoop :: Array PhpExpr -> String -> Array PhpExpr
optimizeOneInlineLoop body label = case A.findIndex (\s -> s == PhpLabel label) body of
  Just k | k > 0 -> case findLastGotoIdx label (k + 1) body of
    Nothing -> body
    Just lastGotoIdx ->
      let
        preLoop = A.take k body
        loopRegion = A.slice (k + 1) (lastGotoIdx + 1) body
        postLoop = A.drop (lastGotoIdx + 1) body
      in
        if
          any (hasLabel label) loopRegion
            || hasTryCatch loopRegion
            || any (containsGoto label) preLoop
            || any (containsGoto label) postLoop then body
        else
          let
            params = A.filter (\p -> not (any (mentionsVar p) postLoop))
              (A.fromFoldable (collectLoopParams label loopRegion))
            exitVars = collectInlineExitVars loopRegion
            prefixPlusLoop = preLoop <> [ PhpLabel label ] <> loopRegion
            optRegion = foldl
              ( \acc p -> case tryScalarizeParamWith exitVars label p acc of
                  Just next -> next
                  Nothing -> acc
              )
              prefixPlusLoop
              params
          in
            optRegion <> postLoop
  _ -> body

findLastGotoIdx :: String -> Int -> Array PhpExpr -> Maybe Int
findLastGotoIdx label startIdx stmts = go (A.length stmts - 1)
  where
  go i
    | i < startIdx = Nothing
    | Just s <- A.index stmts i, containsGoto label s = Just i
    | otherwise = go (i - 1)

collectLoopParams :: String -> Array PhpExpr -> Set String
collectLoopParams label = goBlock
  where
  goBlock stmts = case parseTailJumpAt label stmts of
    Just slice ->
      Set.unions
        [ Set.fromFoldable (map _.param slice.assigns)
        , Set.unions (map goStmt slice.prefix)
        , Set.unions (map goStmt slice.suffix)
        ]
    Nothing -> Set.unions (map goStmt stmts)
  goStmt = case _ of
    PhpIf _ t e -> Set.union (goBlock t) (goBlock e)
    PhpWhile _ b -> goBlock b
    PhpSwitch _ cs md ->
      Set.unions (map (\c -> goBlock c.stmts) cs)
        <> case md of
          Just d -> goBlock d
          Nothing -> Set.empty
    _ -> Set.empty

-- | Variables assigned inside `loopRegion` and never read anywhere inside
-- | `loopRegion` (e.g. `$__t22 = $acc; goto end_branch_22;`).
collectInlineExitVars :: Array PhpExpr -> Set String
collectInlineExitVars loopRegion =
  let
    assigned = collectAssignedVars loopRegion
  in
    Set.filter (\v -> not (any (readsVarInStmt v) loopRegion)) assigned

collectAssignedVars :: Array PhpExpr -> Set String
collectAssignedVars = foldl go Set.empty
  where
  go acc = case _ of
    PhpAssign v _ -> Set.insert v acc
    PhpIf _ t e -> foldl go (foldl go acc t) e
    PhpWhile _ b -> foldl go acc b
    PhpSwitch _ cs md ->
      let
        a1 = foldl (\s c -> foldl go s c.stmts) acc cs
      in
        case md of
          Just d -> foldl go a1 d
          Nothing -> a1
    _ -> acc

readsVarInStmt :: String -> PhpExpr -> Boolean
readsVarInStmt v = case _ of
  PhpAssign _ rhs -> mentionsVar v rhs
  PhpIf c t e -> mentionsVar v c || any (readsVarInStmt v) t || any (readsVarInStmt v) e
  PhpWhile c b -> mentionsVar v c || any (readsVarInStmt v) b
  PhpSwitch s cs md ->
    mentionsVar v s
      || any (\c -> any (mentionsVar v) c.matchCases || any (readsVarInStmt v) c.stmts) cs
      || case md of
        Just d -> any (readsVarInStmt v) d
        Nothing -> false
  other -> mentionsVar v other
