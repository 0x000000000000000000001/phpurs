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
  , resolvePhpType
  ) where

import Prelude

import Data.Array as Array
import Data.Char (toCharCode)
import Data.Map (Map)
import Data.Map as Map
import Data.Maybe (Maybe(..), fromMaybe)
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

isIdentStart :: Char -> Boolean
isIdentStart c =
  c == '_'
    || (c >= 'A' && c <= 'Z')
    || (c >= 'a' && c <= 'z')
    || toCharCode c >= Budget.asciiLimit

isIdentChar :: Char -> Boolean
isIdentChar c =
  isIdentStart c || (c >= '0' && c <= '9')

charAtArr :: Array Char -> Int -> Maybe Char
charAtArr = Array.index

tokenize :: String -> Array Tok
tokenize src = go 0 []
  where
  chars = CU.toCharArray src
  len = Array.length chars

  go i acc
    | i >= len = acc
    | otherwise = case charAtArr chars i of
        Nothing -> acc
        Just c
          | isSpace c -> go (i + 1) acc
          | c == '/' && charAtArr chars (i + 1) == Just '/' -> go (skipLine chars (i + 2)) acc
          | c == '/' && charAtArr chars (i + 1) == Just '*' -> go (skipBlock chars (i + 2)) acc
          | c == '#' && charAtArr chars (i + 1) == Just '[' ->
              let
                end = skipAttr chars (i + 2) 1
              in
                go end
                  (Array.snoc acc { kind: TokAttr (CU.slice (i + 2) (end - 1) src), start: i, end })
          | c == '#' -> go (skipLine chars (i + 1)) acc
          | c == '\'' || c == '"' ->
              let
                end = skipQuoted chars c (i + 1)
              in
                go end (Array.snoc acc { kind: TokOther, start: i, end })
          | c == '<' && charAtArr chars (i + 1) == Just '<' && charAtArr chars (i + 2) == Just '<' ->
              let
                end = skipHeredoc src chars (i + 3)
              in
                go end (Array.snoc acc { kind: TokOther, start: i, end })
          | c == '<' && charAtArr chars (i + 1) == Just '?' -> go (skipOpenTag chars (i + 2)) acc
          | c == '?' && charAtArr chars (i + 1) == Just '>' -> go (i + 2) acc
          | c == '.' && charAtArr chars (i + 1) == Just '.' && charAtArr chars (i + 2) == Just '.' ->
              go (i + 3) (Array.snoc acc { kind: TokSym "...", start: i, end: i + 3 })
          | c == '$' && maybe false isIdentStart (charAtArr chars (i + 1)) ->
              let
                end = scanIdent chars (i + 2)
              in
                go end (Array.snoc acc { kind: TokVar (CU.slice i end src), start: i, end })
          | isIdentStart c ->
              let
                end = scanIdent chars (i + 1)
              in
                go end (Array.snoc acc { kind: TokIdent (CU.slice i end src), start: i, end })
          | isSymChar c ->
              go (i + 1) (Array.snoc acc { kind: TokSym (CU.singleton c), start: i, end: i + 1 })
          | otherwise -> go (i + 1) (Array.snoc acc { kind: TokOther, start: i, end: i + 1 })

  maybe d f = case _ of
    Nothing -> d
    Just x -> f x

isSpace :: Char -> Boolean
isSpace c = c == ' ' || c == '\t' || c == '\n' || c == '\r'

isSymChar :: Char -> Boolean
isSymChar c = c == '(' || c == ')' || c == '{' || c == '}' || c == '[' || c == ']'
  || c == ';'
  || c == ','
  || c == '='
  || c == ':'
  || c == '?'
  || c == '|'
  || c == '&'
  || c == '\\'

scanIdent :: Array Char -> Int -> Int
scanIdent chars i = case charAtArr chars i of
  Just c | isIdentChar c -> scanIdent chars (i + 1)
  _ -> i

skipOpenTag :: Array Char -> Int -> Int
skipOpenTag chars i =
  if
    charAtArr chars i == Just 'p' && charAtArr chars (i + 1) == Just 'h' && charAtArr chars (i + 2)
      == Just 'p' then i + 3
  else i

skipLine :: Array Char -> Int -> Int
skipLine chars i = case charAtArr chars i of
  Nothing -> i
  Just '\n' -> i + 1
  _ -> skipLine chars (i + 1)

skipBlock :: Array Char -> Int -> Int
skipBlock chars i = case charAtArr chars i of
  Nothing -> i
  Just '*' | charAtArr chars (i + 1) == Just '/' -> i + 2
  _ -> skipBlock chars (i + 1)

skipQuoted :: Array Char -> Char -> Int -> Int
skipQuoted chars quote i = case charAtArr chars i of
  Nothing -> i
  Just '\\' -> skipQuoted chars quote (i + 2)
  Just c | c == quote -> i + 1
  _ -> skipQuoted chars quote (i + 1)

