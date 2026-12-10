-- | Extract top-level PHP `function` and `const` declarations, attributes, and
-- | stripped spans from a tokenized PHP FFI source stream.
module Phpurs.Foreign.PhpScanDecls
  ( Extracted
  , ParsedPhpFfi
  , PhpConstDecl
  , PhpFuncDecl
  , PhpParamDecl
  , extractDecls
  ) where

import Prelude

import Data.Array as Array
import Data.List (List(..))
import Data.List as List
import Data.Map (Map)
import Data.Map as Map
import Data.Maybe (Maybe(..), fromMaybe)
import Data.String as String
import Data.String.CodeUnits as CU
import Data.String.Pattern (Pattern(..))
import Data.Tuple (Tuple(..))
import Phpurs.Foreign.PhpScanTokens
  ( Span
  , Tok
  , TokKind(..)
  , findMatching
  , findNextBraceOrSemi
  , findSym
  , isRootDepth
  , parseUseStmt
  , splitByComma
  , toArrayRev
  )
import Phpurs.RuntimeNames as RuntimeNames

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

type Extracted =
  { stripSpans :: Array Span
  , useAliases :: Map String String
  , functions :: Array PhpFuncDecl
  , consts :: Array PhpConstDecl
  }

type PendingAttr = { raw :: String, span :: Span }

type DeclAcc =
  { stripSpans :: List Span
  , useAliases :: Map String String
  , functions :: List PhpFuncDecl
  , consts :: List PhpConstDecl
  }

-- | Immutable scan inputs threaded through declaration handlers.
type ScanCtx =
  { slice :: Int -> Int -> String
  , toks :: Array Tok
  }

-- | Mutable cursor, nesting state, and accumulated declarations during a scan.
type ScanState =
  { idx :: Int
  , depth :: Int
  , inBracketNs :: Boolean
  , pendingAttrs :: List PendingAttr
  , acc :: DeclAcc
  }

endAt :: Array Tok -> Int -> Int -> Int
endAt toks fallback idx = fromMaybe fallback (map _.end (Array.index toks idx))

advance :: Int -> ScanState -> ScanState
advance idx st = st { idx = idx, pendingAttrs = Nil }

handleDeclare :: ScanCtx -> Tok -> ScanState -> ScanState
handleDeclare ctx tok st = case findSym ctx.toks (st.idx + 1) ";" of
  Just endIdx ->
    let
      span = { start: tok.start, end: endAt ctx.toks tok.end endIdx }
    in
      advance (endIdx + 1) (st { acc = st.acc { stripSpans = Cons span st.acc.stripSpans } })
  Nothing -> advance (st.idx + 1) st

handleNamespace :: ScanCtx -> Tok -> ScanState -> ScanState
handleNamespace ctx tok st = case findNextBraceOrSemi ctx.toks (st.idx + 1) of
  Just (Tuple ";" endIdx) ->
    let
      span = { start: tok.start, end: endAt ctx.toks tok.end endIdx }
    in
      advance (endIdx + 1) (st { acc = st.acc { stripSpans = Cons span st.acc.stripSpans } })
  Just (Tuple "{" braceIdx) ->
    let
      withOpen = Cons { start: tok.start, end: endAt ctx.toks tok.end braceIdx } st.acc.stripSpans
      newSpans = case findMatching "{" "}" ctx.toks (braceIdx + 1) 1 >>= Array.index ctx.toks of
        Just ct -> Cons { start: ct.start, end: ct.end } withOpen
        Nothing -> withOpen
    in
      { idx: braceIdx + 1
      , depth: 1
      , inBracketNs: true
      , pendingAttrs: Nil
      , acc: st.acc { stripSpans = newSpans }
      }
  _ -> advance (st.idx + 1) st

handleFuncDecl :: ScanCtx -> ScanState -> ScanState
handleFuncDecl ctx st =
  case parseFunctionDecl ctx (st.idx + 1) (map _.raw (toArrayRev st.pendingAttrs)) of
    Just (Tuple nextI decl) ->
      advance nextI (st { acc = st.acc { functions = Cons decl st.acc.functions } })
    Nothing -> advance (st.idx + 1) st

-- | PHP 8 forbids attributes on top-level `const` declarations (unlike functions
-- | and class constants), so leading `#[PhpursExport(...)]` attributes are
-- | stripped from the emitted PHP body after recording the export name.
handleConstDecl :: ScanCtx -> ScanState -> ScanState
handleConstDecl ctx st =
  case parseConstDecl ctx.toks (st.idx + 1) (map _.raw (toArrayRev st.pendingAttrs)) of
    Just (Tuple nextI decl) ->
      let
        stripSpans = List.foldl (\s a -> Cons a.span s) st.acc.stripSpans
          (List.reverse st.pendingAttrs)
      in
        advance nextI
          (st { acc = st.acc { consts = Cons decl st.acc.consts, stripSpans = stripSpans } })
    Nothing -> advance (st.idx + 1) st

