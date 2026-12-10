-- | Direct PHP lowering for stable Schwartzian `sortWith`/`sortBy`, direct
-- | primitive `sort`/`sortBy`, and $O(N)$ hash-based `nub`/`nubBy` over
-- | primitive `Int` and `String` arrays.
module Phpurs.CodeGen.Loops.ArrayLoops.SortNub
  ( NubKind(..)
  , SortSpec
  , SortWithSpec
  , lowerNub
  , lowerSortDirect
  , lowerSortWith
  , lowerSortWithSpec
  , matchCompareNubKind
  , matchCompareSortSpec
  , matchCompareSortWithSpec
  , matchOrdNubKind
  , matchOrdSortFlag
  ) where

import Prelude

import Data.Map as Map
import Data.Maybe (Maybe(..))
import Data.Tuple (Tuple(..))
import Phpurs.CodeGen.Context (TranslationContext, TranslationResult, valueContext)
import Phpurs.CodeGen.Expr.Support (Translate, translateValue)
import Phpurs.CodeGen.Loops.ArrayLoops.Support (incStmt, normalizeIterableStmt, pushStmt)
import Phpurs.CodeGen.Loops.Common
  ( OneArgAbs
  , countTcoLevel
  , flattenAnyCall
  , isLocalTco
  , isQualified
  , matchOneArgAbs
  , matchTwoArgAbs
  , peelTco
  )
import Phpurs.PhpAst (PhpExpr(..))
import PureScript.Backend.Optimizer.Codegen.Tco (TcoExpr)
import PureScript.Backend.Optimizer.CoreFn (Ident(..), Literal(..), ModuleName(..), Qualified(..))
import PureScript.Backend.Optimizer.FreeVars (localId)
import PureScript.Backend.Optimizer.Syntax (BackendAccessor(..), BackendSyntax(..), Level)

type SortSpec = { fn :: String, flag :: String }

type SortWithSpec = { sortDir :: String, sortFlag :: String, keyAbs :: OneArgAbs }

matchOrdSortFlag :: TcoExpr -> Maybe String
matchOrdSortFlag expr
  | isQualified "Data.Ord" "ordInt" expr = Just "\\SORT_REGULAR"
  | isQualified "Data.Ord" "ordBoolean" expr = Just "\\SORT_REGULAR"
  | isQualified "Data.Ord" "ordString" expr = Just "\\SORT_STRING"
  | isQualified "Data.Ord" "ordChar" expr = Just "\\SORT_STRING"
  | otherwise = Nothing

matchCompareSortSpec :: TcoExpr -> Maybe SortSpec
matchCompareSortSpec expr = case matchDirectCompareFlag expr of
  Just flag -> Just { fn: "\\sort", flag }
  Nothing -> case matchTwoArgAbs expr of
    Just { p1Lvl, p2Lvl, body } -> case matchComparePair body of
      Just { flag, left, right } ->
        if isLocalTco p1Lvl left && isLocalTco p2Lvl right then Just { fn: "\\sort", flag }
        else if isLocalTco p2Lvl left && isLocalTco p1Lvl right then Just { fn: "\\rsort", flag }
        else Nothing
      Nothing -> Nothing
    Nothing -> Nothing

-- | Match `sortBy (\a b -> compare (f a) (f b))` or descending
-- | `sortBy (\a b -> compare (f b) (f a))` for a pure primitive key projection `f`.
matchCompareSortWithSpec :: TcoExpr -> Maybe SortWithSpec
matchCompareSortWithSpec expr = do
  { p1Id, p1Lvl, p2Id, p2Lvl, body } <- matchTwoArgAbs expr
  { flag, left, right } <- matchComparePair body
  if isPureKeyExpr left && isPureKeyExpr right then
    if
      countTcoLevel p2Lvl left == 0
        && countTcoLevel p1Lvl right == 0
        && countTcoLevel p1Lvl left > 0
        && sameKeyShape p1Lvl p2Lvl left right then
      Just { sortDir: "\\SORT_ASC", sortFlag: flag, keyAbs: { pId: p1Id, pLvl: p1Lvl, body: left } }
    else if
      countTcoLevel p1Lvl left == 0
        && countTcoLevel p2Lvl right == 0
        && countTcoLevel p2Lvl left > 0
        && sameKeyShape p2Lvl p1Lvl left right then
      Just
        { sortDir: "\\SORT_DESC", sortFlag: flag, keyAbs: { pId: p2Id, pLvl: p2Lvl, body: left } }
    else Nothing
  else Nothing

