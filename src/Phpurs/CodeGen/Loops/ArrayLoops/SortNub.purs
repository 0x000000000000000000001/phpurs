-- | Direct PHP lowering for stable Schwartzian `sortWith` and $O(N)$ hash-based
-- | `nub`/`nubBy` over primitive `Int` and `String` arrays.
module Phpurs.CodeGen.Loops.ArrayLoops.SortNub
  ( NubKind(..)
  , lowerNub
  , lowerSortWith
  , matchCompareNubKind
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
import Phpurs.CodeGen.Loops.Common (flattenAnyCall, isQualified, matchOneArgAbs, peelTco)
import Phpurs.PhpAst (PhpExpr(..))
import PureScript.Backend.Optimizer.Codegen.Tco (TcoExpr)
import PureScript.Backend.Optimizer.CoreFn (Ident(..), ModuleName(..), Qualified(..))
import PureScript.Backend.Optimizer.FreeVars (localId)
import PureScript.Backend.Optimizer.Syntax (BackendAccessor(..), BackendSyntax(..))

matchOrdSortFlag :: TcoExpr -> Maybe String
matchOrdSortFlag expr
  | isQualified "Data.Ord" "ordInt" expr = Just "\\SORT_NUMERIC"
  | isQualified "Data.Ord" "ordString" expr = Just "\\SORT_STRING"
  | otherwise = Nothing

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
  where
  isCtor modName ctorName e = case peelTco e of
    Var (Qualified (Just (ModuleName m)) (Ident n)) -> m == modName && n == ctorName
    CtorSaturated (Qualified (Just (ModuleName m)) (Ident n)) _ _ _ [] ->
      m == modName && n == ctorName
    _ -> false
  isOrderingTriple lt eq gt =
    isCtor "Data.Ordering" "LT" lt
      && isCtor "Data.Ordering" "EQ" eq
      && isCtor "Data.Ordering" "GT" gt

lowerSortWith
  :: Translate -> TranslationContext -> Int -> String -> TcoExpr -> TcoExpr -> TranslationResult
lowerSortWith translate ctx nextId sortFlag keyFn xs =
  let
    resXs = translateValue translate ctx nextId xs
    baseId = resXs.nextId
    outVar = "__sw_out_" <> show baseId
    lenVar = "__sw_len_" <> show baseId
    keysVar = "__sw_keys_" <> show baseId
    idxVar = "__sw_idx_" <> show baseId
    iVar = "__sw_i_" <> show baseId
    keyBuild = buildSortKeys translate ctx baseId outVar keysVar idxVar iVar keyFn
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
              , PhpNamedCall "\\array_multisort"
                  [ PhpVar keysVar
                  , PhpRaw sortFlag
                  , PhpVar idxVar
                  , PhpRaw "\\SORT_ASC"
                  , PhpVar outVar
                  ]
              ]
              []
          ]
    , expr: PhpVar outVar
    , nextId: keyBuild.nextId
    }

buildSortKeys
  :: Translate
  -> TranslationContext
  -> Int
  -> String
  -> String
  -> String
  -> String
  -> TcoExpr
  -> { pre :: Array PhpExpr, loopBody :: Array PhpExpr, nextId :: Int }
buildSortKeys translate ctx baseId outVar keysVar idxVar iVar keyFn = case matchOneArgAbs keyFn of
  Just abs1 ->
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
