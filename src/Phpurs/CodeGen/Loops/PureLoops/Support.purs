-- | Shared types and record-literal helpers for pure `tailRec`/`tailRecM`
-- | loop lowering.
module Phpurs.CodeGen.Loops.PureLoops.Support
  ( LoopState(..)
  , PureRecCall
  , PureRecKind(..)
  , PureStepTarget
  , ScalarField
  , matchRecordProps
  , propsMatchKeys
  ) where

import Prelude

import Data.Array as Array
import Data.Foldable (all)
import Data.Map (Map)
import Data.Map as Map
import Data.Maybe (Maybe(..))
import Data.Set as Set
import Phpurs.CodeGen.Loops.Common (peelTco)
import PureScript.Backend.Optimizer.Codegen.Tco (TcoExpr)
import PureScript.Backend.Optimizer.CoreFn (Literal(..), Prop(..))
import PureScript.Backend.Optimizer.Syntax (BackendSyntax(..))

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

type ScalarField =
  { key :: String
  , var :: String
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

matchRecordProps :: TcoExpr -> Maybe (Array (Prop TcoExpr))
matchRecordProps expr = case peelTco expr of
  Lit (LitRecord props) -> Just props
  _ -> Nothing

propsMatchKeys :: Array (Prop TcoExpr) -> Map String String -> Boolean
propsMatchKeys props fieldMap =
  Array.length props == Map.size fieldMap
    && all (\(Prop k _) -> Map.member k fieldMap) props
    && Set.size (Set.fromFoldable (map (\(Prop k _) -> k) props)) == Array.length props
