-- | Shared printer helpers: return annotations, captures, statement blocks,
-- | return-to-goto rewriting, switch recognition and continue-level resolution.
module Phpurs.Printer.Support
  ( module AnalysisExports
  , extractSwitch
  , nestedBlocks
  , printCaptures
  , printIndentedStmts
  , printReturnType
  , replaceReturnWithEnd
  , resolveContinues
  ) where

import Prelude

import Data.Array (concatMap)
import Data.Array as Array
import Data.Foldable (foldl)
import Data.Maybe (Maybe(..), maybe)
import Data.String (Pattern(..), Replacement(..), joinWith, replaceAll, take)
import Data.String as String
import Phpurs.PhpAst (PhpExpr(..), nonCallableMarker)
import Phpurs.PhpAst.Analysis (flattenCalls) as AnalysisExports
import Phpurs.PhpAst.Analysis (stripRef)
import Phpurs.PhpAst.Traversal (mapBlocks)
import Phpurs.Printer.Names (safeName)

printReturnType :: String -> String
printReturnType retType =
  if retType == "mixed" || retType == "" || retType == nonCallableMarker then ""
  else if retType == "\\Closure" then ": \\Closure"
  else ": " <> retType <> "|\\Closure"

printIndentedStmts :: (PhpExpr -> String) -> Array PhpExpr -> String
printIndentedStmts render stmts =
  if Array.null stmts then ""
  else "  " <> joinWith ";\n  " (map render stmts) <> ";\n"

-- | Direct statement blocks nested under a control-flow statement in the
-- | current function scope (does not enter nested closures).
nestedBlocks :: PhpExpr -> Array (Array PhpExpr)
nestedBlocks = case _ of
  PhpIf _ t e -> [ t, e ]
  PhpWhile _ b -> [ b ]
  PhpTryCatch t _ c -> [ t, c ]
  PhpSwitch _ cases def -> map _.stmts cases <> maybe [] Array.singleton def
  _ -> []

-- | A loop can contribute a by-reference capture for the same variable that
-- | ordinary free-variable collection contributes by value. PHP rejects
-- | `use (&$x, $x)`, so keep one entry per base name and prefer the reference.
dedupeCaptures :: Array String -> Array String
dedupeCaptures = foldl step []
  where
  step acc name =
    let
      isRef = take 1 name == "&"
      base = stripRef name
    in
      case Array.findIndex (\existing -> stripRef existing == base) acc of
        Nothing -> Array.snoc acc name
        Just index ->
          if isRef then
            Array.mapWithIndex
              (\i existing -> if i == index && take 1 existing /= "&" then name else existing)
              acc
          else acc

printCaptures :: Array String -> String
printCaptures [] = ""
printCaptures captures = " use (" <> joinWith ", " (map printCapture (dedupeCaptures captures)) <>
  ")"
  where
  printCapture name = case String.stripPrefix (Pattern "&") name of
    Just base -> "&$" <> safeName base
    Nothing -> "$" <> safeName name

replaceReturn :: Array PhpExpr -> Array PhpExpr
replaceReturn = concatMap replaceExpr
  where
  replaceExpr :: PhpExpr -> Array PhpExpr
  replaceExpr (PhpReturn e) = [ PhpAssign "__res" e, PhpGoto "__end" ]
  replaceExpr other = [ mapBlocks replaceReturn other ]

replaceReturnWithEnd :: Array PhpExpr -> { stmts :: Array PhpExpr, needsEnd :: Boolean }
replaceReturnWithEnd stmts =
  let
    rewritten = case Array.unsnoc stmts of
      Just { init, last: PhpReturn e } ->
        Array.snoc (replaceReturn init) (PhpAssign "__res" e)
      _ -> replaceReturn stmts
  in
    { stmts: rewritten, needsEnd: hasGotoEnd rewritten }

hasGotoEnd :: Array PhpExpr -> Boolean
hasGotoEnd = Array.any go
  where
  go = case _ of
    PhpGoto "__end" -> true
    stmt -> Array.any hasGotoEnd (nestedBlocks stmt)

-- | Recognize one subject tested against literal alternatives. Normalize it
-- | to switch rendering at the call site so explicit and inferred switches
-- | share their formatting and continue-level handling.
extractSwitch
  :: PhpExpr
  -> Maybe
       { subject :: PhpExpr
       , cases :: Array { val :: PhpExpr, body :: Array PhpExpr }
       , defaultBody :: Array PhpExpr
       }
extractSwitch (PhpIf (PhpBinOp "===" subj litExpr) tBody [ PhpIf (PhpBoolean true) tDefault _ ])
  | isLiteral litExpr =
      Just { subject: subj, cases: [ { val: litExpr, body: tBody } ], defaultBody: tDefault }
extractSwitch (PhpIf (PhpBinOp "===" subj litExpr) tBody [ eBody@(PhpIf _ _ _) ])
  | isLiteral litExpr =
      case extractSwitch eBody of
        Just rest ->
          if subj == rest.subject then
            Just
              { subject: subj
              , cases: [ { val: litExpr, body: tBody } ] <> rest.cases
              , defaultBody: rest.defaultBody
              }
          else Nothing
        Nothing -> Nothing
extractSwitch (PhpIf (PhpBinOp "===" subj litExpr) tBody eBodyArray) | isLiteral litExpr =
  Just { subject: subj, cases: [ { val: litExpr, body: tBody } ], defaultBody: eBodyArray }
extractSwitch _ = Nothing

isLiteral :: PhpExpr -> Boolean
isLiteral (PhpString _) = true
isLiteral (PhpInt _) = true
isLiteral (PhpNumber _) = true
isLiteral _ = false

resolveContinues :: String -> String
resolveContinues str = foldl replaceLevel withoutMarkers (Array.range 1 15)
  where
  withoutMarkers = replaceAll (Pattern "/*__LVL__*/") (Replacement "") str
  replaceLevel rendered depth = replaceAll
    (Pattern ("continue " <> joinWith "" (Array.replicate depth "I") <> ";"))
    (Replacement ("continue " <> show (depth + 1) <> ";"))
    rendered