matchComparePair :: TcoExpr -> Maybe { flag :: String, left :: TcoExpr, right :: TcoExpr }
matchComparePair body = case flattenAnyCall body of
  Tuple head [ a, b ] | Just flag <- matchDirectCompareFlag head ->
    Just { flag, left: a, right: b }
  Tuple head [ lt, eq, gt, a, b ]
    | isOrderingTriple lt eq gt, Just flag <- matchOrdImplFlag head ->
        Just { flag, left: a, right: b }
  _ -> Nothing

isPureKeyExpr :: TcoExpr -> Boolean
isPureKeyExpr e = case peelTco e of
  Local _ _ -> true
  Lit (LitInt _) -> true
  Lit (LitString _) -> true
  Lit (LitChar _) -> true
  Lit (LitBoolean _) -> true
  Accessor base (GetProp _) -> isPureKeyExpr base
  Accessor base (GetCtorField _ _ _ _ _ _) -> isPureKeyExpr base
  _ -> false

sameKeyShape :: Level -> Level -> TcoExpr -> TcoExpr -> Boolean
sameKeyShape l1 l2 e1 e2 = case peelTco e1, peelTco e2 of
  Local _ a, Local _ b -> (a == l1 && b == l2) || (a /= l1 && b /= l2 && a == b)
  Lit (LitInt a), Lit (LitInt b) -> a == b
  Lit (LitString a), Lit (LitString b) -> a == b
  Lit (LitChar a), Lit (LitChar b) -> a == b
  Lit (LitBoolean a), Lit (LitBoolean b) -> a == b
  Accessor b1 (GetProp p1), Accessor b2 (GetProp p2) -> p1 == p2 && sameKeyShape l1 l2 b1 b2
  Accessor b1 (GetCtorField _ _ _ _ _ i1), Accessor b2 (GetCtorField _ _ _ _ _ i2) ->
    i1 == i2 && sameKeyShape l1 l2 b1 b2
  _, _ -> false

matchDirectCompareFlag :: TcoExpr -> Maybe String
matchDirectCompareFlag expr = case peelTco expr of
  Accessor dict (GetProp "compare") -> matchOrdSortFlag dict
  _ -> case flattenAnyCall expr of
    Tuple head [ lt, eq, gt ] | isOrderingTriple lt eq gt -> matchOrdImplFlag head
    _ -> Nothing

matchOrdImplFlag :: TcoExpr -> Maybe String
matchOrdImplFlag head
  | isQualified "Data.Ord" "ordIntImpl" head = Just "\\SORT_REGULAR"
  | isQualified "Data.Ord" "ordBooleanImpl" head = Just "\\SORT_REGULAR"
  | isQualified "Data.Ord" "ordStringImpl" head = Just "\\SORT_STRING"
  | isQualified "Data.Ord" "ordCharImpl" head = Just "\\SORT_STRING"
  | otherwise = Nothing

isOrderingTriple :: TcoExpr -> TcoExpr -> TcoExpr -> Boolean
isOrderingTriple lt eq gt =
  isCtor "Data.Ordering" "LT" lt
    && isCtor "Data.Ordering" "EQ" eq
    && isCtor "Data.Ordering" "GT" gt
  where
  isCtor modName ctorName e = case peelTco e of
    Var (Qualified (Just (ModuleName m)) (Ident n)) -> m == modName && n == ctorName
    CtorSaturated (Qualified (Just (ModuleName m)) (Ident n)) _ _ _ [] ->
      m == modName && n == ctorName
    _ -> false

lowerSortDirect
  :: Translate -> TranslationContext -> Int -> SortSpec -> TcoExpr -> TranslationResult
lowerSortDirect translate ctx nextId spec xs =
  let
    resXs = translateValue translate ctx nextId xs
    baseId = resXs.nextId
    outVar = "__as_out_" <> show baseId
  in
    { stmts:
        resXs.stmts <>
          [ PhpAssign outVar resXs.expr
          , PhpIf (PhpBinOp ">" (PhpNamedCall "\\count" [ PhpVar outVar ]) (PhpInt 1))
              [ PhpNamedCall spec.fn [ PhpVar outVar, PhpRaw spec.flag ] ]
              []
          ]
    , expr: PhpVar outVar
    , nextId: baseId + 1
    }

