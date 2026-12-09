-- | Lightweight pure-PureScript scanner for PHP FFI source files.
-- | Distinguishes legacy `$exports` fragments from idiomatic PHP files with
-- | top-level `function` / `const` declarations, extracts PHP 8 attributes,
-- | `use` aliases, parameter types, and strips `<?php` / `declare` / `namespace`.
module Phpurs.GenNativeForeign.PhpScan
  ( ParsedPhpFfi
  , PhpConstDecl
  , PhpFuncDecl
  , PhpParamDecl
  , isIdiomaticPhp
  , parseIdiomaticPhp
  , tryParseIdiomaticPhp
  , resolvePhpType
  ) where

import Prelude

import Data.Array as Array
import Data.Char (toCharCode)
import Data.List (List(..))
import Data.List as List
import Data.Map (Map)
import Data.Map as Map
import Data.Maybe (Maybe(..), fromMaybe, isJust)
import Data.String as String
import Data.String.CodeUnits as CU
import Data.String.Pattern (Pattern(..))
import Data.Tuple (Tuple(..))
import Phpurs.Budget as Budget

type PhpParamDecl =
  { name :: String
  , rawType :: String
  , hasDefault :: Boolean
  , isVariadic :: Boolean
  }

type PhpFuncDecl =
  { phpName :: String
  , exportName :: String
  , params :: Array PhpParamDecl
  , returnType :: String
  }

type PhpConstDecl =
  { phpName :: String
  , exportName :: String
  }

type ParsedPhpFfi =
  { body :: String
  , useAliases :: Map String String
  , functions :: Array PhpFuncDecl
  , consts :: Array PhpConstDecl
  }

data TokKind
  = TokIdent String
  | TokVar String
  | TokAttr String
  | TokSym String
  | TokOther

derive instance eqTokKind :: Eq TokKind

type Tok = { kind :: TokKind, start :: Int, end :: Int }

type Span = { start :: Int, end :: Int }

foreign import rawLen :: String -> Int
foreign import rawCodeAt :: String -> Int -> Int
foreign import rawSlice :: String -> Int -> Int -> String

isIdentStart :: Int -> Boolean
isIdentStart c = c == toCharCode '_' || (c >= toCharCode 'A' && c <= toCharCode 'Z')
  || (c >= toCharCode 'a' && c <= toCharCode 'z')
  || c >= Budget.asciiLimit

isIdentChar :: Int -> Boolean
isIdentChar c = isIdentStart c || (c >= toCharCode '0' && c <= toCharCode '9')

toArrayRev :: forall a. List a -> Array a
toArrayRev = Array.reverse <<< Array.fromFoldable

isSpace :: Int -> Boolean
isSpace c = c == toCharCode ' ' || c == toCharCode '\t' || c == toCharCode '\n' || c == toCharCode
  '\r'

isSymChar :: Int -> Boolean
isSymChar c = Array.elem c symCodes
  where
  symCodes = map toCharCode
    [ '(', ')', '{', '}', '[', ']', ';', ',', '=', ':', '?', '|', '&', '\\' ]

tokenize :: String -> Array Tok
tokenize src = toArrayRev (go 0 Nil)
  where
  len = rawLen src

  go i acc
    | i >= len = acc
    | otherwise =
        let
          c = rawCodeAt src i
        in
          if isSpace c then go (i + 1) acc
          else if c == toCharCode '/' && rawCodeAt src (i + 1) == toCharCode '/' then
            go (skipLine src len (i + 2)) acc
          else if c == toCharCode '/' && rawCodeAt src (i + 1) == toCharCode '*' then
            go (skipBlock src len (i + 2)) acc
          else if c == toCharCode '#' && rawCodeAt src (i + 1) == toCharCode '[' then
            let
              end = skipAttr src len (i + 2) 1
            in
              go end
                (Cons { kind: TokAttr (rawSlice src (i + 2) (end - 1)), start: i, end } acc)
          else if c == toCharCode '#' then go (skipLine src len (i + 1)) acc
          else if c == toCharCode '\'' || c == toCharCode '"' then
            let
              end = skipQuoted src len c (i + 1)
            in
              go end (Cons { kind: TokOther, start: i, end } acc)
          else if
            c == toCharCode '<' && rawCodeAt src (i + 1) == toCharCode '<'
              && rawCodeAt src (i + 2) == toCharCode '<' then
            let
              end = skipHeredoc src len (i + 3)
            in
              go end (Cons { kind: TokOther, start: i, end } acc)
          else if c == toCharCode '<' && rawCodeAt src (i + 1) == toCharCode '?' then
            go (skipOpenTag src (i + 2)) acc
          else if c == toCharCode '?' && rawCodeAt src (i + 1) == toCharCode '>' then
            go (i + 2) acc
          else if
            c == toCharCode '.' && rawCodeAt src (i + 1) == toCharCode '.'
              && rawCodeAt src (i + 2) == toCharCode '.' then
            go (i + 3) (Cons { kind: TokSym "...", start: i, end: i + 3 } acc)
          else if c == toCharCode '$' && isIdentStart (rawCodeAt src (i + 1)) then
            let
              end = scanIdent src len (i + 2)
            in
              go end (Cons { kind: TokVar (rawSlice src i end), start: i, end } acc)
          else if isIdentStart c then
            let
              end = scanIdent src len (i + 1)
            in
              go end (Cons { kind: TokIdent (rawSlice src i end), start: i, end } acc)
          else if isSymChar c then
            go (i + 1) (Cons { kind: TokSym (rawSlice src i (i + 1)), start: i, end: i + 1 } acc)
          else go (i + 1) (Cons { kind: TokOther, start: i, end: i + 1 } acc)

