-- | General PHP-AST string-slice cursor optimization for TCO loops consuming
-- | a `String` parameter exclusively via `Data.String.CodeUnits.{uncons, drop,
-- | countPrefix, length}`.
-- |
-- | On ASCII inputs (verified once at function entry via
-- | `phpurs_cu_is_ascii_prefix`), byte offsets equal UTF-16 code-unit offsets,
-- | allowing the loop to advance an integer cursor `$__sc_off` over the
-- | original string instead of copying suffixes via `substr` and re-scanning
-- | ASCII prefixes on every iteration (`O(N^2) -> O(N)`). Non-ASCII inputs fall
-- | through cleanly to the untouched UTF-16-exact loop.
module Phpurs.PhpPass.StringCursor (optimize) where

import Prelude

import Data.Array as A
import Data.Foldable (any, foldl)
import Data.Map (Map)
import Data.Map as Map
import Data.Maybe (Maybe(..))
import Data.Set as Set
import Data.String as String
import Phpurs.PhpAst (PhpDecl, PhpExpr(..), PhpFile)
import Phpurs.PhpPass.StringCursor.Analyze
  ( CursorAnalysis
  , UnconsLoopShape
  , analyzeCursorBody
  , endsWithReturn
  , hasClosureMentioning
  , hasLabel
  , hasTryCatch
  , matchUnconsLoop
  , mentionsVar
  )
import Phpurs.PhpPass.StringCursor.AsciiIndex (tryHoistAsciiIndex)
import Phpurs.PhpPass.StringCursor.Rewrite (rewriteCursorStmts, suffixLabels)
import Phpurs.Printer.Context (exactSuffix)
import Phpurs.Printer.Names (safeFuncName, safeName)

optimize :: PhpFile -> PhpFile
optimize file
  | file.namespace == [ "Data", "String", "CodeUnits" ] = file
  | otherwise =
      let
        nsPrefix =
          if A.null file.namespace then "\\"
          else "\\" <> String.joinWith "\\" file.namespace <> "\\"
        modKeyPrefix =
          if A.null file.namespace then ""
          else String.joinWith "_" file.namespace <> "_"
        -- Map global key (e.g. `Mod_isIdentChar`) -> direct exact PHP function name
        -- when proven to be a 1-arg `PhpNativeFunction` in the current module.
        localUnaryFns = foldl
          ( \acc d -> case d.expression of
              PhpNativeFunction name args _ _
                | A.length args == 1
                , Map.lookup (safeName d.identifier) file.arities == Just 1 ->
                    Map.insert d.identifier (nsPrefix <> safeFuncName name <> exactSuffix) acc
              _ -> acc
          )
          Map.empty
          file.decls
      in
        file { decls = map (optimizeDecl modKeyPrefix localUnaryFns) file.decls }

optimizeDecl :: String -> Map String String -> PhpDecl -> PhpDecl
optimizeDecl modKeyPrefix localUnaryFns decl = case decl.expression of
  PhpNativeFunction name args ret body ->
    decl
      { expression = PhpNativeFunction name args ret
          (optimizeBody modKeyPrefix localUnaryFns args body)
      }
  PhpPrivateFunction name args ret body ->
    decl
      { expression = PhpPrivateFunction name args ret
          (optimizeBody modKeyPrefix localUnaryFns args body)
      }
  PhpUncurriedFunction name args ret body ->
    decl
      { expression = PhpUncurriedFunction name args ret
          (optimizeBody modKeyPrefix localUnaryFns args body)
      }
  _ -> decl

optimizeBody
  :: String
  -> Map String String
  -> Array { name :: String, type_ :: String }
  -> Array PhpExpr
  -> Array PhpExpr
optimizeBody modKeyPrefix localUnaryFns args body =
  let
    paramNames = A.mapMaybe (\a -> if a.type_ == "&" then Nothing else Just a.name) args
  in
    case A.uncons body of
      Just { head: PhpLabel label, tail }
        | String.take 9 label == "tco_loop_"
        , not (any (hasLabel label) tail)
        , not (any hasTryCatch tail)
        , endsWithReturn tail ->
            case tryCursorOnParams modKeyPrefix localUnaryFns label paramNames body tail of
              Just rewritten -> rewritten
              Nothing -> tryHoistAsciiIndex paramNames body
      _ ->
        if any hasTryCatch body then body
        else tryHoistAsciiIndex paramNames body

