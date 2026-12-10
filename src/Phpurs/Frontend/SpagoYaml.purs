-- | Extract warning filters and extra package paths from spago.yaml.
module Phpurs.Frontend.SpagoYaml
  ( parseYamlCensorWarnings
  , parseYamlExtraPaths
  ) where

import Prelude

import Data.Array as Array
import Data.Foldable (foldl)
import Data.List (List(..))
import Data.List as List
import Data.Map (Map)
import Data.Map as Map
import Data.Maybe (Maybe(..), fromMaybe)
import Data.String as String
import Data.String.CodeUnits as SCU
import Data.String.Pattern (Pattern(..))

type CensorState =
  { pkgIndent :: Maybe Int
  , pkgChildIndent :: Maybe Int
  , buildIndent :: Maybe Int
  , buildChildIndent :: Maybe Int
  , censorIndent :: Maybe Int
  , revOut :: List String
  }

type ExtraState =
  { wsIndent :: Maybe Int
  , wsChildIndent :: Maybe Int
  , extraIndent :: Maybe Int
  , pkgIndent :: Maybe Int
  , curPkg :: Maybe String
  , out :: Map String String
  }

-- | Extract `package.build.censorProjectWarnings` entries from `spago.yaml`.
-- | Supports block lists, inline `[A, B]` lists, `"all"`, `"none"`, and `#` comments.
parseYamlCensorWarnings :: String -> Array String
parseYamlCensorWarnings content =
  let
    initState =
      { pkgIndent: Nothing
      , pkgChildIndent: Nothing
      , buildIndent: Nothing
      , buildChildIndent: Nothing
      , censorIndent: Nothing
      , revOut: Nil
      }
    final = foldl stepCensor initState (String.split (Pattern "\n") content)
  in
    Array.fromFoldable (List.reverse final.revOut)

stepCensor :: CensorState -> String -> CensorState
stepCensor st rawLine =
  let
    clean = stripInlineComment (stripCarriage rawLine)
    trimmed = String.trim clean
    indent = leadingSpaces clean
  in
    if trimmed == "" then st
    else case st.censorIndent of
      Just ci | indent >= ci && SCU.take 2 trimmed == "- " ->
        let
          code = unquoteYaml (String.trim (SCU.drop 2 trimmed))
        in
          if code /= "" then st { revOut = Cons code st.revOut } else st
      _ -> stepCensorMapping indent trimmed (popCensorState indent st)

popCensorState :: Int -> CensorState -> CensorState
popCensorState indent st = case st.pkgIndent of
  Just pi | indent <= pi ->
    st
      { pkgIndent = Nothing
      , pkgChildIndent = Nothing
      , buildIndent = Nothing
      , buildChildIndent = Nothing
      , censorIndent = Nothing
      }
  _ -> case st.buildIndent of
    Just bi | indent <= bi ->
      st { buildIndent = Nothing, buildChildIndent = Nothing, censorIndent = Nothing }
    _ -> case st.censorIndent of
      Just ci | indent <= ci -> st { censorIndent = Nothing }
      _ -> st

stepCensorMapping :: Int -> String -> CensorState -> CensorState
stepCensorMapping indent trimmed st = case splitKeyValue trimmed of
  Nothing -> st
  Just { key, value } -> case st.pkgIndent of
    Nothing ->
      if indent == 0 && key == "package" && value == "" then st { pkgIndent = Just 0 }
      else st
    Just _ -> case st.buildIndent of
      Nothing ->
        let
          childIndent = fromMaybe indent st.pkgChildIndent
          st1 = st { pkgChildIndent = Just childIndent }
        in
          if indent == childIndent && key == "build" && value == "" then
            st1 { buildIndent = Just indent }
          else st1
      Just _ ->
        let
          childIndent = fromMaybe indent st.buildChildIndent
          st1 = st { buildChildIndent = Just childIndent }
        in
          if indent == childIndent && key == "censorProjectWarnings" then
            if value == "" then st1 { censorIndent = Just indent }
            else
              let
                items = parseInlineCensorValue value
              in
                st1 { censorIndent = Nothing, revOut = foldl (flip Cons) st1.revOut items }
          else st1

parseInlineCensorValue :: String -> Array String
parseInlineCensorValue rawVal =
  let
    n = SCU.length rawVal
  in
    if n >= 2 && SCU.take 1 rawVal == "[" && SCU.takeRight 1 rawVal == "]" then
      let
        inner = SCU.slice 1 (n - 1) rawVal
      in
        Array.filter (_ /= "")
          (map (unquoteYaml <<< String.trim) (String.split (Pattern ",") inner))
    else
      let
        val = unquoteYaml rawVal
      in
        if val == "" || val == "none" then [] else [ val ]