scanIdent :: String -> Int -> Int -> Int
scanIdent src len i
  | i < len && isIdentChar (rawCodeAt src i) = scanIdent src len (i + 1)
  | otherwise = i

skipOpenTag :: String -> Int -> Int
skipOpenTag src i =
  if
    rawCodeAt src i == toCharCode 'p' && rawCodeAt src (i + 1) == toCharCode 'h'
      && rawCodeAt src (i + 2) == toCharCode 'p' then i + 3
  else i

skipLine :: String -> Int -> Int -> Int
skipLine src len i
  | i >= len = i
  | rawCodeAt src i == toCharCode '\n' = i + 1
  | otherwise = skipLine src len (i + 1)

skipBlock :: String -> Int -> Int -> Int
skipBlock src len i
  | i >= len = i
  | rawCodeAt src i == toCharCode '*' && rawCodeAt src (i + 1) == toCharCode '/' = i + 2
  | otherwise = skipBlock src len (i + 1)

skipQuoted :: String -> Int -> Int -> Int -> Int
skipQuoted src len quote i
  | i >= len = i
  | otherwise =
      let
        c = rawCodeAt src i
      in
        if c == toCharCode '\\' then skipQuoted src len quote (i + 2)
        else if c == quote then i + 1
        else skipQuoted src len quote (i + 1)

skipAttr :: String -> Int -> Int -> Int -> Int
skipAttr src len i depth
  | depth <= 0 || i >= len = i
  | otherwise =
      let
        c = rawCodeAt src i
      in
        if c == toCharCode '\'' then skipAttr src len (skipQuoted src len c (i + 1)) depth
        else if c == toCharCode '"' then skipAttr src len (skipQuoted src len c (i + 1)) depth
        else if c == toCharCode '[' then skipAttr src len (i + 1) (depth + 1)
        else if c == toCharCode ']' then skipAttr src len (i + 1) (depth - 1)
        else skipAttr src len (i + 1) depth

skipHeredoc :: String -> Int -> Int -> Int
skipHeredoc src len i =
  let
    j = skipSpacesInline i
    cj = rawCodeAt src j
    isQuoted = cj == toCharCode '\'' || cj == toCharCode '"'
    k = if isQuoted then j + 1 else j
    endId = scanIdent src len k
    label = rawSlice src k endId
    afterLine = skipLine src len endId
  in
    if label == "" then i
    else findClosing label afterLine
  where
  skipSpacesInline idx =
    let
      c = rawCodeAt src idx
    in
      if c == toCharCode ' ' || c == toCharCode '\t' then skipSpacesInline (idx + 1) else idx
  findClosing label idx =
    if idx >= len then idx
    else
      let
        lineEnd = skipLine src len idx
        trimmed = String.trim (rawSlice src idx lineEnd)
      in
        if trimmed == label || trimmed == label <> ";" then lineEnd
        else findClosing label lineEnd

-- | True when a PHP FFI file uses idiomatic top-level `function`/`const`
-- | declarations rather than legacy `$exports[...]` or top-level `return [...]`.
isIdiomaticPhp :: String -> Boolean
isIdiomaticPhp = isJust <<< tryParseIdiomaticPhp