tryCursorOnParams
  :: String
  -> Map String String
  -> String
  -> Array String
  -> Array PhpExpr
  -> Array PhpExpr
  -> Maybe (Array PhpExpr)
tryCursorOnParams modKeyPrefix localUnaryFns label paramNames origBody tail =
  case A.uncons paramNames of
    Nothing -> Nothing
    Just { head: p, tail: restParams } ->
      case tryCursorParam modKeyPrefix localUnaryFns label p origBody tail of
        Just rewritten -> Just rewritten
        Nothing -> tryCursorOnParams modKeyPrefix localUnaryFns label restParams origBody tail

tryCursorParam
  :: String
  -> Map String String
  -> String
  -> String
  -> Array PhpExpr
  -> Array PhpExpr
  -> Maybe (Array PhpExpr)
tryCursorParam modKeyPrefix localUnaryFns label p origBody tail = do
  shape <- matchUnconsLoop p tail
  -- `p` and `sVar` must not be read in `nothingStmts` or `afterIf`, nor captured by closures,
  -- nor read in `bodyStmts` (except as the LHS of valid TCO assignments to `p`).
  if
    mentionsVar shape.sVar shape.nothingStmts
      || mentionsVar shape.sVar shape.bodyStmts
      || mentionsVar shape.sVar shape.afterIf
      || mentionsVar p shape.nothingStmts
      || mentionsVar p shape.afterIf
      || mentionsVar shape.tVar shape.nothingStmts
      || mentionsVar shape.tVar shape.afterIf
      || hasClosureMentioning (Set.fromFoldable [ p, shape.sVar, shape.tVar ]) shape.bodyStmts then
    Nothing
  else
    let
      -- Collect temporary variables holding `tVar` or `phpurs_cu_drop(tVar, n)` that are
      -- ONLY used as the RHS of `$p = $tmp` right before a TCO jump.
      stagingInfo = analyzeCursorBody p shape.tVar shape.bodyStmts
    in
      if not stagingInfo.valid || not stagingInfo.hasTailJump then Nothing
      else Just (buildFastPath modKeyPrefix localUnaryFns label p shape stagingInfo <> origBody)

buildFastPath
  :: String
  -> Map String String
  -> String
  -> String
  -> UnconsLoopShape
  -> CursorAnalysis
  -> Array PhpExpr
buildFastPath modKeyPrefix localUnaryFns label p shape stagingInfo =
  let
    offVar = "__sc_off_" <> p
    lenVar = "__sc_len_" <> p
    ctx =
      { modKeyPrefix
      , localUnaryFns
      , param: p
      , offVar
      , lenVar
      , tVar: shape.tVar
      , dropStages: stagingInfo.dropStages
      , copyStages: stagingInfo.copyStages
      }
    rewrittenBody = rewriteCursorStmts ctx shape.bodyStmts
    asciiLoopBody =
      [ PhpLabel label
      , PhpAssign shape.resVar PhpNull
      , PhpIf (PhpBinOp ">=" (PhpVar offVar) (PhpVar lenVar))
          shape.nothingStmts
          ([ PhpAssign shape.hVar (PhpArrayIndex (PhpVar p) (PhpVar offVar)) ] <> rewrittenBody)
      ] <> shape.afterIf
    suffixedAscii = suffixLabels "_sc_ascii" asciiLoopBody
    asciiGuard = PhpBinOp "||"
      (PhpBinOp "===" (PhpVar lenVar) (PhpInt 0))
      ( PhpBinOp "||"
          (PhpBinOp "===" (PhpVar p) (PhpBinOp "??" (PhpGlobalSlot "__phpurs_ascii_s") PhpNull))
          ( PhpNamedCall "\\Data\\String\\CodeUnits\\phpurs_cu_is_ascii_prefix"
              [ PhpVar p, PhpVar lenVar ]
          )
      )
  in
    [ PhpAssign lenVar (PhpNamedCall "\\strlen" [ PhpVar p ])
    , PhpIf asciiGuard ([ PhpAssign offVar (PhpInt 0) ] <> suffixedAscii) []
    ]
