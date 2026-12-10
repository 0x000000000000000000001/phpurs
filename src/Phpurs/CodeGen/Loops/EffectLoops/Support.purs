-- | Shared AST matchers and effect-statement helpers for `Effect`/`ST` loop
-- | lowering.
module Phpurs.CodeGen.Loops.EffectLoops.Support
  ( discardEffectStmt
  , isBoolLit
  , isFailTco
  , isInertPhpExpr
  , matchSingleArgCall
  , peelLocalAlias
  , sameStepFn
  , unwrapDefer
  ) where

import Prelude

import Data.Maybe (Maybe(..))
import Data.Tuple (Tuple(..))
import Phpurs.CodeGen.Effects (executeIfOpaque, isBranchOrFail, isEffectNode)
import Phpurs.CodeGen.Loops.Common (flattenAnyCall, isLocalTco, peelTco)
import Phpurs.PhpAst (PhpExpr(..))
import PureScript.Backend.Optimizer.Codegen.Tco (TcoExpr)
import PureScript.Backend.Optimizer.CoreFn (Literal(..))
import PureScript.Backend.Optimizer.Syntax (BackendSyntax(..), Level)

-- | Statement list to discard an effect's return value while preserving side
-- | effects: opaque non-effect expressions are executed via `executeEffect`,
-- | while already-executed effect/branch/fail expressions drop inert results.
discardEffectStmt :: TcoExpr -> PhpExpr -> Array PhpExpr
discardEffectStmt expr phpExpr =
  if not (isEffectNode expr || isBranchOrFail expr) then
    [ executeIfOpaque expr phpExpr ]
  else if isInertPhpExpr phpExpr then []
  else [ phpExpr ]

-- | Return `true` for side-effect-free PHP literals, local variable reads, and
-- | `Data.Unit.unit` that can be dropped in statement position.
isInertPhpExpr :: PhpExpr -> Boolean
isInertPhpExpr = case _ of
  PhpNull -> true
  PhpInt _ -> true
  PhpNumber _ -> true
  PhpString _ -> true
  PhpBoolean _ -> true
  PhpVar _ -> true
  PhpGlobalVar (Just [ "Data", "Unit" ]) "unit" -> true
  _ -> false

-- | Strip an outer `EffectDefer` wrapper, returning whether one was present.
unwrapDefer :: TcoExpr -> Tuple Boolean TcoExpr
unwrapDefer expr = case peelTco expr of
  EffectDefer inner -> Tuple true inner
  _ -> Tuple false expr

-- | Match a saturated single-argument call `fn arg`.
matchSingleArgCall :: TcoExpr -> Maybe (Tuple TcoExpr TcoExpr)
matchSingleArgCall expr = case flattenAnyCall expr of
  Tuple fn [ arg ] -> Just (Tuple fn arg)
  _ -> Nothing

-- | Peel chains of `Let _ alias (Local _ lvl) inner`, returning the final
-- | aliased `Level` and inner expression.
peelLocalAlias :: Level -> TcoExpr -> Tuple Level TcoExpr
peelLocalAlias lvl expr = case peelTco expr of
  Let _ aliasLvl val inner | isLocalTco lvl val -> peelLocalAlias aliasLvl inner
  _ -> Tuple lvl expr

-- | Test whether two expressions refer to the same local or global step function.
sameStepFn :: TcoExpr -> TcoExpr -> Boolean
sameStepFn a b = case peelTco a, peelTco b of
  Local _ l1, Local _ l2 -> l1 == l2
  Var q1, Var q2 -> q1 == q2
  _, _ -> false

-- | Test whether an expression is a `Fail` node after peeling type annotations.
isFailTco :: TcoExpr -> Boolean
isFailTco expr = case peelTco expr of
  Fail _ -> true
  _ -> false

-- | Test whether an expression is a specific boolean literal.
isBoolLit :: Boolean -> TcoExpr -> Boolean
isBoolLit expected expr = case peelTco expr of
  Lit (LitBoolean b) -> b == expected
  _ -> false
