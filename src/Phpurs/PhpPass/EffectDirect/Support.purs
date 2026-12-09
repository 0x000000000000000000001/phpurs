-- | Shared types, call matchers, size metrics, and safety predicates for
-- | `Phpurs.PhpPass.EffectDirect`.
module Phpurs.PhpPass.EffectDirect.Support
  ( EffectTarget
  , InlineCandidate
  , astNodeCount
  , effSuffix
  , execHelperName
  , hasForbiddenInlineForm
  , hasLoopLabel
  , isEffectExecCall
  , isPureDiscardable
  , matchEffectTargetCall
  , mentionsDeclInStmts
  , mentionsEffNameInStmts
  , splitSingleReturn
  , stmtsNodeCount
  , stripRef
  ) where

import Prelude

import Data.Array as A
import Data.Foldable (any, foldl)
import Data.Map (Map)
import Data.Map as Map
import Data.Maybe (Maybe(..))
import Data.String as String
import Data.String.Pattern (Pattern(..))
import Data.Tuple (Tuple(..))
import Phpurs.PhpAst (PhpExpr(..))
import Phpurs.PhpAst.Traversal (children)
import Phpurs.Printer.Support (flattenCalls)

effSuffix :: String
effSuffix = "__phpurs_eff"

execHelperName :: String
execHelperName = "\\phpurs_execute_effect"

type EffectTarget =
  { declId :: String
  , localName :: String
  , funcName :: String
  , effFuncName :: String
  , effPhpName :: String
  , args :: Array { name :: String, type_ :: String }
  , body :: Array PhpExpr
  , isPrivate :: Boolean
  }

type InlineCandidate =
  { params :: Array String
  , prefixStmts :: Array PhpExpr
  , returnExpr :: PhpExpr
  }

stripRef :: String -> String
stripRef s = case String.stripPrefix (Pattern "&") s of
  Just rest -> rest
  Nothing -> s

isEffectExecCall :: PhpExpr -> Maybe PhpExpr
isEffectExecCall = case _ of
  PhpNamedCall name [ inner ] | name == execHelperName -> Just inner
  _ -> Nothing

matchEffectTargetCall
  :: Array String
  -> Map String String
  -> Map String EffectTarget
  -> PhpExpr
  -> Maybe { target :: EffectTarget, callArgs :: Array PhpExpr }
matchEffectTargetCall ns localToId targets expr =
  let
    Tuple fn args = flattenCalls expr
  in
    case fn of
      PhpGlobalVar (Just callNs) localName | callNs == ns ->
        lookupTarget localName args
      PhpGlobalVar Nothing localName ->
        lookupTarget localName args
      _ -> Nothing
  where
  lookupTarget localName args = case Map.lookup localName localToId of
    Nothing -> Nothing
    Just targetId -> case Map.lookup targetId targets of
      Just target | A.length args == A.length target.args -> Just { target, callArgs: args }
      _ -> Nothing

astNodeCount :: PhpExpr -> Int
astNodeCount expr = 1 + foldl (\acc child -> acc + astNodeCount child) 0 (children expr)

stmtsNodeCount :: Array PhpExpr -> Int
stmtsNodeCount = foldl (\acc s -> acc + astNodeCount s) 0

hasForbiddenInlineForm :: Array PhpExpr -> Boolean
hasForbiddenInlineForm = any exprHasForbiddenInlineForm

exprHasForbiddenInlineForm :: PhpExpr -> Boolean
exprHasForbiddenInlineForm = case _ of
  PhpFunction _ _ _ _ -> true
  PhpCompactFunction _ _ _ _ -> true
  PhpTryCatch _ _ _ -> true
  PhpWhile _ _ -> true
  PhpContinue -> true
  PhpSwitch _ _ _ -> true
  PhpRaw s -> String.contains (Pattern "$") s
  other -> any exprHasForbiddenInlineForm (children other)

hasLoopLabel :: Array PhpExpr -> Boolean
hasLoopLabel = any exprHasLoopLabel

exprHasLoopLabel :: PhpExpr -> Boolean
exprHasLoopLabel = case _ of
  PhpLabel l ->
    String.contains (Pattern "tco_loop_") l || String.contains (Pattern "tco_eff_loop_") l
  PhpFunction _ _ _ _ -> false
  PhpCompactFunction _ _ _ _ -> false
  other -> any exprHasLoopLabel (children other)

splitSingleReturn :: Array PhpExpr -> Maybe { prefix :: Array PhpExpr, ret :: PhpExpr }
splitSingleReturn stmts = case A.unsnoc stmts of
  Just { init, last: PhpReturn ret }
    | not (any exprContainsReturn init) -> Just { prefix: init, ret }
  _ -> Nothing

exprContainsReturn :: PhpExpr -> Boolean
exprContainsReturn = case _ of
  PhpReturn _ -> true
  PhpFunction _ _ _ _ -> false
  PhpCompactFunction _ _ _ _ -> false
  other -> any exprContainsReturn (children other)

isPureDiscardable :: PhpExpr -> Boolean
isPureDiscardable = case _ of
  PhpVar _ -> true
  PhpInt _ -> true
  PhpNumber _ -> true
  PhpString _ -> true
  PhpBoolean _ -> true
  PhpNull -> true
  PhpGlobalVar _ _ -> true
  PhpGlobalSlot _ -> true
  _ -> false

mentionsDeclInStmts :: Array String -> String -> Array PhpExpr -> Boolean
mentionsDeclInStmts ns localName = any (exprMentionsDecl ns localName)

exprMentionsDecl :: Array String -> String -> PhpExpr -> Boolean
exprMentionsDecl ns localName = case _ of
  PhpGlobalVar (Just callNs) n | callNs == ns && n == localName -> true
  PhpGlobalVar Nothing n | n == localName -> true
  PhpFunction _ _ _ body -> any (exprMentionsDecl ns localName) body
  PhpCompactFunction _ _ _ body -> any (exprMentionsDecl ns localName) body
  other -> any (exprMentionsDecl ns localName) (children other)

mentionsEffNameInStmts :: String -> Array PhpExpr -> Boolean
mentionsEffNameInStmts effPhpName = any (exprMentionsEffName effPhpName)

exprMentionsEffName :: String -> PhpExpr -> Boolean
exprMentionsEffName effPhpName = case _ of
  PhpNamedCall name args ->
    name == effPhpName || any (exprMentionsEffName effPhpName) args
  PhpFunction _ _ _ body -> any (exprMentionsEffName effPhpName) body
  PhpCompactFunction _ _ _ body -> any (exprMentionsEffName effPhpName) body
  other -> any (exprMentionsEffName effPhpName) (children other)
