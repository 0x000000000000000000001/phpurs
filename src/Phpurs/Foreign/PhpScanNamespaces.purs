-- | Extract unguarded external PHP namespaces referenced by an FFI file.
-- | Built-in single-segment globals, declared local namespaces, and namespaces
-- | guarded by `class_exists`/`interface_exists`/`trait_exists`/`function_exists`
-- | are excluded so optional integrations stay warning-free.
module Phpurs.Foreign.PhpScanNamespaces
  ( extractExternalNamespacesFromTokens
  ) where

import Prelude

import Data.Array as Array
import Data.List (List(..))
import Data.Map (Map)
import Data.Map as Map
import Data.Maybe (Maybe(..), fromMaybe)
import Data.Set (Set)
import Data.Set as Set
import Data.String as String
import Data.String.CodeUnits as CU
import Data.String.Pattern (Pattern(..), Replacement(..))
import Data.Tuple (Tuple(..))
import Phpurs.Foreign.PhpScanTokens (Tok, TokKind(..), findNextBraceOrSemi, toArrayRev)

type ScanState =
  { declared :: Set String
  , guarded :: Set String
  , useAliases :: Map String String
  , refs :: List String
  }

builtinRootNamespaces :: Set String
builtinRootNamespaces = Set.fromFoldable
  [ "bcmath", "dom", "pdo", "pgsql", "phpurs", "random", "sqlite", "uri" ]

guardCallNames :: Set String
guardCallNames = Set.fromFoldable
  [ "class_exists", "function_exists", "interface_exists", "trait_exists" ]

stripLeadingBackslash :: String -> String
stripLeadingBackslash s = fromMaybe s (String.stripPrefix (Pattern "\\") s)

