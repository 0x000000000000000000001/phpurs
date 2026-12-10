-- | Lightweight pure-PureScript scanner for PHP FFI source files.
-- | Distinguishes legacy `$exports` fragments from idiomatic PHP files with
-- | top-level `function` / `const` declarations, extracts PHP 8 attributes,
-- | `use` aliases, parameter types, and strips `<?php` / `declare` / `namespace`.
module Phpurs.Foreign.PhpScan
  ( tryParseIdiomaticPhp
  , extractExternalNamespaces
  , module PublicDecls
  , module PublicTokens
  ) where

import Prelude

import Data.Array as Array
import Data.Char (toCharCode)
import Data.List (List(..))
import Data.Maybe (Maybe(..), fromMaybe)
import Data.String as String
import Data.String.Pattern (Pattern(..))
import Data.Tuple (Tuple(..))
import Phpurs.Budget as Budget
import Phpurs.Foreign.PhpScanDecls (Extracted, ParsedPhpFfi, extractDecls)
import Phpurs.Foreign.PhpScanDecls (ParsedPhpFfi, PhpConstDecl, PhpFuncDecl) as PublicDecls
import Phpurs.Foreign.PhpScanNamespaces (extractExternalNamespacesFromTokens)
import Phpurs.Foreign.PhpScanTokens
  ( Span
  , Tok
  , TokKind(..)
  , hasLegacyExports
  , hasTopLevelReturn
  , toArrayRev
  )
import Phpurs.Foreign.PhpScanTokens (resolvePhpType) as PublicTokens

-- | Raw string indexing operates on UTF-16 code units under JS (`PhpScan.js`)
-- | and UTF-8 bytes under Go (`PhpScan.go`). Both backends agree on token
-- | boundaries because every PHP lexical delimiter is 7-bit ASCII (`< 128`),
-- | all non-ASCII bytes/code-units are `>= Budget.asciiLimit` (so they never
-- | alias an ASCII delimiter), and `rawSlice` only consumes offsets produced
-- | by `rawLen`/`rawCodeAt` in the same encoding.
foreign import rawLen :: String -> Int
foreign import rawCodeAt :: String -> Int -> Int
foreign import rawSlice :: String -> Int -> Int -> String

symCodes :: Array Int
symCodes = map toCharCode
  [ '(', ')', '{', '}', '[', ']', ';', ',', '=', ':', '?', '|', '&', '\\' ]

isIdentStart :: Int -> Boolean
isIdentStart c = c == toCharCode '_' || (c >= toCharCode 'A' && c <= toCharCode 'Z')
  || (c >= toCharCode 'a' && c <= toCharCode 'z')
  || c >= Budget.asciiLimit

isIdentChar :: Int -> Boolean
isIdentChar c = isIdentStart c || (c >= toCharCode '0' && c <= toCharCode '9')

isSpace :: Int -> Boolean
isSpace c = c == toCharCode ' ' || c == toCharCode '\t' || c == toCharCode '\n' || c == toCharCode
  '\r'

isSymChar :: Int -> Boolean
isSymChar c = Array.elem c symCodes

tokenize :: String -> Array Tok
tokenize src = toArrayRev (go 0 Nil)
  where
  len = rawLen src
  go i acc
    | i >= len = acc
    | otherwise = case scanNextToken src len i of
        Tuple nextI Nothing -> go nextI acc
        Tuple nextI (Just tok) -> go nextI (Cons tok acc)

scanNextToken :: String -> Int -> Int -> Tuple Int (Maybe Tok)
scanNextToken src len i =
  let
    c = rawCodeAt src i
  in
    if isSpace c then Tuple (i + 1) Nothing
    else if c == toCharCode '/' && rawCodeAt src (i + 1) == toCharCode '/' then
      Tuple (skipLine src len (i + 2)) Nothing
    else if c == toCharCode '/' && rawCodeAt src (i + 1) == toCharCode '*' then
      Tuple (skipBlock src len (i + 2)) Nothing
    else if c == toCharCode '#' && rawCodeAt src (i + 1) == toCharCode '[' then
      let
        end = skipAttr src len (i + 2) 1
      in
        Tuple end (Just { kind: TokAttr (rawSlice src (i + 2) (end - 1)), start: i, end })
    else if c == toCharCode '#' then Tuple (skipLine src len (i + 1)) Nothing
    else if c == toCharCode '\'' || c == toCharCode '"' then
      let
        end = skipQuoted src len c (i + 1)
      in
        Tuple end (Just { kind: TokOther, start: i, end })
    else if
      c == toCharCode '<' && rawCodeAt src (i + 1) == toCharCode '<'
        && rawCodeAt src (i + 2) == toCharCode '<' then
      let
        end = skipHeredoc src len (i + 3)
      in
        Tuple end (Just { kind: TokOther, start: i, end })
    else if c == toCharCode '<' && rawCodeAt src (i + 1) == toCharCode '?' then
      Tuple (skipOpenTag src (i + 2)) Nothing
    else if c == toCharCode '?' && rawCodeAt src (i + 1) == toCharCode '>' then
      Tuple (i + 2) Nothing
    else scanWordOrSym src len i c

scanWordOrSym :: String -> Int -> Int -> Int -> Tuple Int (Maybe Tok)
scanWordOrSym src len i c =
  if
    c == toCharCode '.' && rawCodeAt src (i + 1) == toCharCode '.'
      && rawCodeAt src (i + 2) == toCharCode '.' then
    Tuple (i + 3) (Just { kind: TokSym "...", start: i, end: i + 3 })
  else if c == toCharCode '$' && isIdentStart (rawCodeAt src (i + 1)) then
    let
      end = scanIdent src len (i + 2)
    in
      Tuple end (Just { kind: TokVar (rawSlice src i end), start: i, end })
  else if isIdentStart c then
    let
      end = scanIdent src len (i + 1)
    in
      Tuple end (Just { kind: TokIdent (rawSlice src i end), start: i, end })
  else if isSymChar c then
    Tuple (i + 1) (Just { kind: TokSym (rawSlice src i (i + 1)), start: i, end: i + 1 })
  else
    Tuple (i + 1) (Just { kind: TokOther, start: i, end: i + 1 })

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

-- | Extract unguarded external PHP namespaces (`Vendor\Pkg\Symbol`) from PHP
-- | FFI source using the same lexical scanner as idiomatic FFI parsing.
extractExternalNamespaces :: String -> Array String
extractExternalNamespaces src =
  extractExternalNamespacesFromTokens (rawSlice src) (tokenize src)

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
        extracted = extractDecls (rawSlice src) toks
      in
        if Array.null extracted.functions && Array.null extracted.consts then Nothing
        else Just (buildParsedPhp src extracted)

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
    noOpen = case String.stripPrefix (Pattern "<?php") trimmed of
      Just rest -> rest
      Nothing -> fromMaybe trimmed (String.stripPrefix (Pattern "<?") trimmed)
  in
    fromMaybe noOpen (String.stripSuffix (Pattern "?>") (String.trim noOpen))

-- | Remove exact source spans (`declare(...)`, `namespace ...`, or stripped
-- | `const` attributes) from `src`.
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
