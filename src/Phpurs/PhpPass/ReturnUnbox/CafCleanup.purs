-- | Recognition and dead-code stripping of constant-field hoisted `new Cls(...)`
-- | static CAF sequences for `Phpurs.PhpPass.ReturnUnbox`.
module Phpurs.PhpPass.ReturnUnbox.CafCleanup
  ( collectConstNewCafs
  , stripDeadCafs
  ) where

import Prelude

import Data.Array as A
import Data.Foldable (all, any, foldl)
import Data.Map (Map)
import Data.Map as Map
import Data.Maybe (Maybe(..))
import Data.Set (Set)
import Data.Set as Set
import Data.String as String
import Data.String.Pattern (Pattern(..))
import Data.Tuple (Tuple(..))
import Phpurs.PhpAst (PhpExpr(..))
import Phpurs.PhpAst.Traversal (children)
import Phpurs.PhpPass.ReturnUnbox.Support
  ( CafInfo
  , isEligibleNew
  , isTrivialConst
  , mentionsVarInExpr
  )

-- | Recognize constant `new Cls(c0, ..., ck)` CAF slots emitted by `HoistCafs`
-- | whose constructor arguments are all trivial pure constants.
collectConstNewCafs :: Array PhpExpr -> Map String CafInfo
collectConstNewCafs stmts =
  let
    raw = collectFromBlock stmts
    -- Keep only CAF variables whose ONLY assignments in the body are the CAF init itself
    -- (null init + PhpNew in the init guard).
    allAssignCounts = countAssigns stmts
  in
    Map.fromFoldable
      ( A.filter
          ( \(Tuple v _) -> case Map.lookup v allAssignCounts of
              Just n -> n <= 2
              Nothing -> false
          )
          raw
      )

collectFromBlock :: Array PhpExpr -> Array (Tuple String CafInfo)
collectFromBlock xs = go 0 []
  where
  len = A.length xs
  go i acc
    | i >= len = acc
    | otherwise = case A.index xs i of
        Just (PhpRaw s) | Just v <- parseStaticNull s ->
          case matchConstCafAt v xs i of
            Just { info, step } -> go (i + step) (A.snoc acc (Tuple v info))
            Nothing -> go (i + 1) acc
        Just (PhpIf _ t e) -> go (i + 1) (acc <> collectFromBlock t <> collectFromBlock e)
        Just (PhpWhile _ b) -> go (i + 1) (acc <> collectFromBlock b)
        Just (PhpSwitch _ cases def) ->
          let
            fromCases = A.concatMap (\c -> collectFromBlock c.stmts) cases
            fromDef = case def of
              Just d -> collectFromBlock d
              Nothing -> []
          in
            go (i + 1) (acc <> fromCases <> fromDef)
        _ -> go (i + 1) acc

matchConstCafAt :: String -> Array PhpExpr -> Int -> Maybe { info :: CafInfo, step :: Int }
matchConstCafAt v xs i = case A.index xs (i + 1), A.index xs (i + 2) of
  Just (PhpRaw s2),
  Just
    ( PhpIf (PhpUnaryOp "!" (PhpVar f))
        [ PhpAssign v2 (PhpNew cls args), PhpAssign f2 (PhpBoolean true) ]
        []
    )
    | Just fName <- parseStaticFalse s2
    , f == fName && f2 == fName && v2 == v
    , isEligibleNew cls args && all isTrivialConst args ->
        Just { info: { cls, args }, step: 3 }
  Just (PhpIf (PhpBinOp "===" (PhpVar v1) PhpNull) [ PhpAssign v2 (PhpNew cls args) ] []), _
    | v1 == v && v2 == v
    , isEligibleNew cls args && all isTrivialConst args ->
        Just { info: { cls, args }, step: 2 }
  _, _ -> Nothing

parseStaticNull :: String -> Maybe String
parseStaticNull s = do
  rest <- String.stripPrefix (Pattern "static $") s
  String.stripSuffix (Pattern " = null") rest

parseStaticFalse :: String -> Maybe String
parseStaticFalse s = do
  rest <- String.stripPrefix (Pattern "static $") s
  String.stripSuffix (Pattern " = false") rest