-- | Read a contiguous `Foo\Bar\Baz` identifier sequence starting at `i`
-- | (optionally preceded by a leading `\`). Returns `(nextIndex, segments)`.
readQualified :: Array Tok -> Int -> Tuple Int (Array String)
readQualified toks startIdx =
  let
    idx0 = case Array.index toks startIdx of
      Just { kind: TokSym "\\" } -> startIdx + 1
      _ -> startIdx
  in
    go idx0 Nil
  where
  go i acc = case Array.index toks i of
    Just { kind: TokIdent name } ->
      case Array.index toks (i + 1) of
        Just { kind: TokSym "\\" } -> go (i + 2) (Cons name acc)
        _ -> Tuple (i + 1) (toArrayRev (Cons name acc))
    _ -> Tuple i (toArrayRev acc)

extractQuotedFqn :: String -> Maybe String
extractQuotedFqn raw =
  let
    n = CU.length raw
    first = CU.take 1 raw
    last = CU.takeRight 1 raw
  in
    if n >= 2 && (first == "'" || first == "\"") && first == last then
      let
        inner = CU.slice 1 (n - 1) raw
        unescaped = String.replaceAll (Pattern "\\\\") (Replacement "\\") inner
        clean = stripLeadingBackslash unescaped
      in
        if String.contains (Pattern "\\") clean then Just clean else Nothing
    else Nothing

resolveRelativeSegs :: Map String String -> Array String -> String
resolveRelativeSegs aliases segs = case Array.uncons segs of
  Just { head, tail } -> case Map.lookup (String.toLower head) aliases of
    Just target ->
      if Array.null tail then target
      else target <> "\\" <> String.joinWith "\\" tail
    Nothing -> String.joinWith "\\" segs
  Nothing -> ""

-- | Parse a guarded `class_exists(...)` / `function_exists(...)` call argument.
scanGuardArg
  :: (Int -> Int -> String)
  -> Array Tok
  -> Int
  -> Map String String
  -> Tuple Int (Maybe String)
scanGuardArg slice toks openParenIdx aliases =
  case Array.index toks (openParenIdx + 1) of
    Just { kind: TokOther, start, end } ->
      Tuple (openParenIdx + 2) (extractQuotedFqn (slice start end))
    Just { kind: TokSym "\\" } ->
      let
        Tuple nextIdx segs = readQualified toks (openParenIdx + 1)
      in
        Tuple nextIdx
          (if Array.length segs >= 2 then Just (String.joinWith "\\" segs) else Nothing)
    Just { kind: TokIdent first } ->
      let
        Tuple nextIdx segs = readQualified toks (openParenIdx + 1)
      in
        if Array.length segs >= 2 then
          Tuple nextIdx (Just (resolveRelativeSegs aliases segs))
        else
          Tuple nextIdx (Map.lookup (String.toLower first) aliases)
    _ -> Tuple (openParenIdx + 1) Nothing

-- | Scan a top-level `use` statement (excluding closure `use ($x)`).
scanUseStatement :: Array Tok -> Int -> ScanState -> Tuple Int ScanState
scanUseStatement toks idx0 st0 =
  let
    idx1 = case Array.index toks idx0 of
      Just { kind: TokIdent kw } | let l = String.toLower kw in l == "function" || l == "const" ->
        idx0 + 1
      _ -> idx0
    Tuple idx2 prefixSegs = readQualified toks idx1
  in
    case Array.index toks idx2 of
      Just { kind: TokSym "{" } -> scanGroupedUse toks (idx2 + 1) prefixSegs st0
      _ -> scanFlatUseItem toks idx1 st0

scanFlatUseItem :: Array Tok -> Int -> ScanState -> Tuple Int ScanState
scanFlatUseItem toks startIdx st0 =
  let
    Tuple idx1 segs = readQualified toks startIdx
    Tuple idx2 mbAlias = case Array.index toks idx1, Array.index toks (idx1 + 1) of
      Just { kind: TokIdent kw }, Just { kind: TokIdent alias } | String.toLower kw == "as" ->
        Tuple (idx1 + 2) (Just alias)
      _, _ -> Tuple idx1 Nothing
    st1 = recordUse segs mbAlias st0
  in
    case Array.index toks idx2 of
      Just { kind: TokSym "," } -> scanFlatUseItem toks (idx2 + 1) st1
      Just { kind: TokSym ";" } -> Tuple (idx2 + 1) st1
      _ -> Tuple idx2 st1

scanGroupedUse :: Array Tok -> Int -> Array String -> ScanState -> Tuple Int ScanState
scanGroupedUse toks startIdx prefixSegs st0 = go startIdx st0
  where
  go i st = case Array.index toks i of
    Nothing -> Tuple i st
    Just { kind: TokSym "}" } ->
      case Array.index toks (i + 1) of
        Just { kind: TokSym ";" } -> Tuple (i + 2) st
        _ -> Tuple (i + 1) st
    Just { kind: TokSym "," } -> go (i + 1) st
    Just { kind: TokIdent kw } | let l = String.toLower kw in l == "function" || l == "const" ->
      go (i + 1) st
    _ ->
      let
        Tuple idx1 subSegs = readQualified toks i
        Tuple idx2 mbAlias = case Array.index toks idx1, Array.index toks (idx1 + 1) of
          Just { kind: TokIdent kw }, Just { kind: TokIdent alias } | String.toLower kw == "as" ->
            Tuple (idx1 + 2) (Just alias)
          _, _ -> Tuple idx1 Nothing
      in
        if idx2 <= i then go (i + 1) st
        else go idx2 (recordUse (prefixSegs <> subSegs) mbAlias st)

recordUse :: Array String -> Maybe String -> ScanState -> ScanState
recordUse segs mbAlias st =
  if Array.length segs < 2 then st
  else
    let
      fqn = String.joinWith "\\" segs
      alias = fromMaybe (fromMaybe "" (Array.last segs)) mbAlias
      aliases' =
        if alias == "" then st.useAliases
        else Map.insert (String.toLower alias) fqn st.useAliases
    in
      st { useAliases = aliases', refs = Cons fqn st.refs }

isGuardedFqn :: Set String -> String -> Boolean
isGuardedFqn guarded fqn =
  let
    lower = String.toLower fqn
    segs = String.split (Pattern "\\") lower
    parent =
      if Array.length segs >= 2 then
        String.joinWith "\\" (Array.dropEnd 1 segs)
      else ""
  in
    Set.member lower guarded || (parent /= "" && Set.member parent guarded)

isDeclaredLocal :: Set String -> String -> Boolean
isDeclaredLocal declared fqn =
  let
    lower = String.toLower fqn
  in
    Array.any
      (\ns -> lower == ns || isJust (String.stripPrefix (Pattern (ns <> "\\")) lower))
      (Array.fromFoldable declared)
  where
  isJust (Just _) = true
  isJust Nothing = false

isBuiltinNamespace :: String -> Boolean
isBuiltinNamespace fqn = case Array.head (String.split (Pattern "\\") (String.toLower fqn)) of
  Just root -> Set.member root builtinRootNamespaces
  Nothing -> false

-- | Scan a tokenized PHP file and return deduplicated external multi-segment
-- | FQNs (`Vendor\Pkg\Symbol`) that are not guarded by `*_exists`.
extractExternalNamespacesFromTokens :: (Int -> Int -> String) -> Array Tok -> Array String
extractExternalNamespacesFromTokens slice toks =
  let
    initSt = { declared: Set.empty, guarded: Set.empty, useAliases: Map.empty, refs: Nil }
    finalSt = scanLoop slice toks 0 0 initSt
    rawRefs = Array.nub (toArrayRev finalSt.refs)
  in
    Array.filter
      ( \fqn ->
          not (isBuiltinNamespace fqn)
            && not (isDeclaredLocal finalSt.declared fqn)
            && not (isGuardedFqn finalSt.guarded fqn)
      )
      rawRefs

scanLoop :: (Int -> Int -> String) -> Array Tok -> Int -> Int -> ScanState -> ScanState
scanLoop slice toks i depth st = case Array.index toks i of
  Nothing -> st
  Just tok -> case tok.kind of
    TokSym "{" -> scanLoop slice toks (i + 1) (depth + 1) st
    TokSym "}" -> scanLoop slice toks (i + 1) (max 0 (depth - 1)) st
    TokIdent kw | String.toLower kw == "namespace" && depth == 0 ->
      scanNamespaceDecl slice toks (i + 1) depth st
    TokIdent kw | String.toLower kw == "use" && depth <= 1 ->
      case Array.index toks (i + 1) of
        Just { kind: TokSym "(" } -> scanLoop slice toks (i + 2) depth st
        _ ->
          let
            Tuple nextIdx st' = scanUseStatement toks (i + 1) st
          in
            scanLoop slice toks nextIdx depth st'
    TokIdent fn | Set.member (String.toLower fn) guardCallNames ->
      case Array.index toks (i + 1) of
        Just { kind: TokSym "(" } ->
          let
            Tuple nextIdx mbGuard = scanGuardArg slice toks (i + 1) st.useAliases
            guarded' = case mbGuard of
              Just g -> Set.insert (String.toLower g) st.guarded
              Nothing -> st.guarded
          in
            scanLoop slice toks nextIdx depth (st { guarded = guarded' })
        _ -> scanLoop slice toks (i + 1) depth st
    TokSym "\\" ->
      case Array.index toks (i + 1), Array.index toks (i + 2) of
        Just { kind: TokIdent fn }, Just { kind: TokSym "(" }
          | Set.member (String.toLower fn) guardCallNames ->
              let
                Tuple nextIdx mbGuard = scanGuardArg slice toks (i + 2) st.useAliases
                guarded' = case mbGuard of
                  Just g -> Set.insert (String.toLower g) st.guarded
                  Nothing -> st.guarded
              in
                scanLoop slice toks nextIdx depth (st { guarded = guarded' })
        _, _ -> scanQualifiedRef slice toks i depth true st
    TokIdent _ ->
      case Array.index toks (i + 1) of
        Just symTok@{ kind: TokSym "\\" } | tok.end == symTok.start ->
          scanQualifiedRef slice toks i depth false st
        _ -> scanLoop slice toks (i + 1) depth st
    _ -> scanLoop slice toks (i + 1) depth st

scanNamespaceDecl :: (Int -> Int -> String) -> Array Tok -> Int -> Int -> ScanState -> ScanState
scanNamespaceDecl slice toks startIdx depth st =
  let
    Tuple nextIdx segs = readQualified toks startIdx
    declared' =
      if Array.null segs then st.declared
      else Set.insert (String.toLower (String.joinWith "\\" segs)) st.declared
  in
    case findNextBraceOrSemi toks nextIdx of
      Just (Tuple "{" braceIdx) -> scanLoop slice toks (braceIdx + 1) 1
        (st { declared = declared' })
      Just (Tuple ";" semiIdx) -> scanLoop slice toks (semiIdx + 1) depth
        (st { declared = declared' })
      _ -> scanLoop slice toks nextIdx depth (st { declared = declared' })

scanQualifiedRef
  :: (Int -> Int -> String) -> Array Tok -> Int -> Int -> Boolean -> ScanState -> ScanState
scanQualifiedRef slice toks startIdx depth isAbsolute st =
  let
    Tuple nextIdx segs = readQualified toks startIdx
    fqn =
      if isAbsolute then String.joinWith "\\" segs
      else resolveRelativeSegs st.useAliases segs
    st' =
      if Array.length segs >= 2 then st { refs = Cons fqn st.refs }
      else st
  in
    scanLoop slice toks (max (startIdx + 1) nextIdx) depth st'