skipAttr :: Array Char -> Int -> Int -> Int
skipAttr chars i depth
  | depth <= 0 = i
  | otherwise = case charAtArr chars i of
      Nothing -> i
      Just '\'' -> skipAttr chars (skipQuoted chars '\'' (i + 1)) depth
      Just '"' -> skipAttr chars (skipQuoted chars '"' (i + 1)) depth
      Just '[' -> skipAttr chars (i + 1) (depth + 1)
      Just ']' -> skipAttr chars (i + 1) (depth - 1)
      _ -> skipAttr chars (i + 1) depth

skipHeredoc :: String -> Array Char -> Int -> Int
skipHeredoc src chars i =
  let
    j = skipSpacesInline chars i
    isQuoted = charAtArr chars j == Just '\'' || charAtArr chars j == Just '"'
    k = if isQuoted then j + 1 else j
    endId = scanIdent chars k
    label = CU.slice k endId src
    afterLine = skipLine chars endId
  in
    if label == "" then i
    else findClosing label afterLine
  where
  skipSpacesInline cs idx = case charAtArr cs idx of
    Just c | c == ' ' || c == '\t' -> skipSpacesInline cs (idx + 1)
    _ -> idx
  findClosing label idx =
    if idx >= Array.length chars then idx
    else
      let
        lineEnd = skipLine chars idx
        trimmed = String.trim (CU.slice idx lineEnd src)
      in
        if trimmed == label || trimmed == label <> ";" then lineEnd
        else findClosing label lineEnd

-- | True when a PHP FFI file uses idiomatic top-level `function`/`const`
-- | declarations rather than legacy `$exports[...]` or top-level `return [...]`.
isIdiomaticPhp :: String -> Boolean
isIdiomaticPhp src =
  let
    toks = tokenize src
  in
    not (hasLegacyExports toks)
      && not (hasTopLevelReturn toks)
      && hasTopLevelDecl toks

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

