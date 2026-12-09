-- | Extract top-level PHP `function` and `const` declarations, attributes and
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
  , findMatchingBrace
  , findMatchingParen
  , findNextBraceOrSemi
  , findSym
  , isRootDepth
  , parseUseStmt
  , splitByComma
  , toArrayRev
  )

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

type ScanState =
  { nextI :: Int
  , depth :: Int
  , inBracketNs :: Boolean
  , pendingAttrs :: List PendingAttr
  , acc :: DeclAcc
  }

endAt :: Array Tok -> Int -> Int -> Int
endAt toks fallback idx = fromMaybe fallback (map _.end (Array.index toks idx))

stepTo :: Int -> Int -> Boolean -> DeclAcc -> ScanState
stepTo nextI depth inBracketNs acc = { nextI, depth, inBracketNs, pendingAttrs: Nil, acc }

handleDeclare :: Array Tok -> Int -> Tok -> Int -> Boolean -> DeclAcc -> ScanState
handleDeclare toks i tok depth inBracketNs acc =
  case findSym toks (i + 1) ";" of
    Just endIdx ->
      stepTo (endIdx + 1) depth inBracketNs
        ( acc
            { stripSpans = Cons { start: tok.start, end: endAt toks tok.end endIdx } acc.stripSpans
            }
        )
    Nothing -> stepTo (i + 1) depth inBracketNs acc

handleNamespace :: Array Tok -> Int -> Tok -> Int -> Boolean -> DeclAcc -> ScanState
handleNamespace toks i tok depth inBracketNs acc =
  case findNextBraceOrSemi toks (i + 1) of
    Just (Tuple ";" endIdx) ->
      stepTo (endIdx + 1) depth inBracketNs
        ( acc
            { stripSpans = Cons { start: tok.start, end: endAt toks tok.end endIdx } acc.stripSpans
            }
        )
    Just (Tuple "{" braceIdx) ->
      let
        withOpen = Cons { start: tok.start, end: endAt toks tok.end braceIdx } acc.stripSpans
        newSpans = case findMatchingBrace toks (braceIdx + 1) 1 >>= Array.index toks of
          Just ct -> Cons { start: ct.start, end: ct.end } withOpen
          Nothing -> withOpen
      in
        stepTo (braceIdx + 1) 1 true (acc { stripSpans = newSpans })
    _ -> stepTo (i + 1) depth inBracketNs acc

handleFuncDecl
  :: (Int -> Int -> String)
  -> Array Tok
  -> Int
  -> Int
  -> Boolean
  -> List PendingAttr
  -> DeclAcc
  -> ScanState
handleFuncDecl slice toks i depth inBracketNs pendingAttrs acc =
  case parseFunctionDecl slice toks (i + 1) (map _.raw (toArrayRev pendingAttrs)) of
    Just (Tuple nextI decl) ->
      stepTo nextI depth inBracketNs (acc { functions = Cons decl acc.functions })
    Nothing -> stepTo (i + 1) depth inBracketNs acc

handleIdentDecl
  :: (Int -> Int -> String)
  -> Array Tok
  -> Int
  -> Tok
  -> String
  -> Int
  -> Boolean
  -> List PendingAttr
  -> DeclAcc
  -> ScanState
handleIdentDecl slice toks i tok kw depth inBracketNs pendingAttrs acc =
  let
    lower = String.toLower kw
    atRoot = isRootDepth depth inBracketNs
  in
    if lower == "declare" && depth == 0 then
      handleDeclare toks i tok depth inBracketNs acc
    else if lower == "namespace" && depth == 0 then
      handleNamespace toks i tok depth inBracketNs acc
    else if lower == "use" && atRoot then
      let
        Tuple nextI aliases = parseUseStmt toks (i + 1)
      in
        stepTo nextI depth inBracketNs (acc { useAliases = Map.union aliases acc.useAliases })
    else if lower == "function" && atRoot then
      handleFuncDecl slice toks i depth inBracketNs pendingAttrs acc
    else if lower == "const" && atRoot then
      handleConstDecl toks i depth inBracketNs pendingAttrs acc
    else
      { nextI: i + 1
      , depth
      , inBracketNs
      , pendingAttrs: if atRoot then Nil else pendingAttrs
      , acc
      }

handleConstDecl :: Array Tok -> Int -> Int -> Boolean -> List PendingAttr -> DeclAcc -> ScanState
handleConstDecl toks i depth inBracketNs pendingAttrs acc =
  case parseConstDecl toks (i + 1) (map _.raw (toArrayRev pendingAttrs)) of
    Just (Tuple nextI decl) ->
      stepTo nextI depth inBracketNs
        ( acc
            { consts = Cons decl acc.consts
            , stripSpans = List.foldl (\s a -> Cons a.span s) acc.stripSpans
                (List.reverse pendingAttrs)
            }
        )
    Nothing -> stepTo (i + 1) depth inBracketNs acc

extractDecls :: (Int -> Int -> String) -> Array Tok -> Extracted
extractDecls slice toks =
  let
    initAcc = { stripSpans: Nil, useAliases: Map.empty, functions: Nil, consts: Nil }
    res = go 0 0 false Nil initAcc
  in
    { stripSpans: toArrayRev res.stripSpans
    , useAliases: res.useAliases
    , functions: toArrayRev res.functions
    , consts: toArrayRev res.consts
    }
  where
  n = Array.length toks
  go i depth inBracketNs pendingAttrs acc
    | i >= n = acc
    | otherwise = case Array.index toks i of
        Nothing -> acc
        Just tok -> case tok.kind of
          TokAttr raw | isRootDepth depth inBracketNs ->
            go (i + 1) depth inBracketNs
              (Cons { raw, span: { start: tok.start, end: tok.end } } pendingAttrs)
              acc
          TokIdent kw ->
            let
              st = handleIdentDecl slice toks i tok kw depth inBracketNs pendingAttrs acc
            in
              go st.nextI st.depth st.inBracketNs st.pendingAttrs st.acc
          TokSym "{" -> go (i + 1) (depth + 1) inBracketNs Nil acc
          TokSym "}" ->
            let
              d' = max 0 (depth - 1)
            in
              go (i + 1) d' (if d' == 0 then false else inBracketNs) Nil acc
          _ -> go (i + 1) depth inBracketNs
            (if isRootDepth depth inBracketNs then Nil else pendingAttrs)
            acc

parseFunctionDecl
  :: (Int -> Int -> String) -> Array Tok -> Int -> Array String -> Maybe (Tuple Int PhpFuncDecl)
parseFunctionDecl slice toks start attrs = do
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
  let params = map (parseParam slice) (splitByComma paramToks)
  Tuple bodyOpen returnType <- parseReturnType slice toks (closeParen + 1)
  bodyClose <- findMatchingBrace toks (bodyOpen + 1) 1
  let exportName = fromMaybe phpName (parseExportAttrs attrs)
  pure $ Tuple (bodyClose + 1)
    { phpName
    , exportName
    , params
    , returnType
    }

parseReturnType :: (Int -> Int -> String) -> Array Tok -> Int -> Maybe (Tuple Int String)
parseReturnType slice toks start = case Array.index toks start of
  Just { kind: TokSym ":" } -> do
    brace <- findSym toks (start + 1) "{"
    let s = fromMaybe 0 (map _.start (Array.index toks (start + 1)))
    let e = fromMaybe s (map _.start (Array.index toks brace))
    pure (Tuple brace (String.trim (slice s e)))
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