countAssigns :: Array PhpExpr -> Map String Int
countAssigns = foldl step Map.empty
  where
  step acc = case _ of
    PhpAssign v rhs ->
      let
        acc1 = Map.alter
          ( \mb -> Just case mb of
              Just n -> n + 1
              Nothing -> 1
          )
          v
          acc
      in
        step acc1 rhs
    PhpFunction _ _ _ _ -> acc
    PhpCompactFunction _ _ _ _ -> acc
    other -> foldl step acc (children other)

-- | Remove hoisted `static $__phpurs_caf_N` init sequences whose variable is no
-- | longer referenced after unboxing constant product returns.
stripDeadCafs :: Map String CafInfo -> Array PhpExpr -> Array PhpExpr
stripDeadCafs cafs stmts =
  if Map.isEmpty cafs then stmts
  else
    let
      deadVars = Set.fromFoldable
        ( A.filter (\v -> not (isReadOutsideCafInit v stmts))
            (Set.toUnfoldable (Map.keys cafs) :: Array String)
        )
    in
      if Set.isEmpty deadVars then stmts
      else stripBlock deadVars stmts

matchCafInitStep :: String -> Array PhpExpr -> Int -> Maybe Int
matchCafInitStep v xs i = case A.index xs (i + 1), A.index xs (i + 2) of
  Just (PhpRaw s2),
  Just
    ( PhpIf (PhpUnaryOp "!" (PhpVar f))
        [ PhpAssign v2 (PhpNew _ _), PhpAssign f2 (PhpBoolean true) ]
        []
    )
    | s2 == ("static $" <> f <> " = false") && v2 == v && f2 == f -> Just 3
  Just (PhpIf (PhpBinOp "===" (PhpVar v1) PhpNull) [ PhpAssign v2 (PhpNew _ _) ] []), _
    | v1 == v && v2 == v -> Just 2
  _, _ -> Nothing

isReadOutsideCafInit :: String -> Array PhpExpr -> Boolean
isReadOutsideCafInit v xs = go 0
  where
  len = A.length xs
  go i
    | i >= len = false
    | otherwise = case A.index xs i of
        Nothing -> false
        Just (PhpRaw s) | s == ("static $" <> v <> " = null") ->
          case matchCafInitStep v xs i of
            Just step -> go (i + step)
            Nothing -> go (i + 1)
        Just (PhpIf cond t e) ->
          mentionsVarInExpr v cond || isReadOutsideCafInit v t || isReadOutsideCafInit v e
            || go (i + 1)
        Just (PhpWhile cond b) ->
          mentionsVarInExpr v cond || isReadOutsideCafInit v b || go (i + 1)
        Just (PhpSwitch subj cases def) ->
          mentionsVarInExpr v subj
            || any (\c -> any (mentionsVarInExpr v) c.matchCases || isReadOutsideCafInit v c.stmts)
              cases
            ||
              ( case def of
                  Just d -> isReadOutsideCafInit v d
                  Nothing -> false
              )
            || go (i + 1)
        Just other -> mentionsVarInExpr v other || go (i + 1)

stripBlock :: Set String -> Array PhpExpr -> Array PhpExpr
stripBlock dead xs = go 0 []
  where
  len = A.length xs
  go i acc
    | i >= len = acc
    | otherwise = case A.index xs i of
        Nothing -> acc
        Just stmt@(PhpRaw s) -> case parseStaticNull s of
          Just v | Set.member v dead -> case matchCafInitStep v xs i of
            Just step -> go (i + step) acc
            Nothing -> go (i + 1) (A.snoc acc stmt)
          _ -> go (i + 1) (A.snoc acc stmt)
        Just (PhpIf cond t e) ->
          go (i + 1) (A.snoc acc (PhpIf cond (stripBlock dead t) (stripBlock dead e)))
        Just (PhpWhile cond b) ->
          go (i + 1) (A.snoc acc (PhpWhile cond (stripBlock dead b)))
        Just (PhpSwitch subj cases def) ->
          let
            cases' = map (\c -> c { stmts = stripBlock dead c.stmts }) cases
            def' = map (stripBlock dead) def
          in
            go (i + 1) (A.snoc acc (PhpSwitch subj cases' def'))
        Just other -> go (i + 1) (A.snoc acc other)