hasTopLevelDecl :: Array Tok -> Boolean
hasTopLevelDecl toks =
  let
    parsed = extractDecls "" toks
  in
    not (Array.null parsed.functions) || not (Array.null parsed.consts)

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
parseIdiomaticPhp src =
  let
    toks = tokenize src
    extracted = extractDecls src toks
    cleaned = stripPhpTags (stripSpans src extracted.stripSpans)
  in
    { body: String.trim cleaned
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
  let
    sorted = Array.sortWith _.start spans
    step acc span =
      if span.start < acc.cursor then acc { cursor = max acc.cursor span.end }
      else
        { cursor: span.end
        , out: acc.out <> CU.slice acc.cursor span.start src
        }
    final = Array.foldl step { cursor: 0, out: "" } sorted
  in
    final.out <> CU.drop final.cursor src

type Extracted =
  { stripSpans :: Array Span
  , useAliases :: Map String String
  , functions :: Array PhpFuncDecl
  , consts :: Array PhpConstDecl
  }

extractDecls :: String -> Array Tok -> Extracted
extractDecls src toks = go 0 0 false []
  { stripSpans: [], useAliases: Map.empty, functions: [], consts: [] }
  where
  n = Array.length toks

  go i depth inBracketNs pendingAttrs acc
    | i >= n = acc
    | otherwise = case Array.index toks i of
        Nothing -> acc
        Just tok -> case tok.kind of
          TokAttr raw | isRootDepth depth inBracketNs ->
            go (i + 1) depth inBracketNs
              (Array.snoc pendingAttrs { raw, span: { start: tok.start, end: tok.end } })
              acc
          TokIdent kw | String.toLower kw == "declare" && depth == 0 ->
            case findSym toks (i + 1) ";" of
              Just endIdx ->
                let
                  endPos = maybe tok.end _.end (Array.index toks endIdx)
                in
                  go (endIdx + 1) depth inBracketNs []
                    ( acc
                        { stripSpans = Array.snoc acc.stripSpans { start: tok.start, end: endPos } }
                    )
              Nothing -> go (i + 1) depth inBracketNs [] acc
          TokIdent kw | String.toLower kw == "namespace" && depth == 0 ->
            case findNextBraceOrSemi toks (i + 1) of
              Just (Tuple ";" endIdx) ->
                let
                  endPos = maybe tok.end _.end (Array.index toks endIdx)
                in
                  go (endIdx + 1) depth inBracketNs []
                    ( acc
                        { stripSpans = Array.snoc acc.stripSpans { start: tok.start, end: endPos } }
                    )
              Just (Tuple "{" braceIdx) ->
                let
                  endPos = maybe tok.end _.end (Array.index toks braceIdx)
                  closeIdx = findMatchingBrace toks (braceIdx + 1) 1
                  closeSpan = case closeIdx >>= Array.index toks of
                    Just ct -> [ { start: ct.start, end: ct.end } ]
                    Nothing -> []
                  newSpans = acc.stripSpans <> [ { start: tok.start, end: endPos } ] <> closeSpan
                in
                  go (braceIdx + 1) 1 true [] (acc { stripSpans = newSpans })
              _ -> go (i + 1) depth inBracketNs [] acc
          TokIdent kw | String.toLower kw == "use" && isRootDepth depth inBracketNs ->
            let
              Tuple nextI aliases = parseUseStmt toks (i + 1)
            in
              go nextI depth inBracketNs [] (acc { useAliases = Map.union aliases acc.useAliases })
          TokIdent kw | String.toLower kw == "function" && isRootDepth depth inBracketNs ->
            case parseFunctionDecl src toks (i + 1) (map _.raw pendingAttrs) of
              Just (Tuple nextI decl) ->
                go nextI depth inBracketNs [] (acc { functions = Array.snoc acc.functions decl })
              Nothing -> go (i + 1) depth inBracketNs [] acc
          TokIdent kw | String.toLower kw == "const" && isRootDepth depth inBracketNs ->
            case parseConstDecl toks (i + 1) (map _.raw pendingAttrs) of
              Just (Tuple nextI decl) ->
                go nextI depth inBracketNs []
                  ( acc
                      { consts = Array.snoc acc.consts decl
                      , stripSpans = acc.stripSpans <> map _.span pendingAttrs
                      }
                  )
              Nothing -> go (i + 1) depth inBracketNs [] acc
          TokSym "{" -> go (i + 1) (depth + 1) inBracketNs [] acc
          TokSym "}" ->
            let
              d' = max 0 (depth - 1)
            in
              go (i + 1) d' (if d' == 0 then false else inBracketNs) [] acc
          _ -> go (i + 1) depth inBracketNs
            (if isRootDepth depth inBracketNs then [] else pendingAttrs)
            acc

  maybe d f = case _ of
    Nothing -> d
    Just x -> f x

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
splitByComma toks = go 0 0 [] []
  where
  n = Array.length toks
  go i depth cur acc
    | i >= n = if Array.null cur then acc else Array.snoc acc cur
    | otherwise = case Array.index toks i of
        Nothing -> acc
        Just t -> case t.kind of
          TokSym "(" -> go (i + 1) (depth + 1) (Array.snoc cur t) acc
          TokSym "[" -> go (i + 1) (depth + 1) (Array.snoc cur t) acc
          TokSym ")" -> go (i + 1) (max 0 (depth - 1)) (Array.snoc cur t) acc
          TokSym "]" -> go (i + 1) (max 0 (depth - 1)) (Array.snoc cur t) acc
          TokSym "," | depth == 0 -> go (i + 1) 0 [] (Array.snoc acc cur)
          _ -> go (i + 1) depth (Array.snoc cur t) acc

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
    let s = maybe 0 _.start (Array.index toks (start + 1))
    let e = maybe s _.start (Array.index toks brace)
    pure (Tuple brace (String.trim (CU.slice s e src)))
  Just { kind: TokSym "{" } -> Just (Tuple start "")
  _ -> Nothing
  where
  maybe d f = case _ of
    Nothing -> d
    Just x -> f x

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
      Just first, Just last -> String.trim (CU.slice first.start last.end src)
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
    isExport =
      CU.take 12 lower == "phpursexport" || CU.take 13 lower == "\\phpursexport"
        || CU.take 6 lower == "export"
        || CU.take 7 lower == "\\export"
  in
    if not isExport then Nothing
    else extractFirstQuoted raw

extractFirstQuoted :: String -> Maybe String
extractFirstQuoted s =
  let
    sq = String.indexOf (Pattern "'") s
    dq = String.indexOf (Pattern "\"") s
    pick quote idx =
      let
        rest = CU.drop (idx + 1) s
      in
        map (\end -> CU.take end rest) (String.indexOf (Pattern quote) rest)
  in
    case sq, dq of
      Just i, Just j -> if i < j then pick "'" i else pick "\"" j
      Just i, Nothing -> pick "'" i
      Nothing, Just j -> pick "\"" j
      Nothing, Nothing -> Nothing

-- | Resolve a PHP parameter typehint against the file's `use` aliases.
resolvePhpType :: Map String String -> String -> String
resolvePhpType aliases raw =
  let
    t = String.trim raw
    stripped = if CU.take 1 t == "?" then String.trim (CU.drop 1 t) else t
  in
    if CU.take 1 stripped == "\\" then CU.drop 1 stripped
    else
      let
        parts = String.split (Pattern "\\") stripped
      in
        case Array.head parts of
          Nothing -> ""
          Just first -> case Map.lookup first aliases of
            Just target ->
              let
                rest = Array.drop 1 parts
              in
                if Array.null rest then target else target <> "\\" <> String.joinWith "\\" rest
            Nothing -> stripped