handleIdentDecl :: ScanCtx -> Tok -> String -> ScanState -> ScanState
handleIdentDecl ctx tok kw st =
  let
    lower = String.toLower kw
    atRoot = isRootDepth st.depth st.inBracketNs
  in
    if lower == "declare" && st.depth == 0 then
      handleDeclare ctx tok st
    else if lower == "namespace" && st.depth == 0 then
      handleNamespace ctx tok st
    else if lower == "use" && atRoot then
      let
        Tuple nextI aliases = parseUseStmt ctx.toks (st.idx + 1)
      in
        advance nextI (st { acc = st.acc { useAliases = Map.union aliases st.acc.useAliases } })
    else if lower == "function" && atRoot then
      handleFuncDecl ctx st
    else if lower == "const" && atRoot then
      handleConstDecl ctx st
    else
      st { idx = st.idx + 1, pendingAttrs = if atRoot then Nil else st.pendingAttrs }

stepToken :: ScanCtx -> Tok -> ScanState -> ScanState
stepToken ctx tok st = case tok.kind of
  TokAttr raw | isRootDepth st.depth st.inBracketNs ->
    let
      attr = { raw, span: { start: tok.start, end: tok.end } }
    in
      st { idx = st.idx + 1, pendingAttrs = Cons attr st.pendingAttrs }
  TokIdent kw -> handleIdentDecl ctx tok kw st
  TokSym "{" -> advance (st.idx + 1) (st { depth = st.depth + 1 })
  TokSym "}" ->
    let
      d' = max 0 (st.depth - 1)
    in
      advance (st.idx + 1)
        (st { depth = d', inBracketNs = if d' == 0 then false else st.inBracketNs })
  _ ->
    st
      { idx = st.idx + 1
      , pendingAttrs = if isRootDepth st.depth st.inBracketNs then Nil else st.pendingAttrs
      }

-- | Walk a tokenized PHP source file and collect top-level `function`/`const`
-- | declarations, `use` aliases, and source spans that must be stripped before
-- | embedding the body inside a generated `Ffi` namespace block.
extractDecls :: (Int -> Int -> String) -> Array Tok -> Extracted
extractDecls slice toks =
  let
    ctx = { slice, toks }
    initState =
      { idx: 0
      , depth: 0
      , inBracketNs: false
      , pendingAttrs: Nil
      , acc: { stripSpans: Nil, useAliases: Map.empty, functions: Nil, consts: Nil }
      }
    res = (go ctx initState).acc
  in
    { stripSpans: toArrayRev res.stripSpans
    , useAliases: res.useAliases
    , functions: toArrayRev res.functions
    , consts: toArrayRev res.consts
    }
  where
  n = Array.length toks
  go ctx st
    | st.idx >= n = st
    | otherwise = case Array.index ctx.toks st.idx of
        Nothing -> st
        Just tok -> go ctx (stepToken ctx tok st)

parseFunctionDecl :: ScanCtx -> Int -> Array String -> Maybe (Tuple Int PhpFuncDecl)
parseFunctionDecl ctx start attrs = do
  let
    idx0 = case Array.index ctx.toks start of
      Just { kind: TokSym "&" } -> start + 1
      _ -> start
  phpName <- case Array.index ctx.toks idx0 of
    Just { kind: TokIdent name } -> Just name
    _ -> Nothing
  openParen <- case Array.index ctx.toks (idx0 + 1) of
    Just { kind: TokSym "(" } -> Just (idx0 + 1)
    _ -> Nothing
  closeParen <- findMatching "(" ")" ctx.toks (openParen + 1) 1
  let paramToks = Array.slice (openParen + 1) closeParen ctx.toks
  let params = map (parseParam ctx.slice) (splitByComma paramToks)
  Tuple bodyOpen returnType <- parseReturnType ctx (closeParen + 1)
  bodyClose <- findMatching "{" "}" ctx.toks (bodyOpen + 1) 1
  let exportName = fromMaybe phpName (parseExportAttrs attrs)
  pure $ Tuple (bodyClose + 1)
    { phpName
    , exportName
    , params
    , returnType
    }

parseReturnType :: ScanCtx -> Int -> Maybe (Tuple Int String)
parseReturnType ctx start = case Array.index ctx.toks start of
  Just { kind: TokSym ":" } -> do
    brace <- findSym ctx.toks (start + 1) "{"
    let s = fromMaybe 0 (map _.start (Array.index ctx.toks (start + 1)))
    let e = fromMaybe s (map _.start (Array.index ctx.toks brace))
    pure (Tuple brace (String.trim (ctx.slice s e)))
  Just { kind: TokSym "{" } -> Just (Tuple start "")
  _ -> Nothing

parseParam :: (Int -> Int -> String) -> Array Tok -> PhpParamDecl
parseParam slice toks =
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
      Just first, Just last -> String.trim (slice first.start last.end)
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

exportAttrLower :: String
exportAttrLower = String.toLower RuntimeNames.exportAttrClass

-- | Match `#[PhpursExport('name')]` or `#[Export('name')]` (with optional
-- | leading `\`), requiring `(` after the attribute name so unrelated
-- | attributes such as `#[ExportHelper('x')]` cannot false-match.
parseExportAttr :: String -> Maybe String
parseExportAttr raw =
  let
    lower = String.toLower raw
    unqualified = fromMaybe lower (String.stripPrefix (Pattern "\\") lower)
    afterName = case String.stripPrefix (Pattern exportAttrLower) unqualified of
      Just rest -> Just rest
      Nothing -> String.stripPrefix (Pattern "export") unqualified
  in
    case afterName of
      Just rest | CU.take 1 (String.trim rest) == "(" -> extractFirstQuoted raw
      _ -> Nothing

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
