-- | Shared AST matchers and effect-statement helpers for `Effect`/`ST` loop
-- | lowering.
module Phpurs.CodeGen.Loops.EffectLoops.Support
  ( discardEffectStmt
  , isBoolLit
  , isFailTco
  , isInertPhpExpr
  , isStepTagCheck
  , isStepValue0
  , matchSingleArgCall
  , peelLocalAlias
  , sameStepFn
  , unwrapDefer
  ) where

import Prelude

import Data.Maybe (Maybe(..))
import Data.Tuple (Tuple(..))
import Phpurs.CodeGen.Effects (executeIfOpaque, isEffectNode)
import Phpurs.CodeGen.Loops.Common (flattenAnyCall, isLocalTco, peelTco)
import Phpurs.PhpAst (PhpExpr(..))
import PureScript.Backend.Optimizer.Codegen.Tco (TcoExpr)
import PureScript.Backend.Optimizer.CoreFn (Ident(..), Literal(..), ModuleName(..), Qualified(..))
import PureScript.Backend.Optimizer.Syntax
  ( BackendAccessor(..)
  , BackendOperator(..)
  , BackendOperator1(..)
  , BackendSyntax(..)
  , Level
  )

-- | Statement list to discard an effect's return value while preserving side effects.
discardEffectStmt :: TcoExpr -> PhpExpr -> Array PhpExpr
discardEffectStmt expr phpExpr =
  if not (isEffectNode expr) then
    [ executeIfOpaque expr phpExpr ]
  else if isInertPhpExpr phpExpr then []
  else [ phpExpr ]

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

unwrapDefer :: TcoExpr -> Tuple Boolean TcoExpr
unwrapDefer expr = case peelTco expr of
  EffectDefer inner -> Tuple true inner
  _ -> Tuple false expr

matchSingleArgCall :: TcoExpr -> Maybe (Tuple TcoExpr TcoExpr)
matchSingleArgCall expr = case flattenAnyCall expr of
  Tuple fn [ arg ] -> Just (Tuple fn arg)
  _ -> Nothing

peelLocalAlias :: Level -> TcoExpr -> Tuple Level TcoExpr
peelLocalAlias lvl expr = case peelTco expr of
  Let _ aliasLvl val inner | isLocalTco lvl val -> peelLocalAlias aliasLvl inner
  _ -> Tuple lvl expr

sameStepFn :: TcoExpr -> TcoExpr -> Boolean
sameStepFn a b = case peelTco a, peelTco b of
  Local _ l1, Local _ l2 -> l1 == l2
  Var q1, Var q2 -> q1 == q2
  _, _ -> false

isStepTagCheck :: String -> Level -> TcoExpr -> Boolean
isStepTagCheck tag targetLvl expr = case peelTco expr of
  PrimOp (Op1 (OpIsTag (Qualified (Just (ModuleName "Control.Monad.Rec.Class")) (Ident name))) arg) ->
    name == tag && isLocalTco targetLvl arg
  _ -> false

isStepValue0 :: String -> Level -> TcoExpr -> Boolean
isStepValue0 tag targetLvl expr = case peelTco expr of
  Accessor arg
    ( GetCtorField (Qualified (Just (ModuleName "Control.Monad.Rec.Class")) (Ident name)) _ _ _
        "value0"
        _
    ) ->
    name == tag && isLocalTco targetLvl arg
  _ -> false

isFailTco :: TcoExpr -> Boolean
isFailTco expr = case peelTco expr of
  Fail _ -> true
  _ -> false

isBoolLit :: Boolean -> TcoExpr -> Boolean
isBoolLit expected expr = case peelTco expr of
  Lit (LitBoolean b) -> b == expected
  _ -> false
