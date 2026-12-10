-- | Pure PHP token types, token-stream navigation, and `use`-alias resolution.
module Phpurs.Foreign.PhpScanTokens
  ( Span
  , Tok
  , TokKind(..)
  , findMatching
  , findNextBraceOrSemi
  , findSym
  , hasLegacyExports
  , hasTopLevelReturn
  , isRootDepth
  , parseUseStmt
  , resolvePhpType
  , splitByComma
  , toArrayRev
  ) where

import Prelude

import Data.Array as Array
import Data.List (List(..))
import Data.Map (Map)
import Data.Map as Map
import Data.Maybe (Maybe(..), fromMaybe)
import Data.String as String
import Data.String.CodeUnits as CU
import Data.String.Pattern (Pattern(..))
import Data.Tuple (Tuple(..))

-- | Coarse lexical token classes produced by `Phpurs.Foreign.PhpScan`.
data TokKind
  = TokIdent String
  | TokVar String
  | TokAttr String
  | TokSym String
  | TokOther

derive instance eqTokKind :: Eq TokKind

type Tok = { kind :: TokKind, start :: Int, end :: Int }

type Span = { start :: Int, end :: Int }

-- | Materialize a reversed accumulator list into forward array order.
toArrayRev :: forall a. List a -> Array a
toArrayRev = Array.reverse <<< Array.fromFoldable

-- | True when the stream references legacy `$exports[...]` assignments.
hasLegacyExports :: Array Tok -> Boolean
hasLegacyExports toks = go 0
  where
  n = Array.length toks
  go i
    | i + 1 >= n = false
    | otherwise = case Array.index toks i, Array.index toks (i + 1) of
        Just { kind: TokVar "$exports" }, Just { kind: TokSym "[" } -> true
        _, _ -> go (i + 1)

-- | True when a `return` statement appears at file or bracketed-namespace root,
-- | indicating a legacy PHP fragment rather than an idiomatic declaration file.
hasTopLevelReturn :: Array Tok -> Boolean
hasTopLevelReturn toks = go 0 0 false
  where
  n = Array.length toks
  go i depth inBracketNs
    | i >= n = false
    | otherwise = case Array.index toks i of
        Nothing -> false
        Just tok -> case tok.kind of
          TokIdent kw | String.toLower kw == "namespace" && depth == 0 ->
            case findNextBraceOrSemi toks (i + 1) of
              Just (Tuple "{" idx) -> go (idx + 1) 1 true
              _ -> go (i + 1) depth inBracketNs
          TokSym "{" -> go (i + 1) (depth + 1) inBracketNs
          TokSym "}" ->
            let
              d' = max 0 (depth - 1)
            in
              go (i + 1) d' (if d' == 0 then false else inBracketNs)
          TokIdent kw | String.toLower kw == "return" && isRootDepth depth inBracketNs -> true
          _ -> go (i + 1) depth inBracketNs

-- | True when `depth` represents top-level declaration scope (either global
-- | depth 0 or directly inside a bracketed `namespace Foo { ... }` block).
isRootDepth :: Int -> Boolean -> Boolean
isRootDepth depth inBracketNs = depth == 0 || (inBracketNs && depth == 1)

-- | Locate the next `{` or `;` symbol starting at `i` (used for `namespace`
-- | headers to distinguish semicolon vs bracketed forms).
findNextBraceOrSemi :: Array Tok -> Int -> Maybe (Tuple String Int)
findNextBraceOrSemi toks i = case Array.index toks i of
  Nothing -> Nothing
  Just { kind: TokSym "{" } -> Just (Tuple "{" i)
  Just { kind: TokSym ";" } -> Just (Tuple ";" i)
  _ -> findNextBraceOrSemi toks (i + 1)

-- | Locate the next exact symbol token `target` starting at `i`.
findSym :: Array Tok -> Int -> String -> Maybe Int
findSym toks i target = case Array.index toks i of
  Nothing -> Nothing
  Just { kind: TokSym s } | s == target -> Just i
  _ -> findSym toks (i + 1) target

-- | Scan forward from `i` at nesting `depth` for the `close` symbol balancing
-- | `open` (e.g. `"{"`/`"}"` or `"("`/`")"`).
findMatching :: String -> String -> Array Tok -> Int -> Int -> Maybe Int
findMatching open close toks i depth = case Array.index toks i of
  Nothing -> Nothing
  Just { kind: TokSym s }
    | s == open -> findMatching open close toks (i + 1) (depth + 1)
    | s == close ->
        if depth <= 1 then Just i else findMatching open close toks (i + 1) (depth - 1)
  _ -> findMatching open close toks (i + 1) depth

