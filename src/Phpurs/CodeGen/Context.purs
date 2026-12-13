-- | Shared state of expression translation: loop scope, lexical names and
-- | evaluation position. Kept separate from signature helpers so the core can
-- | be split without importing the whole code generator.
module Phpurs.CodeGen.Context
  ( LoopContext
  , TranslationContext
  , TranslationResult
  , TranslatedValues
  , UnboxedMaybe(..)
  , bindLocalVar
  , bindLocalVars
  , clearDeforested
  , initialContext
  , shadowLocalVar
  , shadowLocalVars
  , valueContext
  ) where

import Prelude

import Data.Foldable (foldl)
import Data.Map (Map)
import Data.Map as Map
import Data.Set (Set)
import Data.Set as Set
import Data.String (Pattern(..), Replacement(..), replaceAll)
import Data.Tuple (Tuple(..))
import Phpurs.PhpAst (PhpExpr)
import Phpurs.PhpAst.FreeVars (newFreeVars)
import PureScript.Backend.Optimizer.Codegen.Tco (TcoExpr)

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
  { moduleName :: String -- Underscored global-key spelling, e.g. `Data_Maybe`.
  , rawModuleName :: String -- Dotted PureScript module name, e.g. `Data.Maybe`.
  , recursiveVars :: Array String
  , boundVars :: Map String String -- Optimizer local IDs -> renamed PHP locals.
  , scalarRecordVars :: Map String (Map String String) -- Local IDs -> prop -> scalar PHP local.
  -- Deforested `Maybe` locals (`NullableMaybe`, `NonNegMaybe`, `FlaggedMaybe`).
  , unboxedMaybeVars :: Map String UnboxedMaybe
  -- Non-escaping local STArray bindings stored directly as plain PHP arrays.
  , unboxedSTArrays :: Map String String
  , loops :: Array LoopContext
  , isTail :: Boolean
  , inEffectBlock :: Boolean -- Already lowering an effect-executing body.
  , inEffectTail :: Boolean -- Inside an `EffectBind` continuation where opaque effects execute.
  , allowDirect :: Boolean -- Parameters may replace buffered TCO registers.
  , knownDataAdts :: Set String -- Real `data` ADTs (never erased newtypes) in scope.
  , freeVars :: TcoExpr -> Set String -- Per-binding-group memoized free-variable lookup.
  }

-- | Accepts a dotted PureScript module name (e.g. `Data.Maybe`) and derives
-- | the underscored global-key spelling alongside it.
initialContext :: String -> TranslationContext
initialContext rawModuleName =
  { moduleName: replaceAll (Pattern ".") (Replacement "_") rawModuleName
  , rawModuleName
  , recursiveVars: []
  , boundVars: Map.empty
  , scalarRecordVars: Map.empty
  , unboxedMaybeVars: Map.empty
  , unboxedSTArrays: Map.empty
  , loops: []
  , isTail: false
  , inEffectBlock: false
  , inEffectTail: false
  , allowDirect: true
  , knownDataAdts: Set.empty
  , freeVars: newFreeVars unit
  }

valueContext :: TranslationContext -> TranslationContext
valueContext ctx = ctx { loops = [], isTail = false, inEffectBlock = false, inEffectTail = false }

-- | Drop any deforested representation associated with a shadowed local key
-- | (including synthetic `.value0` uncons projections).
shadowLocalVar :: String -> TranslationContext -> TranslationContext
shadowLocalVar oldKey ctx = ctx
  { scalarRecordVars = Map.delete oldKey (Map.delete (oldKey <> ".value0") ctx.scalarRecordVars)
  , unboxedMaybeVars = Map.delete oldKey ctx.unboxedMaybeVars
  , unboxedSTArrays = Map.delete oldKey ctx.unboxedSTArrays
  }

shadowLocalVars :: Array String -> TranslationContext -> TranslationContext
shadowLocalVars = flip (foldl (flip shadowLocalVar))

-- | Bind an optimizer local key to a renamed PHP variable and shadow any outer
-- | deforested representation for that key.
bindLocalVar :: String -> String -> TranslationContext -> TranslationContext
bindLocalVar oldKey newVar ctx =
  let
    shadowed = shadowLocalVar oldKey ctx
  in
    shadowed { boundVars = Map.insert oldKey newVar shadowed.boundVars }

bindLocalVars :: Array (Tuple String String) -> TranslationContext -> TranslationContext
bindLocalVars = flip (foldl (\c (Tuple k v) -> bindLocalVar k v c))

-- | Clear all deforested local representations across a closure boundary where
-- | `closureCaptures` captures original TAST names rather than synthetic slots.
clearDeforested :: TranslationContext -> TranslationContext
clearDeforested ctx = ctx
  { scalarRecordVars = Map.empty
  , unboxedMaybeVars = Map.empty
  , unboxedSTArrays = Map.empty
  }