-- | Single-pass idiomatic detection and parsing: returns `Just` when the PHP
-- | FFI file uses idiomatic top-level `function`/`const` declarations without
-- | legacy `$exports[...]` or top-level `return`.
tryParseIdiomaticPhp :: String -> Maybe ParsedPhpFfi
tryParseIdiomaticPhp src =
  let
    toks = tokenize src
  in
    if hasLegacyExports toks || hasTopLevelReturn toks then Nothing
    else
      let
        extracted = extractDecls src toks
      in
        if Array.null extracted.functions && Array.null extracted.consts then Nothing
        else Just (buildParsedPhp src extracted)

hasLegacyExports :: Array Tok -> Boolean
hasLegacyExports toks = go 0
  where
  n = Array.length toks
  go i
    | i + 1 >= n = false
    | otherwise = case Array.index toks i, Array.index toks (i + 1) of
        Just { kind: TokVar "$exports" }, Just { kind: TokSym "[" } -> true
        _, _ -> go (i + 1)

hasTopLevelReturn :: Array Tok -> Boolean
hasTopLevelReturn toks = go 0 0 false
  where
  n = Array.length toks
  go i depth inBracketNs
    | i >= n = false
    | otherwise = case Array.index toks i of
        Nothing -> false
        Just tok -> case tok.kind of
          TokIdent "namespace" | depth == 0 ->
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

isRootDepth :: Int -> Boolean -> Boolean
isRootDepth depth inBracketNs = depth == 0 || (inBracketNs && depth == 1)

findNextBraceOrSemi :: Array Tok -> Int -> Maybe (Tuple String Int)
findNextBraceOrSemi toks i = case Array.index toks i of
  Nothing -> Nothing
  Just { kind: TokSym "{" } -> Just (Tuple "{" i)
  Just { kind: TokSym ";" } -> Just (Tuple ";" i)
  _ -> findNextBraceOrSemi toks (i + 1)

-- | Parse an idiomatic PHP FFI file: strip `<?php`, `declare(...)`, and
-- | `namespace ...`, extract `use` aliases and top-level functions/constants.
parseIdiomaticPhp :: String -> ParsedPhpFfi
parseIdiomaticPhp src = buildParsedPhp src (extractDecls src (tokenize src))

buildParsedPhp :: String -> Extracted -> ParsedPhpFfi
buildParsedPhp src extracted =
  { body: String.trim (stripPhpTags (stripSpans src extracted.stripSpans))
  , useAliases: extracted.useAliases
  , functions: extracted.functions
  , consts: extracted.consts
  }

stripPhpTags :: String -> String
stripPhpTags src =
  let
    trimmed = String.trim src
    noOpen =
      if CU.take 5 trimmed == "<?php" then CU.drop 5 trimmed
      else if CU.take 2 trimmed == "<?" then CU.drop 2 trimmed
      else trimmed
    trimmed2 = String.trim noOpen
  in
    if CU.drop (CU.length trimmed2 - 2) trimmed2 == "?>" then
      CU.take (CU.length trimmed2 - 2) trimmed2
    else noOpen

-- | Remove exact source spans (`declare(...)` / `namespace ...`) from `src`.
stripSpans :: String -> Array Span -> String
stripSpans src spans =
  if Array.null spans then src
  else
    let
      step acc span =
        if span.start < acc.cursor then acc { cursor = max acc.cursor span.end }
        else { cursor: span.end, chunks: Cons (rawSlice src acc.cursor span.start) acc.chunks }
      final = Array.foldl step { cursor: 0, chunks: Nil } (Array.sortWith _.start spans)
    in
      String.joinWith "" (toArrayRev (Cons (rawSlice src final.cursor (rawLen src)) final.chunks))

type Extracted =
  { stripSpans :: Array Span
  , useAliases :: Map String String
  , functions :: Array PhpFuncDecl
  , consts :: Array PhpConstDecl
  }