data NubKind = NubInt | NubString

matchOrdNubKind :: TcoExpr -> Maybe NubKind
matchOrdNubKind expr
  | isQualified "Data.Ord" "ordInt" expr = Just NubInt
  | isQualified "Data.Ord" "ordString" expr = Just NubString
  | otherwise = Nothing

matchCompareNubKind :: TcoExpr -> Maybe NubKind
matchCompareNubKind expr = case peelTco expr of
  Accessor dict (GetProp "compare") -> matchOrdNubKind dict
  _ -> case flattenAnyCall expr of
    Tuple head [ lt, eq, gt ] | isOrderingTriple lt eq gt ->
      if isQualified "Data.Ord" "ordIntImpl" head then Just NubInt
      else if isQualified "Data.Ord" "ordStringImpl" head then Just NubString
      else Nothing
    _ -> Nothing

lowerSortWith
  :: Translate -> TranslationContext -> Int -> String -> TcoExpr -> TcoExpr -> TranslationResult
lowerSortWith translate ctx nextId sortFlag keyFn xs =
  lowerSortWithCore translate ctx nextId "\\SORT_ASC" sortFlag (buildSortKeys keyFn) xs

lowerSortWithSpec
  :: Translate -> TranslationContext -> Int -> SortWithSpec -> TcoExpr -> TranslationResult
lowerSortWithSpec translate ctx nextId spec xs =
  lowerSortWithCore translate ctx nextId spec.sortDir spec.sortFlag
    (\tr c b o k ix i -> buildInlineSortKeys tr c b o k ix i spec.keyAbs)
    xs

lowerSortWithCore
  :: Translate
  -> TranslationContext
  -> Int
  -> String
  -> String
  -> ( Translate
       -> TranslationContext
       -> Int
       -> String
       -> String
       -> String
       -> String
       -> { pre :: Array PhpExpr, loopBody :: Array PhpExpr, nextId :: Int }
     )
  -> TcoExpr
  -> TranslationResult
lowerSortWithCore translate ctx nextId sortDir sortFlag mkKeys xs =
  let
    resXs = translateValue translate ctx nextId xs
    baseId = resXs.nextId
    outVar = "__sw_out_" <> show baseId
    lenVar = "__sw_len_" <> show baseId
    keysVar = "__sw_keys_" <> show baseId
    idxVar = "__sw_idx_" <> show baseId
    iVar = "__sw_i_" <> show baseId
    keyBuild = mkKeys translate ctx baseId outVar keysVar idxVar iVar
    msArgs =
      if sortDir == "\\SORT_ASC" then
        [ PhpVar keysVar, PhpRaw sortFlag, PhpVar idxVar, PhpRaw "\\SORT_ASC", PhpVar outVar ]
      else
        [ PhpVar keysVar
        , PhpRaw sortDir
        , PhpRaw sortFlag
        , PhpVar idxVar
        , PhpRaw "\\SORT_ASC"
        , PhpVar outVar
        ]
  in
    { stmts:
        resXs.stmts <> keyBuild.pre <>
          [ PhpAssign outVar resXs.expr
          , PhpAssign lenVar (PhpNamedCall "\\count" [ PhpVar outVar ])
          , PhpIf (PhpBinOp ">" (PhpVar lenVar) (PhpInt 1))
              [ PhpAssign keysVar (PhpArray [])
              , PhpAssign idxVar (PhpArray [])
              , PhpAssign iVar (PhpInt 0)
              , PhpWhile (PhpBinOp "<" (PhpVar iVar) (PhpVar lenVar)) keyBuild.loopBody
              , PhpNamedCall "\\array_multisort" msArgs
              ]
              []
          ]
    , expr: PhpVar outVar
    , nextId: keyBuild.nextId
    }

buildSortKeys
  :: TcoExpr
  -> Translate
  -> TranslationContext
  -> Int
  -> String
  -> String
  -> String
  -> String
  -> { pre :: Array PhpExpr, loopBody :: Array PhpExpr, nextId :: Int }
