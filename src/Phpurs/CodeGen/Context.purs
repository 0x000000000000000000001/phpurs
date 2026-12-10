-- | Shared state of expression translation: loop scope, lexical names and
-- | evaluation position. Kept separate from signature helpers so the core can
-- | be split without importing the whole code generator.
module Phpurs.CodeGen.Context
  ( LoopContext
  , TranslationContext
  , TranslationResult
  , TranslatedValues
  , UnboxedMaybe(..)
  , initialContext
  , valueContext
  ) where

import Data.Map (Map)
import Data.Map as Map
import Data.Set (Set)
import Data.Set as Set
import Phpurs.PhpAst (PhpExpr)

-- | Representation of a deforested `Data.Maybe.Maybe` local variable.
data UnboxedMaybe
  = NullableMaybe String
  | NonNegMaybe String
  | FlaggedMaybe { flagVar :: String, valVar :: String }

-- | Statements must execute before the result expression is consumed. `nextId`
-- | is threaded through siblings so their live temporaries cannot collide.
type TranslationResult = { stmts :: Array PhpExpr, expr :: PhpExpr, nextId :: Int }

type TranslatedValues = { stmts :: Array PhpExpr, exprs :: Array PhpExpr, nextId :: Int }

type LoopContext =
  { ident :: String
  , params :: Array String
  , varPrefix :: String
  , labelName :: String
  , direct :: Boolean
  , effectLoop :: Boolean
  }

-- | Lexical scope and evaluation position for one expression. A value operand
-- | starts outside the enclosing tail/effect position; binding bodies inherit it.
type TranslationContext =
  { moduleName :: String
  , recursiveVars :: Array String
  , boundVars :: Map String String -- Optimizer local IDs -> renamed PHP locals.
  , scalarRecordVars :: Map String (Map String String) -- Local IDs -> prop -> scalar PHP local.
  -- Unboxed Maybe locals.
  , nullableMaybeVars :: Map String UnboxedMaybe
  -- Non-escaping local STArray bindings stored directly as plain PHP arrays.
  , unboxedSTArrays :: Map String String
  , loops :: Array LoopContext
  , isTail :: Boolean
  , inEffectBlock :: Boolean -- Already lowering an effect-executing body.
  , inEffectTail :: Boolean -- Inside an `EffectBind` continuation where opaque effects execute.
  , allowDirect :: Boolean -- Parameters may replace buffered TCO registers.
  , knownDataAdts :: Set String -- Real `data` ADTs (never erased newtypes) in scope.
  }

-- | The module name uses the PHP global-key spelling, e.g. `Data_Maybe`.
initialContext :: String -> TranslationContext
initialContext moduleName =
  { moduleName
  , recursiveVars: []
  , boundVars: Map.empty
  , scalarRecordVars: Map.empty
  , nullableMaybeVars: Map.empty
  , unboxedSTArrays: Map.empty
  , loops: []
  , isTail: false
  , inEffectBlock: false
  , inEffectTail: false
  , allowDirect: true
  , knownDataAdts: Set.empty
  }

valueContext :: TranslationContext -> TranslationContext
valueContext ctx = ctx { loops = [], isTail = false, inEffectBlock = false, inEffectTail = false }
