-- | Direct PHP lowering for primitive `Data.Array.sort`/`sortBy` and stable
-- | Schwartzian `sortWith`/`sortBy` key projections via `\sort`, `\rsort`, and
-- | `\array_multisort`.
module Phpurs.CodeGen.Loops.ArrayLoops.Sort
  ( isOrderingToIntFn
  , lowerSortDirect
  , lowerSortWith
  , lowerSortWithSpec
  , matchCompareSortSpec
  , matchCompareSortWithSpec
  , matchOrdSortFlag
  ) where

import Prelude

import Data.Array as A
import Data.Array.NonEmpty as NEA
import Data.Maybe (Maybe(..))
import Data.Tuple (Tuple(..))
import Phpurs.CodeGen.Context (TranslationContext, TranslationResult, valueContext)
import Phpurs.CodeGen.Expr.Support (Translate, translateValue)
import Phpurs.CodeGen.Loops.ArrayLoops.Support (isOrderingTriple)
import Phpurs.CodeGen.Loops.Common
  ( OneArgAbs
  , bindLoopVar
  , countTcoLevel
  , flattenAnyCall
  , incStmt
  , isCtorTag
  , isLocalTco
  , isQualified
  , matchOneArgAbs
  , matchTwoArgAbs
  , peelTco
  , pushStmt
  )
import Phpurs.PhpAst (PhpExpr(..))
import PureScript.Backend.Optimizer.Codegen.Tco (TcoExpr)
import PureScript.Backend.Optimizer.CoreFn (Literal(..))
import PureScript.Backend.Optimizer.FreeVars (localId)
import PureScript.Backend.Optimizer.Syntax (BackendAccessor(..), BackendSyntax(..), Level, Pair(..))

type SortSpec = { fn :: String, flag :: String }

type SortWithSpec = { sortDir :: String, sortFlag :: String, keyAbs :: OneArgAbs }

type SortKeyVars =
  { baseId :: Int
  , outVar :: String
  , keysVar :: String
  , idxVar :: String
  , iVar :: String
  }

-- | Map primitive `Data.Ord` dictionaries (or their `*Impl` functions) to PHP
-- | sort flags. `ordString`/`ordChar` MUST use `\SORT_STRING` (not `\SORT_REGULAR`,
-- | which compares numeric strings numerically in PHP), and `ordNumber` is
-- | intentionally excluded for NaN/float ordering safety.
matchOrdSortFlagSuffix :: String -> TcoExpr -> Maybe String
matchOrdSortFlagSuffix suffix expr
  | isQualified "Data.Ord" ("ordInt" <> suffix) expr = Just "\\SORT_REGULAR"
  | isQualified "Data.Ord" ("ordBoolean" <> suffix) expr = Just "\\SORT_REGULAR"
  | isQualified "Data.Ord" ("ordString" <> suffix) expr = Just "\\SORT_STRING"
  | isQualified "Data.Ord" ("ordChar" <> suffix) expr = Just "\\SORT_STRING"
  | otherwise = Nothing

-- | Verify the second argument to `Data.Array.sortByImpl` is the standard
-- | `Ordering -> Int` converter (`GT -> 1`, `EQ -> 0`, `LT -> -1`).
isOrderingToIntFn :: TcoExpr -> Boolean
isOrderingToIntFn expr = case matchOneArgAbs expr of
  Nothing -> false
  Just { pLvl, body } -> case peelTco body of
    Branch pairs def | Fail _ <- peelTco def ->
      let
        arms = NEA.toArray pairs
        hasArm ctor n = A.any
          ( \(Pair c b) ->
              isCtorTag "Data.Ordering" ctor pLvl c && case peelTco b of
                Lit (LitInt k) -> k == n
                _ -> false
          )
          arms
      in
        A.length arms == 3 && hasArm "GT" 1 && hasArm "EQ" 0 && hasArm "LT" (-1)
    _ -> false

-- | Match a primitive `Data.Ord` dictionary safe for direct PHP sorting.
matchOrdSortFlag :: TcoExpr -> Maybe String
matchOrdSortFlag = matchOrdSortFlagSuffix ""

-- | Match direct ascending (`\sort`) or descending (`\rsort`) comparators for `sortBy`.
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
    | isOrderingTriple lt eq gt, Just flag <- matchOrdSortFlagSuffix "Impl" head ->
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
    Tuple head [ lt, eq, gt ] | isOrderingTriple lt eq gt -> matchOrdSortFlagSuffix "Impl" head
    _ -> Nothing

-- | Lower primitive `sort`/`sortBy` directly via PHP `\sort`/`\rsort`.
-- | Assigning `$out = $xs` preserves PHP COW (zero copy when uniquely owned,
-- | safe copy if aliased), and `count($out) > 1` skips trivial inputs.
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

-- | Lower `Data.Array.sortWith dict keyFn xs` via stable Schwartzian `\array_multisort`.
lowerSortWith
  :: Translate -> TranslationContext -> Int -> String -> TcoExpr -> TcoExpr -> TranslationResult
lowerSortWith translate ctx nextId sortFlag keyFn xs =
  lowerSortWithCore translate ctx nextId "\\SORT_ASC" sortFlag (buildSortKeys keyFn) xs