-- | Extract `workspace.extraPackages.<name>.path` local overrides from `spago.yaml`.
parseYamlExtraPaths :: String -> Map String String
parseYamlExtraPaths content =
  let
    initState =
      { wsIndent: Nothing
      , wsChildIndent: Nothing
      , extraIndent: Nothing
      , pkgIndent: Nothing
      , curPkg: Nothing
      , out: Map.empty
      }
  in
    (foldl stepExtra initState (String.split (Pattern "\n") content)).out

stepExtra :: ExtraState -> String -> ExtraState
stepExtra st rawLine =
  let
    clean = stripInlineComment (stripCarriage rawLine)
    trimmed = String.trim clean
    indent = leadingSpaces clean
  in
    if trimmed == "" then st
    else stepExtraMapping indent trimmed (popExtraState indent st)

popExtraState :: Int -> ExtraState -> ExtraState
popExtraState indent st = case st.wsIndent of
  Just wi | indent <= wi ->
    st
      { wsIndent = Nothing
      , wsChildIndent = Nothing
      , extraIndent = Nothing
      , pkgIndent = Nothing
      , curPkg = Nothing
      }
  _ -> case st.extraIndent of
    Just ei | indent <= ei ->
      st { extraIndent = Nothing, pkgIndent = Nothing, curPkg = Nothing }
    _ -> case st.pkgIndent of
      Just pi | indent <= pi -> st { pkgIndent = Nothing, curPkg = Nothing }
      _ -> st

stepExtraMapping :: Int -> String -> ExtraState -> ExtraState
stepExtraMapping indent trimmed st = case splitKeyValue trimmed of
  Nothing -> st
  Just { key, value } -> case st.wsIndent of
    Nothing ->
      if indent == 0 && key == "workspace" && value == "" then st { wsIndent = Just 0 }
      else st
    Just _ -> case st.extraIndent of
      Nothing ->
        let
          childIndent = fromMaybe indent st.wsChildIndent
          st1 = st { wsChildIndent = Just childIndent }
        in
          if indent == childIndent && key == "extraPackages" && value == "" then
            st1 { extraIndent = Just indent }
          else st1
      Just _ -> case st.curPkg of
        Nothing ->
          if value == "" && key /= "" then st { pkgIndent = Just indent, curPkg = Just key }
          else st
        Just pkg ->
          if key == "path" then
            let
              val = unquoteYaml value
            in
              if val /= "" then st { out = Map.insert pkg val st.out } else st
          else st

splitKeyValue :: String -> Maybe { key :: String, value :: String }
splitKeyValue trimmed = case String.indexOf (Pattern ":") trimmed of
  Nothing -> Nothing
  Just idx ->
    let
      after = SCU.slice (idx + 1) (idx + 2) trimmed
      isMapping = after == "" || after == " " || after == "\t"
    in
      if not isMapping then Nothing
      else
        Just
          { key: unquoteYaml (String.trim (SCU.take idx trimmed))
          , value: String.trim (SCU.drop (idx + 1) trimmed)
          }

stripInlineComment :: String -> String
stripInlineComment s = go 0 0 false true
  where
  n = SCU.length s

  go :: Int -> Int -> Boolean -> Boolean -> String
  go i quote escaped prevSpace =
    if i >= n then s
    else
      let
        ch = SCU.slice i (i + 1) s
      in
        if quote == 0 then
          if ch == "#" && prevSpace then SCU.take i s
          else if ch == "'" then go (i + 1) 1 false false
          else if ch == "\"" then go (i + 1) 2 false false
          else go (i + 1) 0 false (ch == " " || ch == "\t")
        else if quote == 1 then
          if ch == "'" then go (i + 1) 0 false false
          else go (i + 1) 1 false false
        else if escaped then go (i + 1) 2 false false
        else if ch == "\\" then go (i + 1) 2 true false
        else if ch == "\"" then go (i + 1) 0 false false
        else go (i + 1) 2 false false

leadingSpaces :: String -> Int
leadingSpaces s = go 0
  where
  n = SCU.length s
  go i =
    if i >= n then i
    else if SCU.slice i (i + 1) s == " " then go (i + 1)
    else i

stripCarriage :: String -> String
stripCarriage s =
  if SCU.takeRight 1 s == "\r" then SCU.dropRight 1 s else s

unquoteYaml :: String -> String
unquoteYaml s =
  let
    n = SCU.length s
    first = SCU.take 1 s
    lastCh = SCU.takeRight 1 s
  in
    if n >= 2 && ((first == "\"" && lastCh == "\"") || (first == "'" && lastCh == "'")) then
      SCU.slice 1 (n - 1) s
    else s
