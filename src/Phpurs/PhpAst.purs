-- | Defines the Abstract Syntax Tree (AST) representing PHP code.
-- | This is the intermediate representation between PureScript's optimized `NeutralExpr`
-- | and the final PHP string generation. It models PHP constructs like closures,
-- | arrays, objects, and control flow.
-- | Structural traversals live in `Phpurs.PhpAst.Traversal`; update its exhaustive
-- | matches when adding expression forms.
module Phpurs.PhpAst where

import Prelude
import Data.Maybe (Maybe)
import Data.Map (Map)
import Data.Generic.Rep (class Generic)
import Data.Show.Generic (genericShow)

-- | Represents a PHP expression or statement.
data PhpExpr
  = PhpFunction (Array String) (Array { name :: String, type_ :: String }) String (Array PhpExpr)
  | PhpCompactFunction (Array String) (Array { name :: String, type_ :: String }) String
      (Array PhpExpr)
  | PhpCompactLoop String (Array { name :: String, type_ :: String }) String (Array PhpExpr)
  | PhpNativeFunction String (Array { name :: String, type_ :: String }) String (Array PhpExpr)
  | PhpUncurriedFunction String (Array { name :: String, type_ :: String }) String (Array PhpExpr)
  | PhpPrivateFunction String (Array { name :: String, type_ :: String }) String (Array PhpExpr)
  | PhpGlobalAssign String PhpExpr
  | PhpVar String
  | PhpGlobalVar (Maybe (Array String)) String
  | PhpGlobalSlot String
  | PhpDirectCall String (Array PhpExpr)
  | PhpCall PhpExpr (Array PhpExpr)
  | PhpNamedCall String (Array PhpExpr)
  | PhpInt Int
  | PhpNumber Number
  | PhpString String
  | PhpBoolean Boolean
  | PhpNull
  | PhpArray (Array PhpExpr)
  | PhpAssocArray (Array { key :: String, value :: PhpExpr })
  | PhpPropertyAccess PhpExpr String
  | PhpRecordAccess PhpExpr String
  | PhpArrayIndex PhpExpr PhpExpr
  | PhpAssign String PhpExpr
  | PhpAssignExpr PhpExpr PhpExpr
  | PhpIf PhpExpr (Array PhpExpr) (Array PhpExpr) -- cond, then, else
  | PhpMatch PhpExpr (Array { val :: PhpExpr, body :: PhpExpr }) PhpExpr -- subject, cases, default
  | PhpThrow PhpExpr
  | PhpTernary PhpExpr PhpExpr PhpExpr
  | PhpReturn PhpExpr
  | PhpBinOp String PhpExpr PhpExpr
  | PhpUnaryOp String PhpExpr
  | PhpWhile PhpExpr (Array PhpExpr)
  | PhpTryCatch (Array PhpExpr) String (Array PhpExpr) -- try body, catch var, catch body
  | PhpContinue
  | PhpRaw String
  | PhpUnset String
  | PhpNew String (Array PhpExpr)
  | PhpClone PhpExpr
  | PhpSwitch PhpExpr (Array { matchCases :: Array PhpExpr, stmts :: Array PhpExpr })
      (Maybe (Array PhpExpr))
  | PhpGoto String
  | PhpLabel String
  | PhpInstanceOf PhpExpr String

derive instance eqPhpExpr :: Eq PhpExpr
derive instance genericPhpExpr :: Generic PhpExpr _
instance showPhpExpr :: Show PhpExpr where
  show x = genericShow x

type PhpDecl =
  { identifier :: String
  , expression :: PhpExpr
  }

-- | Reserved arity-table marker for foreign values (including raw Fn/Effect
-- | callables). Nonnegative entries keep their ordinary runtime-arity meaning.
-- | Reads of these globals must diagnose missing exports without forcing them
-- | at module load. Keep the marker in module state for cached consumers too.
foreignValueArity :: Int
foreignValueArity = -1

-- | Suffix appended to private exact-arity implementation functions.
exactSuffix :: String
exactSuffix = "__phpurs_exact"

-- | Arity-table offset for direct exact functions (`PhpUncurriedFunction` and
-- | closure-free `PhpPrivateFunction`): an entry `-(n) - directExactArityOffset`
-- | means exact arity `n` at the bare function name (no `__phpurs_exact` suffix)
-- | with excess-argument splitting at call sites.
directExactArityOffset :: Int
directExactArityOffset = 0x3e8

type PhpFile =
  { namespace :: Array String
  , rawDecls :: Array String
  , decls :: Array PhpDecl
  , imports :: Array (Array String)
  , arities :: Map String Int
  }