extractDecls :: String -> Array Tok -> Extracted
extractDecls src toks =
  let
    res = go 0 0 false Nil { stripSpans: Nil, useAliases: Map.empty, functions: Nil, consts: Nil }
  in
    { stripSpans: toArrayRev res.stripSpans
    , useAliases: res.useAliases
    , functions: toArrayRev res.functions
    , consts: toArrayRev res.consts
    }
  where
  n = Array.length toks
  endAt fallback idx = fromMaybe fallback (map _.end (Array.index toks idx))
  go i depth inBracketNs pendingAttrs acc
    | i >= n = acc
    | otherwise = case Array.index toks i of
        Nothing -> acc
        Just tok -> case tok.kind of
          TokAttr raw | isRootDepth depth inBracketNs ->
            go (i + 1) depth inBracketNs
              (Cons { raw, span: { start: tok.start, end: tok.end } } pendingAttrs)
              acc
          TokIdent kw | String.toLower kw == "declare" && depth == 0 ->
            case findSym toks (i + 1) ";" of
              Just endIdx ->
                go (endIdx + 1) depth inBracketNs Nil
                  ( acc
                      { stripSpans = Cons { start: tok.start, end: endAt tok.end endIdx }
                          acc.stripSpans
                      }
                  )
              Nothing -> go (i + 1) depth inBracketNs Nil acc
          TokIdent kw | String.toLower kw == "namespace" && depth == 0 ->
            case findNextBraceOrSemi toks (i + 1) of
              Just (Tuple ";" endIdx) ->
                go (endIdx + 1) depth inBracketNs Nil
                  ( acc
                      { stripSpans = Cons { start: tok.start, end: endAt tok.end endIdx }
                          acc.stripSpans
                      }
                  )
              Just (Tuple "{" braceIdx) ->
                let
                  withOpen = Cons { start: tok.start, end: endAt tok.end braceIdx } acc.stripSpans
                  newSpans = case findMatchingBrace toks (braceIdx + 1) 1 >>= Array.index toks of
                    Just ct -> Cons { start: ct.start, end: ct.end } withOpen
                    Nothing -> withOpen
                in
                  go (braceIdx + 1) 1 true Nil (acc { stripSpans = newSpans })
              _ -> go (i + 1) depth inBracketNs Nil acc
          TokIdent kw | String.toLower kw == "use" && isRootDepth depth inBracketNs ->
            let
              Tuple nextI aliases = parseUseStmt toks (i + 1)
            in
              go nextI depth inBracketNs Nil (acc { useAliases = Map.union aliases acc.useAliases })
          TokIdent kw | String.toLower kw == "function" && isRootDepth depth inBracketNs ->
            case parseFunctionDecl src toks (i + 1) (map _.raw (toArrayRev pendingAttrs)) of
              Just (Tuple nextI decl) -> go nextI depth inBracketNs Nil
                (acc { functions = Cons decl acc.functions })
              Nothing -> go (i + 1) depth inBracketNs Nil acc
          TokIdent kw | String.toLower kw == "const" && isRootDepth depth inBracketNs ->
            case parseConstDecl toks (i + 1) (map _.raw (toArrayRev pendingAttrs)) of
              Just (Tuple nextI decl) ->
                go nextI depth inBracketNs Nil
                  ( acc
                      { consts = Cons decl acc.consts
                      , stripSpans = List.foldl (\s a -> Cons a.span s) acc.stripSpans
                          (List.reverse pendingAttrs)
                      }
                  )
              Nothing -> go (i + 1) depth inBracketNs Nil acc
          TokSym "{" -> go (i + 1) (depth + 1) inBracketNs Nil acc
          TokSym "}" ->
            let
              d' = max 0 (depth - 1)
            in
              go (i + 1) d' (if d' == 0 then false else inBracketNs) Nil acc
          _ -> go (i + 1) depth inBracketNs
            (if isRootDepth depth inBracketNs then Nil else pendingAttrs)
            acc

findSym :: Array Tok -> Int -> String -> Maybe Int
findSym toks i target = case Array.index toks i of
  Nothing -> Nothing
  Just { kind: TokSym s } | s == target -> Just i
  _ -> findSym toks (i + 1) target

findMatchingBrace :: Array Tok -> Int -> Int -> Maybe Int
findMatchingBrace toks i depth = case Array.index toks i of
  Nothing -> Nothing
  Just { kind: TokSym "{" } -> findMatchingBrace toks (i + 1) (depth + 1)
  Just { kind: TokSym "}" } ->
    if depth <= 1 then Just i else findMatchingBrace toks (i + 1) (depth - 1)
  _ -> findMatchingBrace toks (i + 1) depth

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