-- | Lower recognized key-projection `sortBy` calls (ascending or descending)
-- | via stable Schwartzian `\array_multisort`.
lowerSortWithSpec
  :: Translate -> TranslationContext -> Int -> SortWithSpec -> TcoExpr -> TranslationResult
lowerSortWithSpec translate ctx nextId spec xs =
  lowerSortWithCore translate ctx nextId spec.sortDir spec.sortFlag
    (\tr c vars -> buildInlineSortKeys tr c vars spec.keyAbs)
    xs

-- | Emit stable Schwartzian `\array_multisort`. The secondary `$idx` array is
-- | always sorted `\SORT_ASC` (even when primary keys sort `\SORT_DESC`) to
-- | preserve original order on equal keys, and `count($out) > 1` skips work on
-- | 0- and 1-element arrays.
lowerSortWithCore
  :: Translate
  -> TranslationContext
  -> Int
  -> String
  -> String
  -> ( Translate
       -> TranslationContext
       -> SortKeyVars
       -> { pre :: Array PhpExpr, loopBody :: Array PhpExpr, nextId :: Int }
     )
  -> TcoExpr
  -> TranslationResult
lowerSortWithCore translate ctx nextId sortDir sortFlag mkKeys xs =
  let
    resXs = translateValue translate ctx nextId xs
    baseId = resXs.nextId
    vars =
      { baseId
      , outVar: "__sw_out_" <> show baseId
      , keysVar: "__sw_keys_" <> show baseId
      , idxVar: "__sw_idx_" <> show baseId
      , iVar: "__sw_i_" <> show baseId
      }
    lenVar = "__sw_len_" <> show baseId
    keyBuild = mkKeys translate ctx vars
    msArgs =
      if sortDir == "\\SORT_ASC" then
        [ PhpVar vars.keysVar
        , PhpRaw sortFlag
        , PhpVar vars.idxVar
        , PhpRaw "\\SORT_ASC"
        , PhpVar vars.outVar
        ]
      else
        [ PhpVar vars.keysVar
        , PhpRaw sortDir
        , PhpRaw sortFlag
        , PhpVar vars.idxVar
        , PhpRaw "\\SORT_ASC"
        , PhpVar vars.outVar
        ]
  in
    { stmts:
        resXs.stmts <> keyBuild.pre <>
          [ PhpAssign vars.outVar resXs.expr
          , PhpAssign lenVar (PhpNamedCall "\\count" [ PhpVar vars.outVar ])
          , PhpIf (PhpBinOp ">" (PhpVar lenVar) (PhpInt 1))
              [ PhpAssign vars.keysVar (PhpArray [])
              , PhpAssign vars.idxVar (PhpArray [])
              , PhpAssign vars.iVar (PhpInt 0)
              , PhpWhile (PhpBinOp "<" (PhpVar vars.iVar) (PhpVar lenVar)) keyBuild.loopBody
              , PhpNamedCall "\\array_multisort" msArgs
              ]
              []
          ]
    , expr: PhpVar vars.outVar
    , nextId: keyBuild.nextId
    }

buildSortKeys
  :: TcoExpr
  -> Translate
  -> TranslationContext
  -> SortKeyVars
  -> { pre :: Array PhpExpr, loopBody :: Array PhpExpr, nextId :: Int }
buildSortKeys keyFn translate ctx vars = case matchOneArgAbs keyFn of
  Just abs1 -> buildInlineSortKeys translate ctx vars abs1
  Nothing ->
    let
      resFn = translateValue translate ctx (vars.baseId + 1) keyFn
      fnVar = "__sw_fn_" <> show resFn.nextId
    in
      { pre: resFn.stmts <> [ PhpAssign fnVar resFn.expr ]
      , loopBody:
          [ pushStmt vars.keysVar
              (PhpCall (PhpVar fnVar) [ PhpArrayIndex (PhpVar vars.outVar) (PhpVar vars.iVar) ])
          , pushStmt vars.idxVar (PhpVar vars.iVar)
          , incStmt vars.iVar
          ]
      , nextId: resFn.nextId + 1
      }

buildInlineSortKeys
  :: Translate
  -> TranslationContext
  -> SortKeyVars
  -> OneArgAbs
  -> { pre :: Array PhpExpr, loopBody :: Array PhpExpr, nextId :: Int }
buildInlineSortKeys translate ctx vars abs1 =
  let
    oldX = localId abs1.pId abs1.pLvl
    xVar = oldX <> "_" <> show (vars.baseId + 1)
    bodyCtx = bindLoopVar oldX xVar (valueContext ctx)
    resK = translateValue translate bodyCtx (vars.baseId + 2) abs1.body
  in
    { pre: []
    , loopBody:
        [ PhpAssign xVar (PhpArrayIndex (PhpVar vars.outVar) (PhpVar vars.iVar)) ]
          <> resK.stmts
          <>
            [ pushStmt vars.keysVar resK.expr
            , pushStmt vars.idxVar (PhpVar vars.iVar)
            , incStmt vars.iVar
            ]
    , nextId: resK.nextId
    }
