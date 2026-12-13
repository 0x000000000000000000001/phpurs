-- | Printer context shared by expression rendering and declaration emission.
module Phpurs.Printer.Context (PrinterContext, emptyContext, module Exact) where

import Data.Map (Map)
import Data.Set (Set)
import Data.Set as Set
import Phpurs.PhpAst (exactSuffix) as Exact

-- | Exact bodies are private implementation functions. The public wrapper keeps
-- | currying and overapplication; only calls with the proven runtime arity use
-- | the body directly.
type PrinterContext =
  { arities :: Map String Int
  , localExacts :: Set String
  , nonExactLocals :: Set String
  , allowExternalExacts :: Boolean
  }

emptyContext :: Map String Int -> PrinterContext
emptyContext arities =
  { arities
  , localExacts: Set.empty
  , nonExactLocals: Set.empty
  , allowExternalExacts: false
  }