-- | Split a token slice on top-level commas while respecting `(...)` and `[...]` nesting.
splitByComma :: Array Tok -> Array (Array Tok)
splitByComma toks = toArrayRev (go 0 0 Nil Nil)
  where
  n = Array.length toks
  go i depth cur acc
    | i >= n = case cur of
        Nil -> acc
        _ -> Cons (toArrayRev cur) acc
    | otherwise = case Array.index toks i of
        Nothing -> acc
        Just t -> case t.kind of
          TokSym "(" -> go (i + 1) (depth + 1) (Cons t cur) acc
          TokSym "[" -> go (i + 1) (depth + 1) (Cons t cur) acc
          TokSym ")" -> go (i + 1) (max 0 (depth - 1)) (Cons t cur) acc
          TokSym "]" -> go (i + 1) (max 0 (depth - 1)) (Cons t cur) acc
          TokSym "," | depth == 0 -> go (i + 1) 0 Nil (Cons (toArrayRev cur) acc)
          _ -> go (i + 1) depth (Cons t cur) acc

-- | Parse a PHP class/namespace `use` statement starting after the `use` keyword,
-- | returning the index after `;` and any collected short-name -> FQN aliases.
parseUseStmt :: Array Tok -> Int -> Tuple Int (Map String String)
parseUseStmt toks start = case Array.index toks start of
  Just { kind: TokIdent kw } | String.toLower kw == "function" || String.toLower kw == "const" ->
    Tuple (fromMaybe start (findSym toks (start + 1) ";") + 1) Map.empty
  _ -> case findSym toks start ";" of
    Nothing -> Tuple start Map.empty
    Just semi -> Tuple (semi + 1) (collectUseAliases (Array.slice start semi toks))

collectUseAliases :: Array Tok -> Map String String
collectUseAliases toks =
  case Array.findIndex (\t -> t.kind == TokSym "{") toks of
    Just open ->
      let
        prefix = joinPath (Array.slice 0 open toks)
        close = fromMaybe (Array.length toks) (Array.findIndex (\t -> t.kind == TokSym "}") toks)
        items = splitByComma (Array.slice (open + 1) close toks)
      in
        Map.fromFoldable (Array.mapMaybe (aliasEntry prefix) items)
    Nothing ->
      let
        items = splitByComma toks
      in
        Map.fromFoldable (Array.mapMaybe (aliasEntry "") items)
  where
  aliasEntry prefix item = case splitOnAs item of
    Tuple pathToks mbAlias ->
      let
        path = normalizePath (prefix <> joinPath pathToks)
        short = fromMaybe (lastSegment path) mbAlias
      in
        if path == "" || short == "" then Nothing else Just (Tuple short path)

  splitOnAs ts = case Array.findIndex isAs ts of
    Just idx ->
      let
        mbAlias = case Array.index ts (idx + 1) of
          Just { kind: TokIdent a } -> Just a
          _ -> Nothing
      in
        Tuple (Array.slice 0 idx ts) mbAlias
    Nothing -> Tuple ts Nothing

  isAs { kind: TokIdent kw } = String.toLower kw == "as"
  isAs _ = false

  joinPath ts = String.joinWith "" (Array.mapMaybe pathPart ts)
  pathPart { kind: TokIdent s } = Just s
  pathPart { kind: TokSym "\\" } = Just "\\"
  pathPart _ = Nothing

normalizePath :: String -> String
normalizePath s =
  let
    t = String.trim s
  in
    if CU.take 1 t == "\\" then CU.drop 1 t else t

lastSegment :: String -> String
lastSegment path =
  let
    parts = String.split (Pattern "\\") path
  in
    fromMaybe path (Array.last parts)

-- | Resolve a PHP parameter typehint against the file's `use` aliases.
resolvePhpType :: Map String String -> String -> String
resolvePhpType aliases raw =
  let
    t = String.trim raw
    stripped = if CU.take 1 t == "?" then String.trim (CU.drop 1 t) else t
  in
    if CU.take 1 stripped == "\\" then CU.drop 1 stripped
    else case Array.uncons (String.split (Pattern "\\") stripped) of
      Nothing -> ""
      Just { head: first, tail: rest } -> case Map.lookup first aliases of
        Just target ->
          if Array.null rest then target else target <> "\\" <> String.joinWith "\\" rest
        Nothing -> stripped
