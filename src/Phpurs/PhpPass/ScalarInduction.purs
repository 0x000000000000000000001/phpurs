-- | Guarded closed-form scalar induction (SCEV-style) lowering for pure
-- | straight-line and 2-branch constant-step integer TCO loops.
-- |
-- | Supported recurrence classes:
-- |   - `LinearAdd` / `LinearSub`: `$v = $v +/- $delta`
-- |   - `ArithSeries`: `$v = $v +/- $iv`
-- |   - `FilteredSeries`: `$v = ($iv % m === r) ? ($v +/- $iv) : $v`
-- |   - `LastWrite`: `$v = f($iv)` (pure function of final iteration value)
-- |
-- | Falls back cleanly to the original loop on non-integer inputs, wrong signs,
-- | or 64-bit int overflow.
module Phpurs.PhpPass.ScalarInduction
  ( optimize
  ) where

import Prelude

import Data.Array as A
import Data.Map as Map
import Data.Maybe (Maybe(..))
import Data.Set (Set)
import Data.Set as Set
import Phpurs.PhpAst (PhpExpr(..), PhpFile)
import Phpurs.PhpAst.Analysis
  ( SingleEntryLoop
  , allMentionedVars
  , isExitOnlyBlock
  , sliceSingleEntryTcoLoop
  )
import Phpurs.PhpAst.Traversal (mapBlocks, mapFunctionBodies)
import Phpurs.PhpPass.ScalarInduction.Analyze
  ( buildLoopStepMap
  , classifyLiveVars
  , computeLiveVars
  , matchExitSpec
  )
import Phpurs.PhpPass.ScalarInduction.Emit (emitClosedForm)

optimize :: PhpFile -> PhpFile
optimize file =
  file
    { decls = map (\d -> d { expression = mapFunctionBodies processBody d.expression }) file.decls }

processBody :: Array PhpExpr -> Array PhpExpr
processBody stmts0 = rewriteBlock (allMentionedVars stmts0) stmts0

rewriteBlock :: Set String -> Array PhpExpr -> Array PhpExpr
rewriteBlock existing0 stmts0 = go existing0 [] 0 stmts0
  where
  go existing before i stmts
    | i >= A.length stmts = before
    | Just loop <- sliceSingleEntryTcoLoop i stmts
    , Just res <- tryCloseLoop existing loop =
        go res.existing (before <> res.emitted) 0 loop.suffix
    | otherwise = case A.index stmts i of
        Just stmt ->
          go existing (A.snoc before (mapBlocks (rewriteBlock existing) stmt)) (i + 1) stmts
        Nothing -> before

tryCloseLoop
  :: Set String
  -> SingleEntryLoop
  -> Maybe { existing :: Set String, emitted :: Array PhpExpr }
tryCloseLoop existing loop = case A.uncons loop.body of
  Just { head: exitIf@(PhpIf exitCond exitBody []), tail: rest1 }
    | isExitOnlyBlock loop.label loop.internalLabels exitBody -> do
        stepMap <- buildLoopStepMap loop.label rest1
        let
          modified = Set.fromFoldable (Map.keys stepMap)
          liveSet = computeLiveVars modified stepMap exitCond exitBody loop.suffix
        exitSpec <- matchExitSpec modified stepMap exitCond
        rules <- classifyLiveVars exitSpec modified liveSet stepMap
        let res = emitClosedForm existing loop.label exitIf exitSpec rules loop.body
        Just { existing: res.existing, emitted: res.emitted }
  _ -> Nothing
