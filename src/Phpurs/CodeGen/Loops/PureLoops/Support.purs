-- | Shared loop classification and target types for pure `tailRec`/`tailRecM`
-- | loop lowering.
module Phpurs.CodeGen.Loops.PureLoops.Support
  ( LoopState(..)
  , PureRecCall
  , PureRecKind(..)
  , PureStepTarget
  ) where

import Data.Map (Map)
import Phpurs.CodeGen.Loops.ScalarRecord (ScalarField)
import PureScript.Backend.Optimizer.Codegen.Tco (TcoExpr)

data PureRecKind
  = RecPure
  | RecEither
  | RecMaybe

type PureRecCall =
  { kind :: PureRecKind
  , stepFn :: TcoExpr
  , initArg :: TcoExpr
  , extraArgs :: Array TcoExpr
  }

data LoopState
  = BoxedParam String
  | ScalarRecord (Array ScalarField) (Map String String)

type PureStepTarget =
  { kind :: PureRecKind
  , loopState :: LoopState
  , loopLabel :: String
  , resVar :: String
  , doneLabel :: String
  }