buildSortKeys keyFn translate ctx baseId outVar keysVar idxVar iVar = case matchOneArgAbs keyFn of
  Just abs1 -> buildInlineSortKeys translate ctx baseId outVar keysVar idxVar iVar abs1
  Nothing ->
    let
      resFn = translateValue translate ctx (baseId + 1) keyFn
      fnVar = "__sw_fn_" <> show resFn.nextId
    in
      { pre: resFn.stmts <> [ PhpAssign fnVar resFn.expr ]
      , loopBody:
          [ pushStmt keysVar
              (PhpCall (PhpVar fnVar) [ PhpArrayIndex (PhpVar outVar) (PhpVar iVar) ])
          , pushStmt idxVar (PhpVar iVar)
          , incStmt iVar
          ]
      , nextId: resFn.nextId + 1
      }

buildInlineSortKeys
  :: Translate
  -> TranslationContext
  -> Int
  -> String
  -> String
  -> String
  -> String
  -> OneArgAbs
  -> { pre :: Array PhpExpr, loopBody :: Array PhpExpr, nextId :: Int }
buildInlineSortKeys translate ctx baseId outVar keysVar idxVar iVar abs1 =
  let
    oldX = localId abs1.pId abs1.pLvl
    xVar = oldX <> "_" <> show (baseId + 1)
    bodyCtx = (valueContext ctx)
      { boundVars = Map.insert oldX xVar ctx.boundVars
      , scalarRecordVars = Map.delete oldX ctx.scalarRecordVars
      }
    resK = translateValue translate bodyCtx (baseId + 2) abs1.body
  in
    { pre: []
    , loopBody:
        [ PhpAssign xVar (PhpArrayIndex (PhpVar outVar) (PhpVar iVar)) ]
          <> resK.stmts
          <> [ pushStmt keysVar resK.expr, pushStmt idxVar (PhpVar iVar), incStmt iVar ]
    , nextId: resK.nextId
    }

lowerNub :: Translate -> TranslationContext -> Int -> NubKind -> TcoExpr -> TranslationResult
lowerNub translate ctx nextId nubKind xs =
  let
    resXs = translateValue translate ctx nextId xs
    baseId = resXs.nextId
    srcVar = "__nb_src_" <> show baseId
    lenVar = "__nb_len_" <> show baseId
    outVar = "__nb_out_" <> show baseId
    seenVar = "__nb_seen_" <> show baseId
    iVar = "__nb_i_" <> show baseId
    vVar = "__nb_v_" <> show baseId
    kVar = "__nb_k_" <> show baseId
    loopBody = case nubKind of
      NubInt ->
        [ PhpAssign vVar (PhpArrayIndex (PhpVar srcVar) (PhpVar iVar))
        , PhpIf (PhpRaw ("!isset($" <> seenVar <> "[$" <> vVar <> "])"))
            [ PhpAssignExpr (PhpRaw ("$" <> seenVar <> "[$" <> vVar <> "]")) (PhpBoolean true)
            , pushStmt outVar (PhpVar vVar)
            ]
            []
        , incStmt iVar
        ]
      NubString ->
        [ PhpAssign vVar (PhpArrayIndex (PhpVar srcVar) (PhpVar iVar))
        , PhpAssign kVar (PhpBinOp "." (PhpRaw "\"\\0\"") (PhpVar vVar))
        , PhpIf (PhpRaw ("!isset($" <> seenVar <> "[$" <> kVar <> "])"))
            [ PhpAssignExpr (PhpRaw ("$" <> seenVar <> "[$" <> kVar <> "]")) (PhpBoolean true)
            , pushStmt outVar (PhpVar vVar)
            ]
            []
        , incStmt iVar
        ]
  in
    { stmts:
        resXs.stmts <>
          [ PhpAssign srcVar resXs.expr
          , normalizeIterableStmt srcVar
          , PhpAssign lenVar (PhpNamedCall "\\count" [ PhpVar srcVar ])
          , PhpAssign outVar (PhpArray [])
          , PhpAssign seenVar (PhpArray [])
          , PhpAssign iVar (PhpInt 0)
          , PhpWhile (PhpBinOp "<" (PhpVar iVar) (PhpVar lenVar)) loopBody
          ]
    , expr: PhpVar outVar
    , nextId: baseId + 1
    }
