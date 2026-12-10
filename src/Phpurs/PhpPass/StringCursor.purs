-- | General PHP-AST string-slice cursor and ASCII indexing optimization for
-- | TCO loops consuming `String` parameters via `Data.String.CodeUnits`:
-- |   1. `uncons`/`drop`/`countPrefix`/`length` cursor lowering: on ASCII inputs
-- |      (verified once via `phpurs_cu_is_ascii_prefix`), advances an integer
-- |      offset `$__sc_off_*` over the original string (`O(N^2) -> O(N)`),
-- |      falling back cleanly to the untouched UTF-16-exact loop on non-ASCII.
-- |   2. `AsciiIndex` fallback sub-pass: hoists ASCII checks before `tco_loop_*`
-- |      (or uses the 1-slot ASCII cache) for `charAt`/`slice`/`take`/`drop`/`length`.
-- |
-- | Safety invariant: skips `Data.String.CodeUnits` itself to avoid rewriting
-- | the runtime helper definitions in terms of themselves.
module Phpurs.PhpPass.StringCursor (optimize) where

import Prelude

import Data.Array as A
import Data.Foldable (any, foldl)
import Data.Map (Map)
import Data.Map as Map
import Data.Maybe (Maybe(..), isJust)
import Data.Set (Set)
import Data.Set as Set
import Data.String as String
import Data.String.Pattern (Pattern(..))
import Phpurs.PhpAst (PhpDecl, PhpExpr(..), PhpFile, exactSuffix)
import Phpurs.PhpAst.Analysis (allMentionedVars, hasTryCatch)
import Phpurs.PhpAst.Names (safeFuncName, safeName)
import Phpurs.PhpPass.StringCursor.Analyze
  ( CursorAnalysis
  , UnconsLoopShape
  , allocFreshOrDefault
  , analyzeCursorBody
  , asciiCacheSlot
  , cuIsAsciiPrefixHelper
  , endsWithReturn
  , hasClosureMentioning
  , hasLabel
  , matchUnconsLoop
  , mentionsVarInStmts
  )
import Phpurs.PhpPass.StringCursor.AsciiIndex (tryHoistAsciiIndex)
import Phpurs.PhpPass.StringCursor.Rewrite (rewriteCursorStmts, suffixLabels)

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
        | isJust (String.stripPrefix (Pattern "tco_loop_") label)
        , not (any (hasLabel label) tail)
        , not (hasTryCatch tail)
        , endsWithReturn tail ->
            let
              usedVars = Set.union (Set.fromFoldable paramNames) (allMentionedVars body)
            in
              case
                tryCursorOnParams modKeyPrefix localUnaryFns usedVars label paramNames body tail
                of
                Just rewritten -> rewritten
                Nothing -> tryHoistAsciiIndex paramNames body
      _ ->
        if hasTryCatch body then body
        else tryHoistAsciiIndex paramNames body

tryCursorOnParams
  :: String
  -> Map String String
  -> Set String
  -> String
  -> Array String
  -> Array PhpExpr
  -> Array PhpExpr
  -> Maybe (Array PhpExpr)
tryCursorOnParams modKeyPrefix localUnaryFns usedVars label paramNames origBody tail =
  case A.uncons paramNames of
    Nothing -> Nothing
    Just { head: p, tail: restParams } ->
      case tryCursorParam modKeyPrefix localUnaryFns usedVars label p origBody tail of
        Just rewritten -> Just rewritten
        Nothing ->
          tryCursorOnParams modKeyPrefix localUnaryFns usedVars label restParams origBody tail

tryCursorParam
  :: String
  -> Map String String
  -> Set String
  -> String
  -> String
  -> Array PhpExpr
  -> Array PhpExpr
  -> Maybe (Array PhpExpr)
tryCursorParam modKeyPrefix localUnaryFns usedVars label p origBody tail = do
  shape <- matchUnconsLoop p tail
  -- `p` and `sVar` must not be read in `nothingStmts` or `afterIf`, nor captured by closures,
  -- nor read in `bodyStmts` (except as the LHS of valid TCO assignments to `p`).
  if
    mentionsVarInStmts shape.sVar shape.nothingStmts
      || mentionsVarInStmts shape.sVar shape.bodyStmts
      || mentionsVarInStmts shape.sVar shape.afterIf
      || mentionsVarInStmts p shape.nothingStmts
      || mentionsVarInStmts p shape.afterIf
      || mentionsVarInStmts shape.tVar shape.nothingStmts
      || mentionsVarInStmts shape.tVar shape.afterIf
      || hasClosureMentioning (Set.fromFoldable [ p, shape.sVar, shape.tVar ]) shape.bodyStmts then
    Nothing
  else
    let
      -- Collect temporary variables holding `tVar` or `phpurs_cu_drop(tVar, n)` that are
      -- ONLY used as the RHS of `$p = $tmp` right before a TCO jump.
      stagingInfo = analyzeCursorBody p shape.tVar shape.bodyStmts
    in
      if not stagingInfo.valid || not stagingInfo.hasTailJump then Nothing
      else Just
        (buildFastPath modKeyPrefix localUnaryFns usedVars label p shape stagingInfo <> origBody)

buildFastPath
  :: String
  -> Map String String
  -> Set String
  -> String
  -> String
  -> UnconsLoopShape
  -> CursorAnalysis
  -> Array PhpExpr
buildFastPath modKeyPrefix localUnaryFns usedVars label p shape stagingInfo =
  let
    offVar = allocFreshOrDefault usedVars ("__sc_off_" <> p)
    used1 = Set.insert offVar usedVars
    lenVar = allocFreshOrDefault used1 ("__sc_len_" <> p)
    used2 = Set.insert lenVar used1
    ctx =
      { modKeyPrefix
      , localUnaryFns
      , param: p
      , offVar
      , lenVar
      , tVar: shape.tVar
      , dropStages: stagingInfo.dropStages
      , copyStages: stagingInfo.copyStages
      , usedVars: used2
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
          (PhpBinOp "===" (PhpVar p) (PhpBinOp "??" (PhpGlobalSlot asciiCacheSlot) PhpNull))
          (PhpNamedCall cuIsAsciiPrefixHelper [ PhpVar p, PhpVar lenVar ])
      )
  in
    [ PhpAssign lenVar (PhpNamedCall "\\strlen" [ PhpVar p ])
    , PhpIf asciiGuard ([ PhpAssign offVar (PhpInt 0) ] <> suffixedAscii) []
    ]