parseFunctionDecl :: String -> Array Tok -> Int -> Array String -> Maybe (Tuple Int PhpFuncDecl)
parseFunctionDecl src toks start attrs = do
  let
    idx0 = case Array.index toks start of
      Just { kind: TokSym "&" } -> start + 1
      _ -> start
  phpName <- case Array.index toks idx0 of
    Just { kind: TokIdent name } -> Just name
    _ -> Nothing
  openParen <- case Array.index toks (idx0 + 1) of
    Just { kind: TokSym "(" } -> Just (idx0 + 1)
    _ -> Nothing
  closeParen <- findMatchingParen toks (openParen + 1) 1
  let paramToks = Array.slice (openParen + 1) closeParen toks
  let params = map (parseParam src) (splitByComma paramToks)
  Tuple bodyOpen returnType <- parseReturnType src toks (closeParen + 1)
  bodyClose <- findMatchingBrace toks (bodyOpen + 1) 1
  let exportName = fromMaybe phpName (parseExportAttrs attrs)
  pure $ Tuple (bodyClose + 1)
    { phpName
    , exportName
    , params
    , returnType
    }

findMatchingParen :: Array Tok -> Int -> Int -> Maybe Int
findMatchingParen toks i depth = case Array.index toks i of
  Nothing -> Nothing
  Just { kind: TokSym "(" } -> findMatchingParen toks (i + 1) (depth + 1)
  Just { kind: TokSym ")" } ->
    if depth <= 1 then Just i else findMatchingParen toks (i + 1) (depth - 1)
  _ -> findMatchingParen toks (i + 1) depth

parseReturnType :: String -> Array Tok -> Int -> Maybe (Tuple Int String)
parseReturnType src toks start = case Array.index toks start of
  Just { kind: TokSym ":" } -> do
    brace <- findSym toks (start + 1) "{"
    let s = fromMaybe 0 (map _.start (Array.index toks (start + 1)))
    let e = fromMaybe s (map _.start (Array.index toks brace))
    pure (Tuple brace (String.trim (rawSlice src s e)))
  Just { kind: TokSym "{" } -> Just (Tuple start "")
  _ -> Nothing

parseParam :: String -> Array Tok -> PhpParamDecl
parseParam src toks =
  let
    varIdx = fromMaybe (Array.length toks) (Array.findIndex isVar toks)
    name = case Array.index toks varIdx of
      Just { kind: TokVar v } -> CU.drop 1 v
      _ -> ""
    before = Array.slice 0 varIdx toks
    after = Array.drop (varIdx + 1) toks
    isVariadic = Array.any (\t -> t.kind == TokSym "...") before
    hasDefault = Array.any (\t -> t.kind == TokSym "=") after
    typeToks = Array.filter (\t -> t.kind /= TokSym "..." && t.kind /= TokSym "&") before
    rawType = case Array.head typeToks, Array.last typeToks of
      Just first, Just last -> String.trim (rawSlice src first.start last.end)
      _, _ -> ""
  in
    { name, rawType, hasDefault, isVariadic }
  where
  isVar { kind: TokVar _ } = true
  isVar _ = false

parseConstDecl :: Array Tok -> Int -> Array String -> Maybe (Tuple Int PhpConstDecl)
parseConstDecl toks start attrs = do
  phpName <- case Array.index toks start of
    Just { kind: TokIdent name } -> Just name
    _ -> Nothing
  semi <- findSym toks (start + 1) ";"
  pure $ Tuple (semi + 1) { phpName, exportName: fromMaybe phpName (parseExportAttrs attrs) }

parseExportAttrs :: Array String -> Maybe String
parseExportAttrs = Array.foldl step Nothing
  where
  step acc raw = Array.foldl itemStep acc (String.split (Pattern ",") raw)
  itemStep (Just x) _ = Just x
  itemStep Nothing part = parseExportAttr (String.trim part)

parseExportAttr :: String -> Maybe String
parseExportAttr raw =
  let
    lower = String.toLower raw
    isExport = CU.take 12 lower == "phpursexport" || CU.take 13 lower == "\\phpursexport"
      || CU.take 6 lower == "export"
      || CU.take 7 lower == "\\export"
  in
    if isExport then extractFirstQuoted raw else Nothing

extractFirstQuoted :: String -> Maybe String
extractFirstQuoted s = case String.indexOf (Pattern "'") s, String.indexOf (Pattern "\"") s of
  Just i, Just j -> if i < j then pick "'" i else pick "\"" j
  Just i, Nothing -> pick "'" i
  Nothing, Just j -> pick "\"" j
  Nothing, Nothing -> Nothing
  where
  pick quote idx =
    let
      rest = CU.drop (idx + 1) s
    in
      map (\end -> CU.take end rest) (String.indexOf (Pattern quote) rest)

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
