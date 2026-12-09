-- | Direct PHP loop lowering and deforestation for pure `Array` traversals
-- | (`arrayMap`, `mapWithIndexArray`, `foldlArray`, `foldrArray`, `filterImpl`,
-- | `zipWithImpl`, `unzip`, `mapMaybe`, `anyImpl`, `allImpl`) and
-- | `Control.Semigroupoid.composeImpl` (including point-free pipeline fusion).
module Phpurs.CodeGen.Loops.ArrayLoops
  ( translateArrayLoopCall
  ) where

import Prelude

import Data.Array as Array
import Data.Array.NonEmpty as NEA
import Data.Foldable (foldl)
import Data.Map as Map
import Data.Maybe (Maybe(..))
import Data.Set as Set
import Data.Tuple (Tuple(..))
import Phpurs.CodeGen.Context (TranslationContext, TranslationResult, valueContext)
import Phpurs.CodeGen.Types (extractFuncType, getRetType)
import Phpurs.CodeGen.Expr.Support
  ( Translate
  , closureCaptures
  , totalUsagesOf
  , translateValue
  , translateValues
  )
import Phpurs.PhpAst (PhpExpr(..))
import PureScript.Backend.Optimizer.Codegen.Tco (TcoExpr(..), TcoRef(..), tcoAnalysisOf)
import PureScript.Backend.Optimizer.CoreFn
  ( Ident(..)
  , ModuleName(..)
  , Qualified(..)
  )
import PureScript.Backend.Optimizer.FreeVars (localId)
import PureScript.Backend.Optimizer.Syntax
  ( BackendAccessor(..)
  , BackendSyntax(..)
  , Level
  , Pair(..)
  )
import PureScript.Backend.Optimizer.Syntax as Syn

tupleClass :: String
tupleClass = "\\Data\\Tuple\\Data_Tuple_Tuple"

justClass :: String
justClass = "\\Data\\Maybe\\Data_Maybe_Just"

nothingClass :: String
nothingClass = "\\Data\\Maybe\\Data_Maybe_Nothing"

nothingInstance :: PhpExpr
nothingInstance = PhpRaw (nothingClass <> "::$instance")

leftClass :: String
leftClass = "\\Data\\Either\\Data_Either_Left"

rightClass :: String
rightClass = "\\Data\\Either\\Data_Either_Right"

consClass :: String
consClass = "\\Data\\List\\Types\\Data_List_Types_Cons"

nilClass :: String
nilClass = "\\Data\\List\\Types\\Data_List_Types_Nil"

nilInstance :: PhpExpr
nilInstance = PhpRaw (nilClass <> "::$instance")

pushStmt :: String -> PhpExpr -> PhpExpr
pushStmt outVar valExpr = PhpAssignExpr (PhpRaw ("$" <> outVar <> "[]")) valExpr

incStmt :: String -> PhpExpr
incStmt idxVar = PhpAssign idxVar (PhpBinOp "+" (PhpVar idxVar) (PhpInt 1))

decStmt :: String -> PhpExpr
decStmt idxVar = PhpAssign idxVar (PhpBinOp "-" (PhpVar idxVar) (PhpInt 1))

normalizeIterableStmt :: String -> PhpExpr
normalizeIterableStmt srcVar =
  PhpIf (PhpRaw ("!(\\is_array($" <> srcVar <> ") && \\array_is_list($" <> srcVar <> "))"))
    [ PhpAssign srcVar
        ( PhpRaw
            ( "\\is_array($" <> srcVar <> ") ? \\array_values($" <> srcVar
                <> ") : \\iterator_to_array($"
                <> srcVar
                <> ", false)"
            )
        )
    ]
    []

translateArrayLoopCall
  :: Translate -> TranslationContext -> Int -> TcoExpr -> Maybe TranslationResult
translateArrayLoopCall translate ctx nextId expr =
  let
    Tuple head args = flattenAnyCall expr
  in
    case peelTco head of
      Var (Qualified (Just (ModuleName modName)) (Ident name)) ->
        case modName, name of
          "Data.Functor", "arrayMap" ->
            case split2 args of
              Just { a: fn, b: xs, extra } -> case matchOneArgAbs fn of
                Just abs1 ->
                  pure
                    ( applyExtraArgs translate ctx (lowerArrayMap translate ctx nextId abs1 xs)
                        extra
                    )
                Nothing | isTopLevelVar fn ->
                  pure
                    ( applyExtraArgs translate ctx (lowerArrayMapVar translate ctx nextId fn xs)
                        extra
                    )
                _ -> Nothing
              Nothing -> Nothing

          "Data.FunctorWithIndex", "mapWithIndexArray" ->
            case split2 args of
              Just { a: fn, b: xs, extra } ->
                case matchTwoArgAbs fn of
                  Just abs2 ->
                    pure
                      ( applyExtraArgs translate ctx
                          (lowerMapWithIndex translate ctx nextId abs2 xs)
                          extra
                      )
                  Nothing | isTupleCtor fn ->
                    pure
                      ( applyExtraArgs translate ctx
                          (lowerMapWithIndexTuple translate ctx nextId xs)
                          extra
                      )
                  _ -> Nothing
              Nothing -> Nothing

          "Data.Foldable", "foldlArray" ->
            case split3 args of
              Just { a: fn, b: initArg, c: xs, extra } -> case matchTwoArgAbs fn of
                Just abs2 ->
                  pure
                    ( applyExtraArgs translate ctx
                        (lowerFoldlArray translate ctx nextId abs2 initArg xs)
                        extra
                    )
                Nothing | isTopLevelVar fn ->
                  pure
                    ( applyExtraArgs translate ctx
                        (lowerFoldlArrayVar translate ctx nextId fn initArg xs)
                        extra
                    )
                _ -> Nothing
              Nothing -> Nothing

          "Data.Foldable", "foldrArray" ->
            case split3 args of
              Just { a: fn, b: initArg, c: xs, extra } -> case matchTwoArgAbs fn of
                Just abs2 ->
                  pure
                    ( applyExtraArgs translate ctx
                        (lowerFoldrArray translate ctx nextId abs2 initArg xs)
                        extra
                    )
                Nothing | isTopLevelVar fn ->
                  pure
                    ( applyExtraArgs translate ctx
                        (lowerFoldrArrayVar translate ctx nextId fn initArg xs)
                        extra
                    )
                _ -> Nothing
              Nothing -> Nothing

          "Data.Array", "filterImpl" ->
            case split2 args of
              Just { a: fn, b: xs, extra } -> do
                abs1 <- matchOneArgAbs fn
                let lowered = lowerFilter translate ctx nextId abs1 xs
                pure (applyExtraArgs translate ctx lowered extra)
              Nothing -> Nothing

          "Data.Array", "zipWithImpl" ->
            case split3 args of
              Just { a: fn, b: xs, c: ys, extra } ->
                case matchTwoArgAbs fn of
                  Just abs2 ->
                    pure
                      ( applyExtraArgs translate ctx (lowerZipWith translate ctx nextId abs2 xs ys)
                          extra
                      )
                  Nothing | isTupleCtor fn ->
                    pure
                      ( applyExtraArgs translate ctx (lowerZipTuple translate ctx nextId xs ys)
                          extra
                      )
                  Nothing | isTopLevelVar fn ->
                    pure
                      ( applyExtraArgs translate ctx (lowerZipWithVar translate ctx nextId fn xs ys)
                          extra
                      )
                  _ -> Nothing
              Nothing -> Nothing

          "Data.Array", "unzip" ->
            case Array.uncons args of
              Just { head: xs, tail: extra } ->
                pure (applyExtraArgs translate ctx (lowerUnzip translate ctx nextId xs) extra)
              Nothing -> Nothing

          "Data.Array", "mapMaybe" ->
            case split2 args of
              Just { a: fn, b: xs, extra } ->
                pure (applyExtraArgs translate ctx (lowerMapMaybe translate ctx nextId fn xs) extra)
              Nothing -> Nothing

          "Data.Array", "anyImpl" ->
            case split2 args of
              Just { a: fn, b: xs, extra } -> do
                abs1 <- matchOneArgAbs fn
                let lowered = lowerAnyAll translate ctx nextId true abs1 xs
                pure (applyExtraArgs translate ctx lowered extra)
              Nothing -> Nothing

          "Data.Array", "allImpl" ->
            case split2 args of
              Just { a: fn, b: xs, extra } -> do
                abs1 <- matchOneArgAbs fn
                let lowered = lowerAnyAll translate ctx nextId false abs1 xs
                pure (applyExtraArgs translate ctx lowered extra)
              Nothing -> Nothing

          "Data.Array", "sortWith" ->
            case split3 args of
              Just { a: dictOrd, b: keyFn, c: xs, extra } -> do
                sortFlag <- matchOrdSortFlag dictOrd
                let lowered = lowerSortWith translate ctx nextId sortFlag keyFn xs
                pure (applyExtraArgs translate ctx lowered extra)
              Nothing -> Nothing

          "Data.Array", "nub" ->
            case split2 args of
              Just { a: dictOrd, b: xs, extra } -> do
                nubKind <- matchOrdNubKind dictOrd
                let lowered = lowerNub translate ctx nextId nubKind xs
                pure (applyExtraArgs translate ctx lowered extra)
              Nothing -> Nothing

          "Data.Array", "nubBy" ->
            case split2 args of
              Just { a: cmpFn, b: xs, extra } -> do
                nubKind <- matchCompareNubKind cmpFn
                let lowered = lowerNub translate ctx nextId nubKind xs
                pure (applyExtraArgs translate ctx lowered extra)
              Nothing -> Nothing

          "Data.Foldable", "foldM" ->
            case split5 args of
              Just { a: dictFold, b: dictMonad, c: fn, d: initArg, e: xs, extra }
                | isQualified "Data.Foldable" "foldableArray" dictFold -> do
                    mKind <- matchFoldMKind dictMonad
                    let lowered = lowerFoldMArray translate ctx nextId mKind fn initArg xs
                    pure (applyExtraArgs translate ctx lowered extra)
              _ -> Nothing

          "Data.Enum", "enumFromTo" ->
            case split4 args of
              Just { a: dictEnum, b: dictUnfold, c: lo, d: hi, extra }
                | isQualified "Data.Enum" "enumInt" dictEnum ->
                    if isQualified "Data.Unfoldable1" "unfoldable1Array" dictUnfold then
                      pure
                        ( applyExtraArgs translate ctx
                            (lowerEnumFromToIntArray translate ctx nextId lo hi)
                            extra
                        )
                    else if isQualified "Data.List.Types" "unfoldable1List" dictUnfold then
                      pure
                        ( applyExtraArgs translate ctx
                            (lowerEnumFromToIntList translate ctx nextId lo hi)
                            extra
                        )
                    else Nothing
              _ -> Nothing

          "Data.List.Types", "listMap" ->
            case split2 args of
              Just { a: fn, b: xs, extra } -> do
                abs1 <- matchOneArgAbs fn
                pure
                  (applyExtraArgs translate ctx (lowerListMap translate ctx nextId abs1 xs) extra)
              Nothing -> Nothing

          "Data.List", "filter" ->
            case split2 args of
              Just { a: fn, b: xs, extra } -> do
                abs1 <- matchOneArgAbs fn
                pure
                  ( applyExtraArgs translate ctx (lowerListFilter translate ctx nextId abs1 xs)
                      extra
                  )
              Nothing -> Nothing

          "Data.List", "zipWith" ->
            case split3 args of
              Just { a: fn, b: xs, c: ys, extra } -> do
                abs2 <- matchTwoArgAbs fn
                pure
                  ( applyExtraArgs translate ctx (lowerListZipWith translate ctx nextId abs2 xs ys)
                      extra
                  )
              Nothing -> Nothing

          "Data.Foldable", "foldl" ->
            case split4 args of
              Just { a: dict, b: fn, c: initArg, d: xs, extra }
                | isQualified "Data.List.Types" "foldableList" dict ->
                    case matchTwoArgAbs fn of
                      Just abs2 ->
                        pure
                          ( applyExtraArgs translate ctx
                              (lowerListFoldl translate ctx nextId abs2 initArg xs)
                              extra
                          )
                      Nothing -> Nothing
              _ -> Nothing

          "Control.Semigroupoid", "composeImpl" ->
            case split3 args of
              Just { a: f, b: g, c: x, extra } ->
                let
                  resF = translateValue translate ctx nextId f
                  resG = translateValue translate ctx resF.nextId g
                  resX = translateValue translate ctx resG.nextId x
                  base =
                    { stmts: resF.stmts <> resG.stmts <> resX.stmts
                    , expr: PhpCall resF.expr [ PhpCall resG.expr [ resX.expr ] ]
                    , nextId: resX.nextId
                    }
                in
                  Just (applyExtraArgs translate ctx base extra)
              Nothing -> case split2 args of
                Just { a: f, b: g, extra: [] } ->
                  case tryFuseCompose translate ctx nextId expr f g of
                    Just fused -> Just fused
                    Nothing -> Just (lowerCompose2 translate ctx nextId expr f g)
                _ -> Nothing

          _, _ -> Nothing
      Accessor dict (GetProp "foldl")
        | isQualified "Data.List.Types" "foldableList" dict ->
            case split3 args of
              Just { a: fn, b: initArg, c: xs, extra } -> do
                abs2 <- matchTwoArgAbs fn
                pure
                  ( applyExtraArgs translate ctx
                      (lowerListFoldl translate ctx nextId abs2 initArg xs)
                      extra
                  )
              Nothing -> Nothing
      Accessor dict (GetProp "map")
        | isQualified "Data.List.Types" "functorList" dict ->
            case split2 args of
              Just { a: fn, b: xs, extra } -> do
                abs1 <- matchOneArgAbs fn
                pure
                  (applyExtraArgs translate ctx (lowerListMap translate ctx nextId abs1 xs) extra)
              Nothing -> Nothing
      _ -> Nothing

applyExtraArgs
  :: Translate -> TranslationContext -> TranslationResult -> Array TcoExpr -> TranslationResult
applyExtraArgs translate ctx res extraArgs
  | Array.null extraArgs = res
  | otherwise =
      let
        resExtra = translateValues translate ctx res.nextId extraArgs
      in
        { stmts: res.stmts <> resExtra.stmts
        , expr: foldl (\acc a -> PhpCall acc [ a ]) res.expr resExtra.exprs
        , nextId: resExtra.nextId
        }

--------------------------------------------------------------------------------
-- Array map (with map-map fusion)
--------------------------------------------------------------------------------

lowerArrayMap
  :: Translate
  -> TranslationContext
  -> Int
  -> { pId :: Maybe Ident, pLvl :: Level, body :: TcoExpr }
  -> TcoExpr
  -> TranslationResult
lowerArrayMap translate ctx nextId outerAbs xs =
  case matchCall2 "Data.Functor" "arrayMap" xs of
    Just { a: innerFn, b: innerXs }
      | Just innerAbs <- matchOneArgAbs innerFn ->
          lowerFusedMapMap translate ctx nextId outerAbs innerAbs innerXs
    _ ->
      let
        resXs = translateValue translate ctx nextId xs
        baseId = resXs.nextId
        srcVar = "__al_src_" <> show baseId
        lenVar = "__al_len_" <> show baseId
        outVar = "__al_out_" <> show baseId
        iVar = "__al_i_" <> show baseId
        oldP = localId outerAbs.pId outerAbs.pLvl
        pVar = oldP <> "_" <> show (baseId + 1)
        bodyCtx = (valueContext ctx)
          { boundVars = Map.insert oldP pVar ctx.boundVars
          , scalarRecordVars = Map.delete oldP ctx.scalarRecordVars
          }
        resBody = translateValue translate bodyCtx (baseId + 2) outerAbs.body
      in
        { stmts:
            resXs.stmts <>
              [ PhpAssign srcVar resXs.expr
              , normalizeIterableStmt srcVar
              , PhpAssign lenVar (PhpNamedCall "\\count" [ PhpVar srcVar ])
              , PhpAssign outVar (PhpArray [])
              , PhpAssign iVar (PhpInt 0)
              , PhpWhile (PhpBinOp "<" (PhpVar iVar) (PhpVar lenVar))
                  ( [ PhpAssign pVar (PhpArrayIndex (PhpVar srcVar) (PhpVar iVar)) ]
                      <> resBody.stmts
                      <> [ pushStmt outVar resBody.expr, incStmt iVar ]
                  )
              ]
        , expr: PhpVar outVar
        , nextId: resBody.nextId
        }

lowerFusedMapMap
  :: Translate
  -> TranslationContext
  -> Int
  -> { pId :: Maybe Ident, pLvl :: Level, body :: TcoExpr }
  -> { pId :: Maybe Ident, pLvl :: Level, body :: TcoExpr }
  -> TcoExpr
  -> TranslationResult
lowerFusedMapMap translate ctx nextId outerAbs innerAbs innerXs =
  let
    resXs = translateValue translate ctx nextId innerXs
    baseId = resXs.nextId
    srcVar = "__al_src_" <> show baseId
    lenVar = "__al_len_" <> show baseId
    outVar = "__al_out_" <> show baseId
    iVar = "__al_i_" <> show baseId
    oldIn = localId innerAbs.pId innerAbs.pLvl
    inVar = oldIn <> "_" <> show (baseId + 1)
    inCtx = (valueContext ctx)
      { boundVars = Map.insert oldIn inVar ctx.boundVars
      , scalarRecordVars = Map.delete oldIn ctx.scalarRecordVars
      }
    resIn = translateValue translate inCtx (baseId + 2) innerAbs.body
    oldOut = localId outerAbs.pId outerAbs.pLvl
    outP = oldOut <> "_" <> show resIn.nextId
    outCtx = (valueContext ctx)
      { boundVars = Map.insert oldOut outP ctx.boundVars
      , scalarRecordVars = Map.delete oldOut ctx.scalarRecordVars
      }
    resOut = translateValue translate outCtx (resIn.nextId + 1) outerAbs.body
  in
    { stmts:
        resXs.stmts <>
          [ PhpAssign srcVar resXs.expr
          , normalizeIterableStmt srcVar
          , PhpAssign lenVar (PhpNamedCall "\\count" [ PhpVar srcVar ])
          , PhpAssign outVar (PhpArray [])
          , PhpAssign iVar (PhpInt 0)
          , PhpWhile (PhpBinOp "<" (PhpVar iVar) (PhpVar lenVar))
              ( [ PhpAssign inVar (PhpArrayIndex (PhpVar srcVar) (PhpVar iVar)) ]
                  <> resIn.stmts
                  <> [ PhpAssign outP resIn.expr ]
                  <> resOut.stmts
                  <> [ pushStmt outVar resOut.expr, incStmt iVar ]
              )
          ]
    , expr: PhpVar outVar
    , nextId: resOut.nextId
    }

--------------------------------------------------------------------------------
-- mapWithIndexArray
--------------------------------------------------------------------------------

lowerMapWithIndex
  :: Translate
  -> TranslationContext
  -> Int
  -> { p1Id :: Maybe Ident, p1Lvl :: Level, p2Id :: Maybe Ident, p2Lvl :: Level, body :: TcoExpr }
  -> TcoExpr
  -> TranslationResult
lowerMapWithIndex translate ctx nextId abs2 xs =
  let
    resXs = translateValue translate ctx nextId xs
    baseId = resXs.nextId
    srcVar = "__al_src_" <> show baseId
    lenVar = "__al_len_" <> show baseId
    outVar = "__al_out_" <> show baseId
    iVar = "__al_i_" <> show baseId
    oldI = localId abs2.p1Id abs2.p1Lvl
    oldX = localId abs2.p2Id abs2.p2Lvl
    xVar = oldX <> "_" <> show (baseId + 1)
    bodyCtx = (valueContext ctx)
      { boundVars = Map.insert oldX xVar (Map.insert oldI iVar ctx.boundVars)
      , scalarRecordVars = Map.delete oldX (Map.delete oldI ctx.scalarRecordVars)
      }
    resBody = translateValue translate bodyCtx (baseId + 2) abs2.body
  in
    { stmts:
        resXs.stmts <>
          [ PhpAssign srcVar resXs.expr
          , PhpAssign lenVar (PhpNamedCall "\\count" [ PhpVar srcVar ])
          , PhpAssign outVar (PhpArray [])
          , PhpAssign iVar (PhpInt 0)
          , PhpWhile (PhpBinOp "<" (PhpVar iVar) (PhpVar lenVar))
              ( [ PhpAssign xVar (PhpArrayIndex (PhpVar srcVar) (PhpVar iVar)) ]
                  <> resBody.stmts
                  <> [ pushStmt outVar resBody.expr, incStmt iVar ]
              )
          ]
    , expr: PhpVar outVar
    , nextId: resBody.nextId
    }

lowerMapWithIndexTuple
  :: Translate -> TranslationContext -> Int -> TcoExpr -> TranslationResult
lowerMapWithIndexTuple translate ctx nextId xs =
  let
    resXs = translateValue translate ctx nextId xs
    baseId = resXs.nextId
    srcVar = "__al_src_" <> show baseId
    lenVar = "__al_len_" <> show baseId
    outVar = "__al_out_" <> show baseId
    iVar = "__al_i_" <> show baseId
  in
    { stmts:
        resXs.stmts <>
          [ PhpAssign srcVar resXs.expr
          , PhpAssign lenVar (PhpNamedCall "\\count" [ PhpVar srcVar ])
          , PhpAssign outVar (PhpArray [])
          , PhpAssign iVar (PhpInt 0)
          , PhpWhile (PhpBinOp "<" (PhpVar iVar) (PhpVar lenVar))
              [ pushStmt outVar
                  (PhpNew tupleClass [ PhpVar iVar, PhpArrayIndex (PhpVar srcVar) (PhpVar iVar) ])
              , incStmt iVar
              ]
          ]
    , expr: PhpVar outVar
    , nextId: baseId + 1
    }

--------------------------------------------------------------------------------
-- foldlArray (with mapWithIndex / arrayMap / filterImpl fusion)
--------------------------------------------------------------------------------

type TwoArgAbs =
  { p1Id :: Maybe Ident, p1Lvl :: Level, p2Id :: Maybe Ident, p2Lvl :: Level, body :: TcoExpr }

type OneArgAbs =
  { pId :: Maybe Ident, pLvl :: Level, body :: TcoExpr }

lowerFoldlArray
  :: Translate
  -> TranslationContext
  -> Int
  -> TwoArgAbs
  -> TcoExpr
  -> TcoExpr
  -> TranslationResult
lowerFoldlArray translate ctx nextId foldAbs initArg xs =
  let
    resInit = translateValue translate ctx nextId initArg
  in
    case matchCall2 "Data.FunctorWithIndex" "mapWithIndexArray" xs of
      Just { a: mapFn, b: innerXs } | isTupleCtor mapFn ->
        let
          resXs = translateValue translate ctx resInit.nextId innerXs
          loopRes = emitFoldlMapWithIndexTuple translate ctx resXs.nextId foldAbs resInit.expr
            resXs.expr
        in
          { stmts: resInit.stmts <> resXs.stmts <> loopRes.stmts
          , expr: PhpVar loopRes.accVar
          , nextId: loopRes.nextId
          }
      Just { a: mapFn, b: innerXs } | Just mapAbs <- matchTwoArgAbs mapFn ->
        let
          resXs = translateValue translate ctx resInit.nextId innerXs
          loopRes = emitFoldlMapWithIndex translate ctx resXs.nextId foldAbs mapAbs resInit.expr
            resXs.expr
        in
          { stmts: resInit.stmts <> resXs.stmts <> loopRes.stmts
          , expr: PhpVar loopRes.accVar
          , nextId: loopRes.nextId
          }
      _ -> case matchCall2 "Data.Functor" "arrayMap" xs of
        Just { a: mapFn, b: innerXs } | Just mapAbs <- matchOneArgAbs mapFn ->
          let
            resXs = translateValue translate ctx resInit.nextId innerXs
            loopRes = emitFoldlArrayMap translate ctx resXs.nextId foldAbs mapAbs resInit.expr
              resXs.expr
          in
            { stmts: resInit.stmts <> resXs.stmts <> loopRes.stmts
            , expr: PhpVar loopRes.accVar
            , nextId: loopRes.nextId
            }
        _ -> case matchCall2 "Data.Array" "filterImpl" xs of
          Just { a: predFn, b: innerXs } | Just predAbs <- matchOneArgAbs predFn ->
            let
              resXs = translateValue translate ctx resInit.nextId innerXs
              loopRes = emitFoldlFilter translate ctx resXs.nextId foldAbs predAbs resInit.expr
                resXs.expr
            in
              { stmts: resInit.stmts <> resXs.stmts <> loopRes.stmts
              , expr: PhpVar loopRes.accVar
              , nextId: loopRes.nextId
              }
          _ ->
            let
              resXs = translateValue translate ctx resInit.nextId xs
              baseId = resXs.nextId
              accVar = "__al_acc_" <> show baseId
              srcVar = "__al_src_" <> show baseId
              lenVar = "__al_len_" <> show baseId
              iVar = "__al_i_" <> show baseId
              oldAcc = localId foldAbs.p1Id foldAbs.p1Lvl
              oldX = localId foldAbs.p2Id foldAbs.p2Lvl
              xVar = oldX <> "_" <> show (baseId + 1)
              bodyCtx = (valueContext ctx)
                { boundVars = Map.insert oldX xVar (Map.insert oldAcc accVar ctx.boundVars)
                , scalarRecordVars = Map.delete oldX (Map.delete oldAcc ctx.scalarRecordVars)
                }
              resBody = translateValue translate bodyCtx (baseId + 2) foldAbs.body
            in
              { stmts:
                  resInit.stmts <> resXs.stmts <>
                    [ PhpAssign accVar resInit.expr
                    , PhpAssign srcVar resXs.expr
                    , PhpAssign lenVar (PhpNamedCall "\\count" [ PhpVar srcVar ])
                    , PhpAssign iVar (PhpInt 0)
                    , PhpWhile (PhpBinOp "<" (PhpVar iVar) (PhpVar lenVar))
                        ( [ PhpAssign xVar (PhpArrayIndex (PhpVar srcVar) (PhpVar iVar)) ]
                            <> resBody.stmts
                            <> [ PhpAssign accVar resBody.expr, incStmt iVar ]
                        )
                    ]
              , expr: PhpVar accVar
              , nextId: resBody.nextId
              }

emitFoldlMapWithIndexTuple
  :: Translate
  -> TranslationContext
  -> Int
  -> TwoArgAbs
  -> PhpExpr
  -> PhpExpr
  -> { stmts :: Array PhpExpr, accVar :: String, nextId :: Int }
emitFoldlMapWithIndexTuple translate ctx baseId foldAbs initExpr srcExpr =
  let
    accVar = "__al_acc_" <> show baseId
    srcVar = "__al_src_" <> show baseId
    lenVar = "__al_len_" <> show baseId
    iVar = "__al_i_" <> show baseId
    elVar = "__al_el_" <> show baseId
    oldAcc = localId foldAbs.p1Id foldAbs.p1Lvl
    oldTup = localId foldAbs.p2Id foldAbs.p2Lvl
    canScalarize = onlyTupleFields foldAbs.p2Lvl foldAbs.body
  in
    if canScalarize then
      let
        tupMap = Map.insert "value1" elVar (Map.insert "value0" iVar Map.empty)
        bodyCtx = (valueContext ctx)
          { boundVars = Map.delete oldTup (Map.insert oldAcc accVar ctx.boundVars)
          , scalarRecordVars = Map.insert oldTup tupMap
              (Map.delete oldAcc ctx.scalarRecordVars)
          }
        resBody = translateValue translate bodyCtx (baseId + 1) foldAbs.body
      in
        { stmts:
            [ PhpAssign accVar initExpr
            , PhpAssign srcVar srcExpr
            , PhpAssign lenVar (PhpNamedCall "\\count" [ PhpVar srcVar ])
            , PhpAssign iVar (PhpInt 0)
            , PhpWhile (PhpBinOp "<" (PhpVar iVar) (PhpVar lenVar))
                ( [ PhpAssign elVar (PhpArrayIndex (PhpVar srcVar) (PhpVar iVar)) ]
                    <> resBody.stmts
                    <> [ PhpAssign accVar resBody.expr, incStmt iVar ]
                )
            ]
        , accVar
        , nextId: resBody.nextId
        }
    else
      let
        tupVar = oldTup <> "_" <> show (baseId + 1)
        bodyCtx = (valueContext ctx)
          { boundVars = Map.insert oldTup tupVar (Map.insert oldAcc accVar ctx.boundVars)
          , scalarRecordVars = Map.delete oldTup (Map.delete oldAcc ctx.scalarRecordVars)
          }
        resBody = translateValue translate bodyCtx (baseId + 2) foldAbs.body
      in
        { stmts:
            [ PhpAssign accVar initExpr
            , PhpAssign srcVar srcExpr
            , PhpAssign lenVar (PhpNamedCall "\\count" [ PhpVar srcVar ])
            , PhpAssign iVar (PhpInt 0)
            , PhpWhile (PhpBinOp "<" (PhpVar iVar) (PhpVar lenVar))
                ( [ PhpAssign tupVar
                      ( PhpNew tupleClass
                          [ PhpVar iVar, PhpArrayIndex (PhpVar srcVar) (PhpVar iVar) ]
                      )
                  ]
                    <> resBody.stmts
                    <> [ PhpAssign accVar resBody.expr, incStmt iVar ]
                )
            ]
        , accVar
        , nextId: resBody.nextId
        }

emitFoldlMapWithIndex
  :: Translate
  -> TranslationContext
  -> Int
  -> TwoArgAbs
  -> TwoArgAbs
  -> PhpExpr
  -> PhpExpr
  -> { stmts :: Array PhpExpr, accVar :: String, nextId :: Int }
emitFoldlMapWithIndex translate ctx baseId foldAbs mapAbs initExpr srcExpr =
  let
    accVar = "__al_acc_" <> show baseId
    srcVar = "__al_src_" <> show baseId
    lenVar = "__al_len_" <> show baseId
    iVar = "__al_i_" <> show baseId
    oldMapI = localId mapAbs.p1Id mapAbs.p1Lvl
    oldMapX = localId mapAbs.p2Id mapAbs.p2Lvl
    mapXVar = oldMapX <> "_" <> show (baseId + 1)
    mapCtx = (valueContext ctx)
      { boundVars = Map.insert oldMapX mapXVar (Map.insert oldMapI iVar ctx.boundVars)
      , scalarRecordVars = Map.delete oldMapX (Map.delete oldMapI ctx.scalarRecordVars)
      }
    resMap = translateValue translate mapCtx (baseId + 2) mapAbs.body
    oldAcc = localId foldAbs.p1Id foldAbs.p1Lvl
    oldFoldX = localId foldAbs.p2Id foldAbs.p2Lvl
    foldXVar = oldFoldX <> "_" <> show resMap.nextId
    foldCtx = (valueContext ctx)
      { boundVars = Map.insert oldFoldX foldXVar (Map.insert oldAcc accVar ctx.boundVars)
      , scalarRecordVars = Map.delete oldFoldX (Map.delete oldAcc ctx.scalarRecordVars)
      }
    resFold = translateValue translate foldCtx (resMap.nextId + 1) foldAbs.body
  in
    { stmts:
        [ PhpAssign accVar initExpr
        , PhpAssign srcVar srcExpr
        , normalizeIterableStmt srcVar
        , PhpAssign lenVar (PhpNamedCall "\\count" [ PhpVar srcVar ])
        , PhpAssign iVar (PhpInt 0)
        , PhpWhile (PhpBinOp "<" (PhpVar iVar) (PhpVar lenVar))
            ( [ PhpAssign mapXVar (PhpArrayIndex (PhpVar srcVar) (PhpVar iVar)) ]
                <> resMap.stmts
                <> [ PhpAssign foldXVar resMap.expr ]
                <> resFold.stmts
                <> [ PhpAssign accVar resFold.expr, incStmt iVar ]
            )
        ]
    , accVar
    , nextId: resFold.nextId
    }

emitFoldlArrayMap
  :: Translate
  -> TranslationContext
  -> Int
  -> TwoArgAbs
  -> OneArgAbs
  -> PhpExpr
  -> PhpExpr
  -> { stmts :: Array PhpExpr, accVar :: String, nextId :: Int }
emitFoldlArrayMap translate ctx baseId foldAbs mapAbs initExpr srcExpr =
  let
    accVar = "__al_acc_" <> show baseId
    srcVar = "__al_src_" <> show baseId
    lenVar = "__al_len_" <> show baseId
    iVar = "__al_i_" <> show baseId
    oldMapX = localId mapAbs.pId mapAbs.pLvl
    mapXVar = oldMapX <> "_" <> show (baseId + 1)
    mapCtx = (valueContext ctx)
      { boundVars = Map.insert oldMapX mapXVar ctx.boundVars
      , scalarRecordVars = Map.delete oldMapX ctx.scalarRecordVars
      }
    resMap = translateValue translate mapCtx (baseId + 2) mapAbs.body
    oldAcc = localId foldAbs.p1Id foldAbs.p1Lvl
    oldFoldX = localId foldAbs.p2Id foldAbs.p2Lvl
    foldXVar = oldFoldX <> "_" <> show resMap.nextId
    foldCtx = (valueContext ctx)
      { boundVars = Map.insert oldFoldX foldXVar (Map.insert oldAcc accVar ctx.boundVars)
      , scalarRecordVars = Map.delete oldFoldX (Map.delete oldAcc ctx.scalarRecordVars)
      }
    resFold = translateValue translate foldCtx (resMap.nextId + 1) foldAbs.body
  in
    { stmts:
        [ PhpAssign accVar initExpr
        , PhpAssign srcVar srcExpr
        , normalizeIterableStmt srcVar
        , PhpAssign lenVar (PhpNamedCall "\\count" [ PhpVar srcVar ])
        , PhpAssign iVar (PhpInt 0)
        , PhpWhile (PhpBinOp "<" (PhpVar iVar) (PhpVar lenVar))
            ( [ PhpAssign mapXVar (PhpArrayIndex (PhpVar srcVar) (PhpVar iVar)) ]
                <> resMap.stmts
                <> [ PhpAssign foldXVar resMap.expr ]
                <> resFold.stmts
                <> [ PhpAssign accVar resFold.expr, incStmt iVar ]
            )
        ]
    , accVar
    , nextId: resFold.nextId
    }

emitFoldlFilter
  :: Translate
  -> TranslationContext
  -> Int
  -> TwoArgAbs
  -> OneArgAbs
  -> PhpExpr
  -> PhpExpr
  -> { stmts :: Array PhpExpr, accVar :: String, nextId :: Int }
emitFoldlFilter translate ctx baseId foldAbs predAbs initExpr srcExpr =
  let
    accVar = "__al_acc_" <> show baseId
    srcVar = "__al_src_" <> show baseId
    lenVar = "__al_len_" <> show baseId
    iVar = "__al_i_" <> show baseId
    elVar = "__al_el_" <> show baseId
    oldPredX = localId predAbs.pId predAbs.pLvl
    predCtx = (valueContext ctx)
      { boundVars = Map.insert oldPredX elVar ctx.boundVars
      , scalarRecordVars = Map.delete oldPredX ctx.scalarRecordVars
      }
    resPred = translateValue translate predCtx (baseId + 1) predAbs.body
    oldAcc = localId foldAbs.p1Id foldAbs.p1Lvl
    oldFoldX = localId foldAbs.p2Id foldAbs.p2Lvl
    foldCtx = (valueContext ctx)
      { boundVars = Map.insert oldFoldX elVar (Map.insert oldAcc accVar ctx.boundVars)
      , scalarRecordVars = Map.delete oldFoldX (Map.delete oldAcc ctx.scalarRecordVars)
      }
    resFold = translateValue translate foldCtx resPred.nextId foldAbs.body
  in
    { stmts:
        [ PhpAssign accVar initExpr
        , PhpAssign srcVar srcExpr
        , normalizeIterableStmt srcVar
        , PhpAssign lenVar (PhpNamedCall "\\count" [ PhpVar srcVar ])
        , PhpAssign iVar (PhpInt 0)
        , PhpWhile (PhpBinOp "<" (PhpVar iVar) (PhpVar lenVar))
            ( [ PhpAssign elVar (PhpArrayIndex (PhpVar srcVar) (PhpVar iVar)) ]
                <> resPred.stmts
                <>
                  [ PhpIf resPred.expr (resFold.stmts <> [ PhpAssign accVar resFold.expr ]) []
                  , incStmt iVar
                  ]
            )
        ]
    , accVar
    , nextId: resFold.nextId
    }

--------------------------------------------------------------------------------
-- foldrArray, filter, zipWith, unzip, mapMaybe, any, all
--------------------------------------------------------------------------------

lowerFoldrArray
  :: Translate -> TranslationContext -> Int -> TwoArgAbs -> TcoExpr -> TcoExpr -> TranslationResult
lowerFoldrArray translate ctx nextId foldAbs initArg xs =
  let
    resInit = translateValue translate ctx nextId initArg
    resXs = translateValue translate ctx resInit.nextId xs
    baseId = resXs.nextId
    accVar = "__al_acc_" <> show baseId
    srcVar = "__al_src_" <> show baseId
    iVar = "__al_i_" <> show baseId
    oldX = localId foldAbs.p1Id foldAbs.p1Lvl
    oldAcc = localId foldAbs.p2Id foldAbs.p2Lvl
    xVar = oldX <> "_" <> show (baseId + 1)
    bodyCtx = (valueContext ctx)
      { boundVars = Map.insert oldAcc accVar (Map.insert oldX xVar ctx.boundVars)
      , scalarRecordVars = Map.delete oldAcc (Map.delete oldX ctx.scalarRecordVars)
      }
    resBody = translateValue translate bodyCtx (baseId + 2) foldAbs.body
  in
    { stmts:
        resInit.stmts <> resXs.stmts <>
          [ PhpAssign accVar resInit.expr
          , PhpAssign srcVar resXs.expr
          , PhpAssign iVar (PhpBinOp "-" (PhpNamedCall "\\count" [ PhpVar srcVar ]) (PhpInt 1))
          , PhpWhile (PhpBinOp ">=" (PhpVar iVar) (PhpInt 0))
              ( [ PhpAssign xVar (PhpArrayIndex (PhpVar srcVar) (PhpVar iVar)) ]
                  <> resBody.stmts
                  <> [ PhpAssign accVar resBody.expr, decStmt iVar ]
              )
          ]
    , expr: PhpVar accVar
    , nextId: resBody.nextId
    }

lowerFilter :: Translate -> TranslationContext -> Int -> OneArgAbs -> TcoExpr -> TranslationResult
lowerFilter translate ctx nextId predAbs xs =
  let
    resXs = translateValue translate ctx nextId xs
    baseId = resXs.nextId
    srcVar = "__al_src_" <> show baseId
    lenVar = "__al_len_" <> show baseId
    outVar = "__al_out_" <> show baseId
    iVar = "__al_i_" <> show baseId
    oldX = localId predAbs.pId predAbs.pLvl
    xVar = oldX <> "_" <> show (baseId + 1)
    bodyCtx = (valueContext ctx)
      { boundVars = Map.insert oldX xVar ctx.boundVars
      , scalarRecordVars = Map.delete oldX ctx.scalarRecordVars
      }
    resCond = translateValue translate bodyCtx (baseId + 2) predAbs.body
  in
    { stmts:
        resXs.stmts <>
          [ PhpAssign srcVar resXs.expr
          , normalizeIterableStmt srcVar
          , PhpAssign lenVar (PhpNamedCall "\\count" [ PhpVar srcVar ])
          , PhpAssign outVar (PhpArray [])
          , PhpAssign iVar (PhpInt 0)
          , PhpWhile (PhpBinOp "<" (PhpVar iVar) (PhpVar lenVar))
              ( [ PhpAssign xVar (PhpArrayIndex (PhpVar srcVar) (PhpVar iVar)) ]
                  <> resCond.stmts
                  <> [ PhpIf resCond.expr [ pushStmt outVar (PhpVar xVar) ] [], incStmt iVar ]
              )
          ]
    , expr: PhpVar outVar
    , nextId: resCond.nextId
    }

lowerZipWith
  :: Translate -> TranslationContext -> Int -> TwoArgAbs -> TcoExpr -> TcoExpr -> TranslationResult
lowerZipWith translate ctx nextId zipAbs xs ys =
  let
    resXs = translateValue translate ctx nextId xs
    resYs = translateValue translate ctx resXs.nextId ys
    baseId = resYs.nextId
    xsVar = "__al_xs_" <> show baseId
    ysVar = "__al_ys_" <> show baseId
    lenVar = "__al_len_" <> show baseId
    outVar = "__al_out_" <> show baseId
    iVar = "__al_i_" <> show baseId
    oldA = localId zipAbs.p1Id zipAbs.p1Lvl
    oldB = localId zipAbs.p2Id zipAbs.p2Lvl
    aVar = oldA <> "_" <> show (baseId + 1)
    bVar = oldB <> "_" <> show (baseId + 2)
    bodyCtx = (valueContext ctx)
      { boundVars = Map.insert oldB bVar (Map.insert oldA aVar ctx.boundVars)
      , scalarRecordVars = Map.delete oldB (Map.delete oldA ctx.scalarRecordVars)
      }
    resBody = translateValue translate bodyCtx (baseId + 3) zipAbs.body
  in
    { stmts:
        resXs.stmts <> resYs.stmts <>
          [ PhpAssign xsVar resXs.expr
          , PhpAssign ysVar resYs.expr
          , PhpAssign lenVar
              ( PhpNamedCall "\\min"
                  [ PhpNamedCall "\\count" [ PhpVar xsVar ]
                  , PhpNamedCall "\\count" [ PhpVar ysVar ]
                  ]
              )
          , PhpAssign outVar (PhpArray [])
          , PhpAssign iVar (PhpInt 0)
          , PhpWhile (PhpBinOp "<" (PhpVar iVar) (PhpVar lenVar))
              ( [ PhpAssign aVar (PhpArrayIndex (PhpVar xsVar) (PhpVar iVar))
                , PhpAssign bVar (PhpArrayIndex (PhpVar ysVar) (PhpVar iVar))
                ]
                  <> resBody.stmts
                  <> [ pushStmt outVar resBody.expr, incStmt iVar ]
              )
          ]
    , expr: PhpVar outVar
    , nextId: resBody.nextId
    }

lowerZipTuple :: Translate -> TranslationContext -> Int -> TcoExpr -> TcoExpr -> TranslationResult
lowerZipTuple translate ctx nextId xs ys =
  let
    resXs = translateValue translate ctx nextId xs
    resYs = translateValue translate ctx resXs.nextId ys
    baseId = resYs.nextId
    xsVar = "__al_xs_" <> show baseId
    ysVar = "__al_ys_" <> show baseId
    lenVar = "__al_len_" <> show baseId
    outVar = "__al_out_" <> show baseId
    iVar = "__al_i_" <> show baseId
  in
    { stmts:
        resXs.stmts <> resYs.stmts <>
          [ PhpAssign xsVar resXs.expr
          , PhpAssign ysVar resYs.expr
          , PhpAssign lenVar
              ( PhpNamedCall "\\min"
                  [ PhpNamedCall "\\count" [ PhpVar xsVar ]
                  , PhpNamedCall "\\count" [ PhpVar ysVar ]
                  ]
              )
          , PhpAssign outVar (PhpArray [])
          , PhpAssign iVar (PhpInt 0)
          , PhpWhile (PhpBinOp "<" (PhpVar iVar) (PhpVar lenVar))
              [ pushStmt outVar
                  ( PhpNew tupleClass
                      [ PhpArrayIndex (PhpVar xsVar) (PhpVar iVar)
                      , PhpArrayIndex (PhpVar ysVar) (PhpVar iVar)
                      ]
                  )
              , incStmt iVar
              ]
          ]
    , expr: PhpVar outVar
    , nextId: baseId + 1
    }

lowerUnzip :: Translate -> TranslationContext -> Int -> TcoExpr -> TranslationResult
lowerUnzip translate ctx nextId xs =
  let
    resXs = translateValue translate ctx nextId xs
    baseId = resXs.nextId
    srcVar = "__al_src_" <> show baseId
    lenVar = "__al_len_" <> show baseId
    aVar = "__al_a_" <> show baseId
    bVar = "__al_b_" <> show baseId
    iVar = "__al_i_" <> show baseId
    tVar = "__al_t_" <> show baseId
  in
    { stmts:
        resXs.stmts <>
          [ PhpAssign srcVar resXs.expr
          , PhpAssign lenVar (PhpNamedCall "\\count" [ PhpVar srcVar ])
          , PhpAssign aVar (PhpArray [])
          , PhpAssign bVar (PhpArray [])
          , PhpAssign iVar (PhpInt 0)
          , PhpWhile (PhpBinOp "<" (PhpVar iVar) (PhpVar lenVar))
              [ PhpAssign tVar (PhpArrayIndex (PhpVar srcVar) (PhpVar iVar))
              , pushStmt aVar (PhpPropertyAccess (PhpVar tVar) "value0")
              , pushStmt bVar (PhpPropertyAccess (PhpVar tVar) "value1")
              , incStmt iVar
              ]
          ]
    , expr: PhpNew tupleClass [ PhpVar aVar, PhpVar bVar ]
    , nextId: baseId + 1
    }

lowerMapMaybe :: Translate -> TranslationContext -> Int -> TcoExpr -> TcoExpr -> TranslationResult
lowerMapMaybe translate ctx nextId fn xs = case matchOneArgAbs fn of
  Just abs1 ->
    let
      resXs = translateValue translate ctx nextId xs
      baseId = resXs.nextId
      srcVar = "__al_src_" <> show baseId
      lenVar = "__al_len_" <> show baseId
      outVar = "__al_out_" <> show baseId
      iVar = "__al_i_" <> show baseId
      nextLabel = "al_mm_next_" <> show baseId
      oldX = localId abs1.pId abs1.pLvl
      xVar = oldX <> "_" <> show (baseId + 1)
      bodyCtx = (valueContext ctx)
        { boundVars = Map.insert oldX xVar ctx.boundVars
        , scalarRecordVars = Map.delete oldX ctx.scalarRecordVars
        }
      stepRes = translateMapMaybeStep translate bodyCtx outVar nextLabel (baseId + 2) abs1.body
    in
      { stmts:
          resXs.stmts <>
            [ PhpAssign srcVar resXs.expr
            , normalizeIterableStmt srcVar
            , PhpAssign lenVar (PhpNamedCall "\\count" [ PhpVar srcVar ])
            , PhpAssign outVar (PhpArray [])
            , PhpAssign iVar (PhpInt 0)
            , PhpWhile (PhpBinOp "<" (PhpVar iVar) (PhpVar lenVar))
                ( [ PhpAssign xVar (PhpArrayIndex (PhpVar srcVar) (PhpVar iVar)) ]
                    <> stepRes.stmts
                    <> [ PhpLabel nextLabel, incStmt iVar ]
                )
            ]
      , expr: PhpVar outVar
      , nextId: stepRes.nextId
      }
  Nothing ->
    let
      resFn = translateValue translate ctx nextId fn
      resXs = translateValue translate ctx resFn.nextId xs
      baseId = resXs.nextId
      fnVar = "__al_fn_" <> show baseId
      srcVar = "__al_src_" <> show baseId
      lenVar = "__al_len_" <> show baseId
      outVar = "__al_out_" <> show baseId
      iVar = "__al_i_" <> show baseId
      mVar = "__al_m_" <> show baseId
    in
      { stmts:
          resFn.stmts <> resXs.stmts <>
            [ PhpAssign fnVar resFn.expr
            , PhpAssign srcVar resXs.expr
            , normalizeIterableStmt srcVar
            , PhpAssign lenVar (PhpNamedCall "\\count" [ PhpVar srcVar ])
            , PhpAssign outVar (PhpArray [])
            , PhpAssign iVar (PhpInt 0)
            , PhpWhile (PhpBinOp "<" (PhpVar iVar) (PhpVar lenVar))
                [ PhpAssign mVar
                    (PhpCall (PhpVar fnVar) [ PhpArrayIndex (PhpVar srcVar) (PhpVar iVar) ])
                , PhpIf (PhpInstanceOf (PhpVar mVar) justClass)
                    [ pushStmt outVar (PhpPropertyAccess (PhpVar mVar) "value0") ]
                    []
                , incStmt iVar
                ]
            ]
      , expr: PhpVar outVar
      , nextId: baseId + 1
      }

translateMapMaybeStep
  :: Translate
  -> TranslationContext
  -> String
  -> String
  -> Int
  -> TcoExpr
  -> { stmts :: Array PhpExpr, nextId :: Int }
translateMapMaybeStep translate ctx outVar nextLabel nextId expr = case peelTco expr of
  Let ident lvl val body ->
    if totalUsagesOf (TcoLocal ident lvl) (tcoAnalysisOf body) == 0 then
      translateMapMaybeStep translate ctx outVar nextLabel nextId body
    else
      let
        oldName = localId ident lvl
        varName = oldName <> "_" <> show nextId
        resVal = translateValue translate ctx nextId val
        newCtx = ctx
          { boundVars = Map.insert oldName varName ctx.boundVars
          , scalarRecordVars = Map.delete oldName ctx.scalarRecordVars
          }
        resBody = translateMapMaybeStep translate newCtx outVar nextLabel (resVal.nextId + 1) body
      in
        { stmts: resVal.stmts <> [ PhpAssign varName resVal.expr ] <> resBody.stmts
        , nextId: resBody.nextId
        }
  Branch pairs def ->
    let
      acc = foldl
        ( \a (Pair condExpr branchBody) ->
            let
              resCond = translateValue translate ctx a.nextId condExpr
              resB = translateMapMaybeStep translate ctx outVar nextLabel resCond.nextId branchBody
            in
              { stmts: a.stmts <> resCond.stmts <> [ PhpIf resCond.expr resB.stmts [] ]
              , nextId: resB.nextId
              }
        )
        { stmts: [], nextId }
        (NEA.toArray pairs)
      resDef = translateMapMaybeStep translate ctx outVar nextLabel acc.nextId def
    in
      { stmts: acc.stmts <> resDef.stmts, nextId: resDef.nextId }
  Fail msg ->
    { stmts: [ PhpThrow (PhpRaw ("\"" <> msg <> " at \" . __FILE__ . \":\" . __LINE__")) ]
    , nextId
    }
  CtorSaturated (Qualified (Just (ModuleName "Data.Maybe")) (Ident "Nothing")) _ _ _ [] ->
    { stmts: [ PhpGoto nextLabel ], nextId }
  CtorSaturated (Qualified (Just (ModuleName "Data.Maybe")) (Ident "Just")) _ _ _
    [ Tuple _ inner ] ->
    let
      res = translateValue translate ctx nextId inner
    in
      { stmts: res.stmts <> [ pushStmt outVar res.expr, PhpGoto nextLabel ]
      , nextId: res.nextId
      }
  _ ->
    let
      res = translateValue translate ctx nextId expr
      mVar = "__al_mm_" <> show res.nextId
    in
      { stmts:
          res.stmts <>
            [ PhpAssign mVar res.expr
            , PhpIf (PhpInstanceOf (PhpVar mVar) justClass)
                [ pushStmt outVar (PhpPropertyAccess (PhpVar mVar) "value0") ]
                []
            , PhpGoto nextLabel
            ]
      , nextId: res.nextId + 1
      }

lowerAnyAll
  :: Translate -> TranslationContext -> Int -> Boolean -> OneArgAbs -> TcoExpr -> TranslationResult
lowerAnyAll translate ctx nextId isAny predAbs xs =
  let
    resXs = translateValue translate ctx nextId xs
    baseId = resXs.nextId
    srcVar = "__al_src_" <> show baseId
    lenVar = "__al_len_" <> show baseId
    resVar = "__al_res_" <> show baseId
    iVar = "__al_i_" <> show baseId
    doneLabel = "al_bool_done_" <> show baseId
    oldX = localId predAbs.pId predAbs.pLvl
    xVar = oldX <> "_" <> show (baseId + 1)
    bodyCtx = (valueContext ctx)
      { boundVars = Map.insert oldX xVar ctx.boundVars
      , scalarRecordVars = Map.delete oldX ctx.scalarRecordVars
      }
    resCond = translateValue translate bodyCtx (baseId + 2) predAbs.body
    checkCond = if isAny then resCond.expr else PhpUnaryOp "!" resCond.expr
  in
    { stmts:
        resXs.stmts <>
          [ PhpAssign srcVar resXs.expr
          , normalizeIterableStmt srcVar
          , PhpAssign lenVar (PhpNamedCall "\\count" [ PhpVar srcVar ])
          , PhpAssign resVar (PhpBoolean (not isAny))
          , PhpAssign iVar (PhpInt 0)
          , PhpWhile (PhpBinOp "<" (PhpVar iVar) (PhpVar lenVar))
              ( [ PhpAssign xVar (PhpArrayIndex (PhpVar srcVar) (PhpVar iVar)) ]
                  <> resCond.stmts
                  <>
                    [ PhpIf checkCond [ PhpAssign resVar (PhpBoolean isAny), PhpGoto doneLabel ] []
                    , incStmt iVar
                    ]
              )
          , PhpLabel doneLabel
          ]
    , expr: PhpVar resVar
    , nextId: resCond.nextId
    }

--------------------------------------------------------------------------------
-- Point-free `composeImpl` fusion and lightweight 2-arg lowering
--------------------------------------------------------------------------------

tryFuseCompose
  :: Translate
  -> TranslationContext
  -> Int
  -> TcoExpr
  -> TcoExpr
  -> TcoExpr
  -> Maybe TranslationResult
tryFuseCompose translate ctx nextId wholeExpr outer inner =
  case matchCall2 "Data.Foldable" "foldlArray" outer of
    Just { a: foldFn, b: initArg } | Just foldAbs <- matchTwoArgAbs foldFn ->
      case matchCall1 "Data.FunctorWithIndex" "mapWithIndexArray" inner of
        Just mapFn | isTupleCtor mapFn ->
          Just
            ( buildFusedFoldClosure translate ctx nextId wholeExpr initArg
                (\c nid iv sv -> emitFoldlMapWithIndexTuple translate c nid foldAbs iv sv)
            )
        Just mapFn | Just mapAbs <- matchTwoArgAbs mapFn ->
          Just
            ( buildFusedFoldClosure translate ctx nextId wholeExpr initArg
                (\c nid iv sv -> emitFoldlMapWithIndex translate c nid foldAbs mapAbs iv sv)
            )
        _ -> case matchCall1 "Data.Functor" "arrayMap" inner of
          Just mapFn | Just mapAbs <- matchOneArgAbs mapFn ->
            Just
              ( buildFusedFoldClosure translate ctx nextId wholeExpr initArg
                  (\c nid iv sv -> emitFoldlArrayMap translate c nid foldAbs mapAbs iv sv)
              )
          _ -> case matchCall1 "Data.Array" "filterImpl" inner of
            Just predFn | Just predAbs <- matchOneArgAbs predFn ->
              Just
                ( buildFusedFoldClosure translate ctx nextId wholeExpr initArg
                    (\c nid iv sv -> emitFoldlFilter translate c nid foldAbs predAbs iv sv)
                )
            _ -> Nothing
    _ ->
      case matchCall1 "Data.Functor" "arrayMap" outer, matchCall1 "Data.Functor" "arrayMap" inner of
        Just outerFn, Just innerFn
          | Just outerAbs <- matchOneArgAbs outerFn
          , Just innerAbs <- matchOneArgAbs innerFn ->
              let
                xsVar = "__al_xs_" <> show nextId
                baseId = nextId + 1
                lenVar = "__al_len_" <> show baseId
                outVar = "__al_out_" <> show baseId
                iVar = "__al_i_" <> show baseId
                oldIn = localId innerAbs.pId innerAbs.pLvl
                inVar = oldIn <> "_" <> show (baseId + 1)
                inCtx = (valueContext ctx)
                  { boundVars = Map.insert oldIn inVar ctx.boundVars
                  , scalarRecordVars = Map.delete oldIn ctx.scalarRecordVars
                  }
                resIn = translateValue translate inCtx (baseId + 2) innerAbs.body
                oldOut = localId outerAbs.pId outerAbs.pLvl
                outP = oldOut <> "_" <> show resIn.nextId
                outCtx = (valueContext ctx)
                  { boundVars = Map.insert oldOut outP ctx.boundVars
                  , scalarRecordVars = Map.delete oldOut ctx.scalarRecordVars
                  }
                resOut = translateValue translate outCtx (resIn.nextId + 1) outerAbs.body
                useVars = closureCaptures ctx wholeExpr
                fnBody =
                  [ normalizeIterableStmt xsVar
                  , PhpAssign lenVar (PhpNamedCall "\\count" [ PhpVar xsVar ])
                  , PhpAssign outVar (PhpArray [])
                  , PhpAssign iVar (PhpInt 0)
                  , PhpWhile (PhpBinOp "<" (PhpVar iVar) (PhpVar lenVar))
                      ( [ PhpAssign inVar (PhpArrayIndex (PhpVar xsVar) (PhpVar iVar)) ]
                          <> resIn.stmts
                          <> [ PhpAssign outP resIn.expr ]
                          <> resOut.stmts
                          <> [ pushStmt outVar resOut.expr, incStmt iVar ]
                      )
                  , PhpReturn (PhpVar outVar)
                  ]
              in
                Just
                  { stmts: []
                  , expr: PhpFunction useVars [ { name: xsVar, type_: "" } ] "" fnBody
                  , nextId: resOut.nextId
                  }
        _, _ -> Nothing

buildFusedFoldClosure
  :: Translate
  -> TranslationContext
  -> Int
  -> TcoExpr
  -> TcoExpr
  -> ( TranslationContext
       -> Int
       -> PhpExpr
       -> PhpExpr
       -> { stmts :: Array PhpExpr, accVar :: String, nextId :: Int }
     )
  -> TranslationResult
buildFusedFoldClosure translate ctx nextId wholeExpr initArg emitLoop =
  let
    resInit = translateValue translate ctx nextId initArg
    baseId = resInit.nextId
    xsVar = "__al_xs_" <> show baseId
    initNeedBind = case resInit.expr of
      PhpInt _ -> false
      PhpNumber _ -> false
      PhpString _ -> false
      PhpBoolean _ -> false
      PhpNull -> false
      PhpGlobalVar _ _ -> false
      _ -> true
    initVar = "__al_init_" <> show baseId
    initStmts =
      if initNeedBind then resInit.stmts <> [ PhpAssign initVar resInit.expr ] else resInit.stmts
    initExprInClosure = if initNeedBind then PhpVar initVar else resInit.expr
    baseCaps = closureCaptures ctx wholeExpr
    useVars =
      if initNeedBind then
        Array.fromFoldable (Set.insert initVar (Set.fromFoldable baseCaps))
      else
        baseCaps
    loopRes = emitLoop ctx (baseId + 1) initExprInClosure (PhpVar xsVar)
  in
    { stmts: initStmts
    , expr: PhpFunction useVars [ { name: xsVar, type_: "" } ] ""
        (loopRes.stmts <> [ PhpReturn (PhpVar loopRes.accVar) ])
    , nextId: loopRes.nextId
    }

lowerCompose2
  :: Translate -> TranslationContext -> Int -> TcoExpr -> TcoExpr -> TcoExpr -> TranslationResult
lowerCompose2 translate ctx nextId wholeExpr f g =
  let
    resF = translateValue translate ctx nextId f
    resG = translateValue translate ctx resF.nextId g
    baseId = resG.nextId
    xVar = "__cmp_x_" <> show baseId
    bindOperand suffix expr = case expr of
      PhpVar v -> { stmts: [], ref: expr, cap: Just v }
      PhpGlobalVar _ _ -> { stmts: [], ref: expr, cap: Nothing }
      _ ->
        let
          tmp = "__cmp_" <> suffix <> "_" <> show baseId
        in
          { stmts: [ PhpAssign tmp expr ], ref: PhpVar tmp, cap: Just tmp }
    bf = bindOperand "f" resF.expr
    bg = bindOperand "g" resG.expr
    caps = Array.fromFoldable $ Set.fromFoldable $ Array.catMaybes [ bf.cap, bg.cap ]
    retType = case getRetType 1 (extractFuncType wholeExpr) of
      "" -> getRetType 1 (extractFuncType f)
      r -> r
  in
    { stmts: resF.stmts <> resG.stmts <> bf.stmts <> bg.stmts
    , expr: PhpFunction caps [ { name: xVar, type_: "" } ] retType
        [ PhpReturn (PhpCall bf.ref [ PhpCall bg.ref [ PhpVar xVar ] ]) ]
    , nextId: baseId + 1
    }

--------------------------------------------------------------------------------
-- AST Matching & Tuple Escape Analysis Helpers
--------------------------------------------------------------------------------

peelTco :: TcoExpr -> BackendSyntax TcoExpr
peelTco (TcoExpr _ syntax) = case syntax of
  Typed _ inner -> peelTco inner
  Syn.TypeApp inner _ -> peelTco inner
  other -> other

flattenAnyCall :: TcoExpr -> Tuple TcoExpr (Array TcoExpr)
flattenAnyCall expr = case peelTco expr of
  App fn args ->
    let
      Tuple innerFn innerArgs = flattenAnyCall fn
    in
      Tuple innerFn (innerArgs <> NEA.toArray args)
  UncurriedApp fn args ->
    let
      Tuple innerFn innerArgs = flattenAnyCall fn
    in
      Tuple innerFn (innerArgs <> args)
  _ -> Tuple expr []

split2 :: Array TcoExpr -> Maybe { a :: TcoExpr, b :: TcoExpr, extra :: Array TcoExpr }
split2 args = case Array.uncons args of
  Just { head: a, tail: t1 } -> case Array.uncons t1 of
    Just { head: b, tail: extra } -> Just { a, b, extra }
    Nothing -> Nothing
  Nothing -> Nothing

split3
  :: Array TcoExpr -> Maybe { a :: TcoExpr, b :: TcoExpr, c :: TcoExpr, extra :: Array TcoExpr }
split3 args = case Array.uncons args of
  Just { head: a, tail: t1 } -> case Array.uncons t1 of
    Just { head: b, tail: t2 } -> case Array.uncons t2 of
      Just { head: c, tail: extra } -> Just { a, b, c, extra }
      Nothing -> Nothing
    Nothing -> Nothing
  Nothing -> Nothing

split4
  :: Array TcoExpr
  -> Maybe { a :: TcoExpr, b :: TcoExpr, c :: TcoExpr, d :: TcoExpr, extra :: Array TcoExpr }
split4 args = case Array.uncons args of
  Just { head: a, tail: t1 } -> case Array.uncons t1 of
    Just { head: b, tail: t2 } -> case Array.uncons t2 of
      Just { head: c, tail: t3 } -> case Array.uncons t3 of
        Just { head: d, tail: extra } -> Just { a, b, c, d, extra }
        Nothing -> Nothing
      Nothing -> Nothing
    Nothing -> Nothing
  Nothing -> Nothing

split5
  :: Array TcoExpr
  -> Maybe
       { a :: TcoExpr
       , b :: TcoExpr
       , c :: TcoExpr
       , d :: TcoExpr
       , e :: TcoExpr
       , extra :: Array TcoExpr
       }
split5 args = case Array.uncons args of
  Just { head: a, tail: t1 } -> case Array.uncons t1 of
    Just { head: b, tail: t2 } -> case Array.uncons t2 of
      Just { head: c, tail: t3 } -> case Array.uncons t3 of
        Just { head: d, tail: t4 } -> case Array.uncons t4 of
          Just { head: e, tail: extra } -> Just { a, b, c, d, e, extra }
          Nothing -> Nothing
        Nothing -> Nothing
      Nothing -> Nothing
    Nothing -> Nothing
  Nothing -> Nothing

--------------------------------------------------------------------------------
-- Array sortWith (stable Schwartzian), nub/nubBy (O(N) hash dedup), foldM
--------------------------------------------------------------------------------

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
    keyBuild = case matchOneArgAbs keyFn of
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

data FoldMKind = FoldMEither | FoldMMaybe | FoldMIdentity

matchFoldMKind :: TcoExpr -> Maybe FoldMKind
matchFoldMKind expr
  | isQualified "Data.Either" "monadEither" expr = Just FoldMEither
  | isQualified "Data.Maybe" "monadMaybe" expr = Just FoldMMaybe
  | isQualified "Data.Identity" "monadIdentity" expr = Just FoldMIdentity
  | otherwise = Nothing

lowerFoldMArray
  :: Translate
  -> TranslationContext
  -> Int
  -> FoldMKind
  -> TcoExpr
  -> TcoExpr
  -> TcoExpr
  -> TranslationResult
lowerFoldMArray translate ctx nextId FoldMIdentity fn initArg xs =
  case matchTwoArgAbs fn of
    Just abs2 -> lowerFoldlArray translate ctx nextId abs2 initArg xs
    Nothing -> lowerFoldlArrayVar translate ctx nextId fn initArg xs
lowerFoldMArray translate ctx nextId mKind fn initArg xs =
  let
    resInit = translateValue translate ctx nextId initArg
    resXs = translateValue translate ctx resInit.nextId xs
    baseId = resXs.nextId
    accVar = "__fm_acc_" <> show baseId
    srcVar = "__fm_src_" <> show baseId
    lenVar = "__fm_len_" <> show baseId
    iVar = "__fm_i_" <> show baseId
    resVar = "__fm_res_" <> show baseId
    nextLabel = "fm_next_" <> show baseId
    doneLabel = "fm_done_" <> show baseId
    wrapSuccess v = case mKind of
      FoldMEither -> PhpNew rightClass [ v ]
      FoldMMaybe -> PhpNew justClass [ v ]
      FoldMIdentity -> v
  in
    case matchTwoArgAbs fn of
      Just abs2 ->
        let
          oldAcc = localId abs2.p1Id abs2.p1Lvl
          oldX = localId abs2.p2Id abs2.p2Lvl
          xVar = oldX <> "_" <> show (baseId + 1)
          bodyCtx = (valueContext ctx)
            { boundVars = Map.insert oldX xVar (Map.insert oldAcc accVar ctx.boundVars)
            , scalarRecordVars = Map.delete oldX (Map.delete oldAcc ctx.scalarRecordVars)
            }
          stepRes = translateFoldMStep translate bodyCtx mKind accVar resVar nextLabel doneLabel
            (baseId + 2)
            abs2.body
        in
          { stmts:
              resInit.stmts <> resXs.stmts <>
                [ PhpAssign accVar resInit.expr
                , PhpAssign srcVar resXs.expr
                , PhpAssign lenVar (PhpNamedCall "\\count" [ PhpVar srcVar ])
                , PhpAssign iVar (PhpInt 0)
                , PhpAssign resVar PhpNull
                , PhpWhile (PhpBinOp "<" (PhpVar iVar) (PhpVar lenVar))
                    ( [ PhpAssign xVar (PhpArrayIndex (PhpVar srcVar) (PhpVar iVar)) ]
                        <> stepRes.stmts
                        <> [ PhpLabel nextLabel, incStmt iVar ]
                    )
                , PhpAssign resVar (wrapSuccess (PhpVar accVar))
                , PhpLabel doneLabel
                ]
          , expr: PhpVar resVar
          , nextId: stepRes.nextId
          }
      Nothing ->
        let
          resFn = translateValue translate ctx (baseId + 1) fn
          fnVar = "__fm_fn_" <> show resFn.nextId
          stepVar = "__fm_step_" <> show resFn.nextId
          dispatch = case mKind of
            FoldMEither ->
              [ PhpIf (PhpInstanceOf (PhpVar stepVar) leftClass)
                  [ PhpAssign resVar (PhpVar stepVar), PhpGoto doneLabel ]
                  []
              , PhpAssign accVar (PhpPropertyAccess (PhpVar stepVar) "value0")
              ]
            FoldMMaybe ->
              [ PhpIf (PhpInstanceOf (PhpVar stepVar) nothingClass)
                  [ PhpAssign resVar (nothingInstance), PhpGoto doneLabel ]
                  []
              , PhpAssign accVar (PhpPropertyAccess (PhpVar stepVar) "value0")
              ]
            FoldMIdentity -> [ PhpAssign accVar (PhpVar stepVar) ]
        in
          { stmts:
              resInit.stmts <> resXs.stmts <> resFn.stmts <>
                [ PhpAssign fnVar resFn.expr
                , PhpAssign accVar resInit.expr
                , PhpAssign srcVar resXs.expr
                , PhpAssign lenVar (PhpNamedCall "\\count" [ PhpVar srcVar ])
                , PhpAssign iVar (PhpInt 0)
                , PhpAssign resVar PhpNull
                , PhpWhile (PhpBinOp "<" (PhpVar iVar) (PhpVar lenVar))
                    ( [ PhpAssign stepVar
                          ( PhpCall (PhpVar fnVar)
                              [ PhpVar accVar, PhpArrayIndex (PhpVar srcVar) (PhpVar iVar) ]
                          )
                      ]
                        <> dispatch
                        <> [ incStmt iVar ]
                    )
                , PhpAssign resVar (wrapSuccess (PhpVar accVar))
                , PhpLabel doneLabel
                ]
          , expr: PhpVar resVar
          , nextId: resFn.nextId + 1
          }

translateFoldMStep
  :: Translate
  -> TranslationContext
  -> FoldMKind
  -> String
  -> String
  -> String
  -> String
  -> Int
  -> TcoExpr
  -> { stmts :: Array PhpExpr, nextId :: Int }
translateFoldMStep translate ctx mKind accVar resVar nextLabel doneLabel nextId expr =
  case peelTco expr of
    Let ident lvl val body ->
      if totalUsagesOf (TcoLocal ident lvl) (tcoAnalysisOf body) == 0 then
        translateFoldMStep translate ctx mKind accVar resVar nextLabel doneLabel nextId body
      else
        let
          oldName = localId ident lvl
          varName = oldName <> "_" <> show nextId
          resVal = translateValue translate ctx nextId val
          newCtx = ctx
            { boundVars = Map.insert oldName varName ctx.boundVars
            , scalarRecordVars = Map.delete oldName ctx.scalarRecordVars
            }
          resBody = translateFoldMStep translate newCtx mKind accVar resVar nextLabel doneLabel
            (resVal.nextId + 1)
            body
        in
          { stmts: resVal.stmts <> [ PhpAssign varName resVal.expr ] <> resBody.stmts
          , nextId: resBody.nextId
          }
    Branch pairs def ->
      let
        acc = foldl
          ( \a (Pair condExpr branchBody) ->
              let
                resCond = translateValue translate ctx a.nextId condExpr
                resB = translateFoldMStep translate ctx mKind accVar resVar nextLabel doneLabel
                  resCond.nextId
                  branchBody
              in
                { stmts: a.stmts <> resCond.stmts <> [ PhpIf resCond.expr resB.stmts [] ]
                , nextId: resB.nextId
                }
          )
          { stmts: [], nextId }
          (NEA.toArray pairs)
        resDef = translateFoldMStep translate ctx mKind accVar resVar nextLabel doneLabel
          acc.nextId
          def
      in
        { stmts: acc.stmts <> resDef.stmts, nextId: resDef.nextId }
    Fail msg ->
      { stmts: [ PhpThrow (PhpRaw ("\"" <> msg <> " at \" . __FILE__ . \":\" . __LINE__")) ]
      , nextId
      }
    other -> case mKind, other of
      FoldMEither,
      CtorSaturated (Qualified (Just (ModuleName "Data.Either")) (Ident "Right")) _ _ _
        [ Tuple _ v ] ->
        let
          res = translateValue translate ctx nextId v
        in
          { stmts: res.stmts <> [ PhpAssign accVar res.expr, PhpGoto nextLabel ]
          , nextId: res.nextId
          }
      FoldMEither,
      CtorSaturated (Qualified (Just (ModuleName "Data.Either")) (Ident "Left")) _ _ _
        [ Tuple _ e ] ->
        let
          res = translateValue translate ctx nextId e
        in
          { stmts: res.stmts <>
              [ PhpAssign resVar (PhpNew leftClass [ res.expr ]), PhpGoto doneLabel ]
          , nextId: res.nextId
          }
      FoldMMaybe,
      CtorSaturated (Qualified (Just (ModuleName "Data.Maybe")) (Ident "Just")) _ _ _
        [ Tuple _ v ] ->
        let
          res = translateValue translate ctx nextId v
        in
          { stmts: res.stmts <> [ PhpAssign accVar res.expr, PhpGoto nextLabel ]
          , nextId: res.nextId
          }
      FoldMMaybe,
      CtorSaturated (Qualified (Just (ModuleName "Data.Maybe")) (Ident "Nothing")) _ _ _ [] ->
        { stmts: [ PhpAssign resVar (nothingInstance), PhpGoto doneLabel ]
        , nextId
        }
      _, _ ->
        let
          res = translateValue translate ctx nextId expr
          tmp = "__fm_dyn_" <> show res.nextId
          stmts = case mKind of
            FoldMEither ->
              res.stmts <>
                [ PhpAssign tmp res.expr
                , PhpIf (PhpInstanceOf (PhpVar tmp) leftClass)
                    [ PhpAssign resVar (PhpVar tmp), PhpGoto doneLabel ]
                    []
                , PhpAssign accVar (PhpPropertyAccess (PhpVar tmp) "value0")
                , PhpGoto nextLabel
                ]
            FoldMMaybe ->
              res.stmts <>
                [ PhpAssign tmp res.expr
                , PhpIf (PhpInstanceOf (PhpVar tmp) nothingClass)
                    [ PhpAssign resVar (nothingInstance), PhpGoto doneLabel ]
                    []
                , PhpAssign accVar (PhpPropertyAccess (PhpVar tmp) "value0")
                , PhpGoto nextLabel
                ]
            FoldMIdentity ->
              res.stmts <> [ PhpAssign accVar res.expr, PhpGoto nextLabel ]
        in
          { stmts, nextId: res.nextId + 1 }

isQualified :: String -> String -> TcoExpr -> Boolean
isQualified modName ident expr = case peelTco expr of
  Var (Qualified (Just (ModuleName m)) (Ident n)) -> m == modName && n == ident
  _ -> false

--------------------------------------------------------------------------------
-- Enum.enumFromTo & single-pass Data.List loops
--------------------------------------------------------------------------------

lowerEnumFromToIntArray
  :: Translate -> TranslationContext -> Int -> TcoExpr -> TcoExpr -> TranslationResult
lowerEnumFromToIntArray translate ctx nextId lo hi =
  let
    resLo = translateValue translate ctx nextId lo
    resHi = translateValue translate ctx resLo.nextId hi
  in
    { stmts: resLo.stmts <> resHi.stmts
    , expr: PhpNamedCall "\\range" [ resLo.expr, resHi.expr ]
    , nextId: resHi.nextId
    }

lowerEnumFromToIntList
  :: Translate -> TranslationContext -> Int -> TcoExpr -> TcoExpr -> TranslationResult
lowerEnumFromToIntList translate ctx nextId lo hi =
  let
    resLo = translateValue translate ctx nextId lo
    resHi = translateValue translate ctx resLo.nextId hi
    baseId = resHi.nextId
    loVar = "__ef_lo_" <> show baseId
    hiVar = "__ef_hi_" <> show baseId
    curVar = "__ef_cur_" <> show baseId
    accVar = "__ef_acc_" <> show baseId
  in
    { stmts:
        resLo.stmts <> resHi.stmts <>
          [ PhpAssign loVar resLo.expr
          , PhpAssign hiVar resHi.expr
          , PhpAssign accVar (nilInstance)
          , PhpIf (PhpBinOp "<=" (PhpVar loVar) (PhpVar hiVar))
              [ PhpAssign curVar (PhpVar hiVar)
              , PhpWhile (PhpBinOp ">=" (PhpVar curVar) (PhpVar loVar))
                  [ PhpAssign accVar (PhpNew consClass [ PhpVar curVar, PhpVar accVar ])
                  , decStmt curVar
                  ]
              ]
              [ PhpAssign curVar (PhpVar hiVar)
              , PhpWhile (PhpBinOp "<=" (PhpVar curVar) (PhpVar loVar))
                  [ PhpAssign accVar (PhpNew consClass [ PhpVar curVar, PhpVar accVar ])
                  , incStmt curVar
                  ]
              ]
          ]
    , expr: PhpVar accVar
    , nextId: baseId + 1
    }

lowerListMap
  :: Translate -> TranslationContext -> Int -> OneArgAbs -> TcoExpr -> TranslationResult
lowerListMap translate ctx nextId mapAbs xs =
  case matchCall2 "Data.List" "filter" xs of
    Just { a: predFn, b: innerXs } | Just predAbs <- matchOneArgAbs predFn ->
      let
        resXs = translateValue translate ctx nextId innerXs
        baseId = resXs.nextId
        curVar = "__ll_cur_" <> show baseId
        headVar = "__ll_head_" <> show baseId
        tailVar = "__ll_tail_" <> show baseId
        nodeVar = "__ll_node_" <> show baseId
        elVar = "__ll_el_" <> show baseId
        oldP = localId predAbs.pId predAbs.pLvl
        predCtx = (valueContext ctx)
          { boundVars = Map.insert oldP elVar ctx.boundVars
          , scalarRecordVars = Map.delete oldP ctx.scalarRecordVars
          }
        resPred = translateValue translate predCtx (baseId + 1) predAbs.body
        oldM = localId mapAbs.pId mapAbs.pLvl
        mapCtx = (valueContext ctx)
          { boundVars = Map.insert oldM elVar ctx.boundVars
          , scalarRecordVars = Map.delete oldM ctx.scalarRecordVars
          }
        resMap = translateValue translate mapCtx resPred.nextId mapAbs.body
      in
        { stmts:
            resXs.stmts <>
              [ PhpAssign curVar resXs.expr
              , PhpAssign headVar (PhpNew consClass [ PhpNull, nilInstance ])
              , PhpAssign tailVar (PhpVar headVar)
              , PhpWhile (PhpInstanceOf (PhpVar curVar) consClass)
                  ( [ PhpAssign elVar (PhpPropertyAccess (PhpVar curVar) "value0") ]
                      <> resPred.stmts
                      <>
                        [ PhpIf resPred.expr
                            ( resMap.stmts <>
                                [ PhpAssign nodeVar
                                    (PhpNew consClass [ resMap.expr, nilInstance ])
                                , PhpAssignExpr (PhpPropertyAccess (PhpVar tailVar) "value1")
                                    (PhpVar nodeVar)
                                , PhpAssign tailVar (PhpVar nodeVar)
                                ]
                            )
                            []
                        , PhpAssign curVar (PhpPropertyAccess (PhpVar curVar) "value1")
                        ]
                  )
              ]
        , expr: PhpPropertyAccess (PhpVar headVar) "value1"
        , nextId: resMap.nextId
        }
    _ ->
      let
        resXs = translateValue translate ctx nextId xs
        baseId = resXs.nextId
        curVar = "__ll_cur_" <> show baseId
        headVar = "__ll_head_" <> show baseId
        tailVar = "__ll_tail_" <> show baseId
        nodeVar = "__ll_node_" <> show baseId
        oldX = localId mapAbs.pId mapAbs.pLvl
        xVar = oldX <> "_" <> show (baseId + 1)
        bodyCtx = (valueContext ctx)
          { boundVars = Map.insert oldX xVar ctx.boundVars
          , scalarRecordVars = Map.delete oldX ctx.scalarRecordVars
          }
        resBody = translateValue translate bodyCtx (baseId + 2) mapAbs.body
      in
        { stmts:
            resXs.stmts <>
              [ PhpAssign curVar resXs.expr
              , PhpAssign headVar (PhpNew consClass [ PhpNull, nilInstance ])
              , PhpAssign tailVar (PhpVar headVar)
              , PhpWhile (PhpInstanceOf (PhpVar curVar) consClass)
                  ( [ PhpAssign xVar (PhpPropertyAccess (PhpVar curVar) "value0") ]
                      <> resBody.stmts
                      <>
                        [ PhpAssign nodeVar (PhpNew consClass [ resBody.expr, nilInstance ])
                        , PhpAssignExpr (PhpPropertyAccess (PhpVar tailVar) "value1")
                            (PhpVar nodeVar)
                        , PhpAssign tailVar (PhpVar nodeVar)
                        , PhpAssign curVar (PhpPropertyAccess (PhpVar curVar) "value1")
                        ]
                  )
              ]
        , expr: PhpPropertyAccess (PhpVar headVar) "value1"
        , nextId: resBody.nextId
        }

lowerListFilter
  :: Translate -> TranslationContext -> Int -> OneArgAbs -> TcoExpr -> TranslationResult
lowerListFilter translate ctx nextId predAbs xs =
  let
    resXs = translateValue translate ctx nextId xs
    baseId = resXs.nextId
    curVar = "__ll_cur_" <> show baseId
    headVar = "__ll_head_" <> show baseId
    tailVar = "__ll_tail_" <> show baseId
    nodeVar = "__ll_node_" <> show baseId
    oldX = localId predAbs.pId predAbs.pLvl
    xVar = oldX <> "_" <> show (baseId + 1)
    bodyCtx = (valueContext ctx)
      { boundVars = Map.insert oldX xVar ctx.boundVars
      , scalarRecordVars = Map.delete oldX ctx.scalarRecordVars
      }
    resCond = translateValue translate bodyCtx (baseId + 2) predAbs.body
  in
    { stmts:
        resXs.stmts <>
          [ PhpAssign curVar resXs.expr
          , PhpAssign headVar (PhpNew consClass [ PhpNull, nilInstance ])
          , PhpAssign tailVar (PhpVar headVar)
          , PhpWhile (PhpInstanceOf (PhpVar curVar) consClass)
              ( [ PhpAssign xVar (PhpPropertyAccess (PhpVar curVar) "value0") ]
                  <> resCond.stmts
                  <>
                    [ PhpIf resCond.expr
                        [ PhpAssign nodeVar (PhpNew consClass [ PhpVar xVar, nilInstance ])
                        , PhpAssignExpr (PhpPropertyAccess (PhpVar tailVar) "value1")
                            (PhpVar nodeVar)
                        , PhpAssign tailVar (PhpVar nodeVar)
                        ]
                        []
                    , PhpAssign curVar (PhpPropertyAccess (PhpVar curVar) "value1")
                    ]
              )
          ]
    , expr: PhpPropertyAccess (PhpVar headVar) "value1"
    , nextId: resCond.nextId
    }

lowerListZipWith
  :: Translate -> TranslationContext -> Int -> TwoArgAbs -> TcoExpr -> TcoExpr -> TranslationResult
lowerListZipWith translate ctx nextId zipAbs xs ys =
  let
    resXs = translateValue translate ctx nextId xs
    resYs = translateValue translate ctx resXs.nextId ys
    baseId = resYs.nextId
    curA = "__ll_ca_" <> show baseId
    curB = "__ll_cb_" <> show baseId
    headVar = "__ll_head_" <> show baseId
    tailVar = "__ll_tail_" <> show baseId
    nodeVar = "__ll_node_" <> show baseId
    oldA = localId zipAbs.p1Id zipAbs.p1Lvl
    oldB = localId zipAbs.p2Id zipAbs.p2Lvl
    aVar = oldA <> "_" <> show (baseId + 1)
    bVar = oldB <> "_" <> show (baseId + 2)
    bodyCtx = (valueContext ctx)
      { boundVars = Map.insert oldB bVar (Map.insert oldA aVar ctx.boundVars)
      , scalarRecordVars = Map.delete oldB (Map.delete oldA ctx.scalarRecordVars)
      }
    resBody = translateValue translate bodyCtx (baseId + 3) zipAbs.body
  in
    { stmts:
        resXs.stmts <> resYs.stmts <>
          [ PhpAssign curA resXs.expr
          , PhpAssign curB resYs.expr
          , PhpAssign headVar (PhpNew consClass [ PhpNull, nilInstance ])
          , PhpAssign tailVar (PhpVar headVar)
          , PhpWhile
              ( PhpBinOp "&&"
                  (PhpInstanceOf (PhpVar curA) consClass)
                  (PhpInstanceOf (PhpVar curB) consClass)
              )
              ( [ PhpAssign aVar (PhpPropertyAccess (PhpVar curA) "value0")
                , PhpAssign bVar (PhpPropertyAccess (PhpVar curB) "value0")
                ]
                  <> resBody.stmts
                  <>
                    [ PhpAssign nodeVar (PhpNew consClass [ resBody.expr, nilInstance ])
                    , PhpAssignExpr (PhpPropertyAccess (PhpVar tailVar) "value1") (PhpVar nodeVar)
                    , PhpAssign tailVar (PhpVar nodeVar)
                    , PhpAssign curA (PhpPropertyAccess (PhpVar curA) "value1")
                    , PhpAssign curB (PhpPropertyAccess (PhpVar curB) "value1")
                    ]
              )
          ]
    , expr: PhpPropertyAccess (PhpVar headVar) "value1"
    , nextId: resBody.nextId
    }

lowerListFoldl
  :: Translate -> TranslationContext -> Int -> TwoArgAbs -> TcoExpr -> TcoExpr -> TranslationResult
lowerListFoldl translate ctx nextId foldAbs initArg xs =
  case matchCall3 "Data.List" "zipWith" xs of
    Just { a: zipFn, b: xsA, c: xsB } | Just zipAbs <- matchTwoArgAbs zipFn ->
      let
        resInit = translateValue translate ctx nextId initArg
        resA = translateValue translate ctx resInit.nextId xsA
        resB = translateValue translate ctx resA.nextId xsB
        baseId = resB.nextId
        accVar = "__ll_acc_" <> show baseId
        curA = "__ll_ca_" <> show baseId
        curB = "__ll_cb_" <> show baseId
        oldA = localId zipAbs.p1Id zipAbs.p1Lvl
        oldB = localId zipAbs.p2Id zipAbs.p2Lvl
        aVar = oldA <> "_" <> show (baseId + 1)
        bVar = oldB <> "_" <> show (baseId + 2)
        zipCtx = (valueContext ctx)
          { boundVars = Map.insert oldB bVar (Map.insert oldA aVar ctx.boundVars)
          , scalarRecordVars = Map.delete oldB (Map.delete oldA ctx.scalarRecordVars)
          }
        resZip = translateValue translate zipCtx (baseId + 3) zipAbs.body
        oldAcc = localId foldAbs.p1Id foldAbs.p1Lvl
        oldX = localId foldAbs.p2Id foldAbs.p2Lvl
        xVar = oldX <> "_" <> show resZip.nextId
        foldCtx = (valueContext ctx)
          { boundVars = Map.insert oldX xVar (Map.insert oldAcc accVar ctx.boundVars)
          , scalarRecordVars = Map.delete oldX (Map.delete oldAcc ctx.scalarRecordVars)
          }
        resFold = translateValue translate foldCtx (resZip.nextId + 1) foldAbs.body
      in
        { stmts:
            resInit.stmts <> resA.stmts <> resB.stmts <>
              [ PhpAssign accVar resInit.expr
              , PhpAssign curA resA.expr
              , PhpAssign curB resB.expr
              , PhpWhile
                  ( PhpBinOp "&&"
                      (PhpInstanceOf (PhpVar curA) consClass)
                      (PhpInstanceOf (PhpVar curB) consClass)
                  )
                  ( [ PhpAssign aVar (PhpPropertyAccess (PhpVar curA) "value0")
                    , PhpAssign bVar (PhpPropertyAccess (PhpVar curB) "value0")
                    ]
                      <> resZip.stmts
                      <> [ PhpAssign xVar resZip.expr ]
                      <> resFold.stmts
                      <>
                        [ PhpAssign accVar resFold.expr
                        , PhpAssign curA (PhpPropertyAccess (PhpVar curA) "value1")
                        , PhpAssign curB (PhpPropertyAccess (PhpVar curB) "value1")
                        ]
                  )
              ]
        , expr: PhpVar accVar
        , nextId: resFold.nextId
        }
    _ -> case matchCall2 "Data.List.Types" "listMap" xs of
      Just { a: mapFn, b: srcList } | Just mapAbs <- matchOneArgAbs mapFn ->
        let
          resInit = translateValue translate ctx nextId initArg
          resXs = translateValue translate ctx resInit.nextId srcList
          baseId = resXs.nextId
          accVar = "__ll_acc_" <> show baseId
          curVar = "__ll_cur_" <> show baseId
          oldM = localId mapAbs.pId mapAbs.pLvl
          mVar = oldM <> "_" <> show (baseId + 1)
          mapCtx = (valueContext ctx)
            { boundVars = Map.insert oldM mVar ctx.boundVars
            , scalarRecordVars = Map.delete oldM ctx.scalarRecordVars
            }
          resMap = translateValue translate mapCtx (baseId + 2) mapAbs.body
          oldAcc = localId foldAbs.p1Id foldAbs.p1Lvl
          oldX = localId foldAbs.p2Id foldAbs.p2Lvl
          xVar = oldX <> "_" <> show resMap.nextId
          foldCtx = (valueContext ctx)
            { boundVars = Map.insert oldX xVar (Map.insert oldAcc accVar ctx.boundVars)
            , scalarRecordVars = Map.delete oldX (Map.delete oldAcc ctx.scalarRecordVars)
            }
          resFold = translateValue translate foldCtx (resMap.nextId + 1) foldAbs.body
        in
          { stmts:
              resInit.stmts <> resXs.stmts <>
                [ PhpAssign accVar resInit.expr
                , PhpAssign curVar resXs.expr
                , PhpWhile (PhpInstanceOf (PhpVar curVar) consClass)
                    ( [ PhpAssign mVar (PhpPropertyAccess (PhpVar curVar) "value0") ]
                        <> resMap.stmts
                        <> [ PhpAssign xVar resMap.expr ]
                        <> resFold.stmts
                        <>
                          [ PhpAssign accVar resFold.expr
                          , PhpAssign curVar (PhpPropertyAccess (PhpVar curVar) "value1")
                          ]
                    )
                ]
          , expr: PhpVar accVar
          , nextId: resFold.nextId
          }
      _ ->
        let
          resInit = translateValue translate ctx nextId initArg
          resXs = translateValue translate ctx resInit.nextId xs
          baseId = resXs.nextId
          accVar = "__ll_acc_" <> show baseId
          curVar = "__ll_cur_" <> show baseId
          oldAcc = localId foldAbs.p1Id foldAbs.p1Lvl
          oldX = localId foldAbs.p2Id foldAbs.p2Lvl
          xVar = oldX <> "_" <> show (baseId + 1)
          bodyCtx = (valueContext ctx)
            { boundVars = Map.insert oldX xVar (Map.insert oldAcc accVar ctx.boundVars)
            , scalarRecordVars = Map.delete oldX (Map.delete oldAcc ctx.scalarRecordVars)
            }
          resBody = translateValue translate bodyCtx (baseId + 2) foldAbs.body
        in
          { stmts:
              resInit.stmts <> resXs.stmts <>
                [ PhpAssign accVar resInit.expr
                , PhpAssign curVar resXs.expr
                , PhpWhile (PhpInstanceOf (PhpVar curVar) consClass)
                    ( [ PhpAssign xVar (PhpPropertyAccess (PhpVar curVar) "value0") ]
                        <> resBody.stmts
                        <>
                          [ PhpAssign accVar resBody.expr
                          , PhpAssign curVar (PhpPropertyAccess (PhpVar curVar) "value1")
                          ]
                    )
                ]
          , expr: PhpVar accVar
          , nextId: resBody.nextId
          }

matchCall3 :: String -> String -> TcoExpr -> Maybe { a :: TcoExpr, b :: TcoExpr, c :: TcoExpr }
matchCall3 modName fnName expr = case flattenAnyCall expr of
  Tuple head [ a, b, c ] -> case peelTco head of
    Var (Qualified (Just (ModuleName m)) (Ident n)) | m == modName && n == fnName ->
      Just { a, b, c }
    _ -> Nothing
  _ -> Nothing

matchCall1 :: String -> String -> TcoExpr -> Maybe TcoExpr
matchCall1 modName fnName expr = case flattenAnyCall expr of
  Tuple head [ a ] -> case peelTco head of
    Var (Qualified (Just (ModuleName m)) (Ident n)) | m == modName && n == fnName -> Just a
    _ -> Nothing
  _ -> Nothing

matchCall2 :: String -> String -> TcoExpr -> Maybe { a :: TcoExpr, b :: TcoExpr }
matchCall2 modName fnName expr = case flattenAnyCall expr of
  Tuple head [ a, b ] -> case peelTco head of
    Var (Qualified (Just (ModuleName m)) (Ident n)) | m == modName && n == fnName ->
      Just { a, b }
    _ -> Nothing
  _ -> Nothing

isTupleCtor :: TcoExpr -> Boolean
isTupleCtor expr = case peelTco expr of
  Var (Qualified (Just (ModuleName "Data.Tuple")) (Ident "Tuple")) -> true
  _ -> false

isTopLevelVar :: TcoExpr -> Boolean
isTopLevelVar expr = case peelTco expr of
  Var (Qualified (Just _) _) -> true
  _ -> false

lowerArrayMapVar
  :: Translate -> TranslationContext -> Int -> TcoExpr -> TcoExpr -> TranslationResult
lowerArrayMapVar translate ctx nextId fn xs =
  let
    resFn = translateValue translate ctx nextId fn
    resXs = translateValue translate ctx resFn.nextId xs
    baseId = resXs.nextId
    srcVar = "__al_src_" <> show baseId
    lenVar = "__al_len_" <> show baseId
    outVar = "__al_out_" <> show baseId
    iVar = "__al_i_" <> show baseId
  in
    { stmts:
        resFn.stmts <> resXs.stmts <>
          [ PhpAssign srcVar resXs.expr
          , normalizeIterableStmt srcVar
          , PhpAssign lenVar (PhpNamedCall "\\count" [ PhpVar srcVar ])
          , PhpAssign outVar (PhpArray [])
          , PhpAssign iVar (PhpInt 0)
          , PhpWhile (PhpBinOp "<" (PhpVar iVar) (PhpVar lenVar))
              [ pushStmt outVar (PhpCall resFn.expr [ PhpArrayIndex (PhpVar srcVar) (PhpVar iVar) ])
              , incStmt iVar
              ]
          ]
    , expr: PhpVar outVar
    , nextId: baseId + 1
    }

lowerFoldlArrayVar
  :: Translate -> TranslationContext -> Int -> TcoExpr -> TcoExpr -> TcoExpr -> TranslationResult
lowerFoldlArrayVar translate ctx nextId fn initArg xs =
  let
    resFn = translateValue translate ctx nextId fn
    resInit = translateValue translate ctx resFn.nextId initArg
    resXs = translateValue translate ctx resInit.nextId xs
    baseId = resXs.nextId
    accVar = "__al_acc_" <> show baseId
    srcVar = "__al_src_" <> show baseId
    lenVar = "__al_len_" <> show baseId
    iVar = "__al_i_" <> show baseId
  in
    { stmts:
        resFn.stmts <> resInit.stmts <> resXs.stmts <>
          [ PhpAssign accVar resInit.expr
          , PhpAssign srcVar resXs.expr
          , PhpIf
              (PhpRaw ("!(\\is_array($" <> srcVar <> ") && \\array_is_list($" <> srcVar <> "))"))
              [ PhpAssign accVar
                  ( PhpCall (PhpGlobalVar (Just [ "Data", "Foldable" ]) "foldlArray")
                      [ resFn.expr, PhpVar accVar, PhpVar srcVar ]
                  )
              ]
              [ PhpAssign lenVar (PhpNamedCall "\\count" [ PhpVar srcVar ])
              , PhpAssign iVar (PhpInt 0)
              , PhpWhile (PhpBinOp "<" (PhpVar iVar) (PhpVar lenVar))
                  [ PhpAssign accVar
                      ( PhpCall resFn.expr
                          [ PhpVar accVar, PhpArrayIndex (PhpVar srcVar) (PhpVar iVar) ]
                      )
                  , incStmt iVar
                  ]
              ]
          ]
    , expr: PhpVar accVar
    , nextId: baseId + 1
    }

lowerFoldrArrayVar
  :: Translate -> TranslationContext -> Int -> TcoExpr -> TcoExpr -> TcoExpr -> TranslationResult
lowerFoldrArrayVar translate ctx nextId fn initArg xs =
  let
    resFn = translateValue translate ctx nextId fn
    resInit = translateValue translate ctx resFn.nextId initArg
    resXs = translateValue translate ctx resInit.nextId xs
    baseId = resXs.nextId
    accVar = "__al_acc_" <> show baseId
    srcVar = "__al_src_" <> show baseId
    iVar = "__al_i_" <> show baseId
  in
    { stmts:
        resFn.stmts <> resInit.stmts <> resXs.stmts <>
          [ PhpAssign accVar resInit.expr
          , PhpAssign srcVar resXs.expr
          , PhpIf
              (PhpRaw ("!(\\is_array($" <> srcVar <> ") && \\array_is_list($" <> srcVar <> "))"))
              [ PhpAssign accVar
                  ( PhpCall (PhpGlobalVar (Just [ "Data", "Foldable" ]) "foldrArray")
                      [ resFn.expr, PhpVar accVar, PhpVar srcVar ]
                  )
              ]
              [ PhpAssign iVar (PhpBinOp "-" (PhpNamedCall "\\count" [ PhpVar srcVar ]) (PhpInt 1))
              , PhpWhile (PhpBinOp ">=" (PhpVar iVar) (PhpInt 0))
                  [ PhpAssign accVar
                      ( PhpCall resFn.expr
                          [ PhpArrayIndex (PhpVar srcVar) (PhpVar iVar), PhpVar accVar ]
                      )
                  , decStmt iVar
                  ]
              ]
          ]
    , expr: PhpVar accVar
    , nextId: baseId + 1
    }

lowerZipWithVar
  :: Translate -> TranslationContext -> Int -> TcoExpr -> TcoExpr -> TcoExpr -> TranslationResult
lowerZipWithVar translate ctx nextId fn xs ys =
  let
    resFn = translateValue translate ctx nextId fn
    resXs = translateValue translate ctx resFn.nextId xs
    resYs = translateValue translate ctx resXs.nextId ys
    baseId = resYs.nextId
    xsVar = "__al_xs_" <> show baseId
    ysVar = "__al_ys_" <> show baseId
    lenVar = "__al_len_" <> show baseId
    outVar = "__al_out_" <> show baseId
    iVar = "__al_i_" <> show baseId
  in
    { stmts:
        resFn.stmts <> resXs.stmts <> resYs.stmts <>
          [ PhpAssign xsVar resXs.expr
          , PhpAssign ysVar resYs.expr
          , PhpAssign lenVar
              ( PhpNamedCall "\\min"
                  [ PhpNamedCall "\\count" [ PhpVar xsVar ]
                  , PhpNamedCall "\\count" [ PhpVar ysVar ]
                  ]
              )
          , PhpAssign outVar (PhpArray [])
          , PhpAssign iVar (PhpInt 0)
          , PhpWhile (PhpBinOp "<" (PhpVar iVar) (PhpVar lenVar))
              [ pushStmt outVar
                  ( PhpCall resFn.expr
                      [ PhpArrayIndex (PhpVar xsVar) (PhpVar iVar)
                      , PhpArrayIndex (PhpVar ysVar) (PhpVar iVar)
                      ]
                  )
              , incStmt iVar
              ]
          ]
    , expr: PhpVar outVar
    , nextId: baseId + 1
    }

matchOneArgAbs :: TcoExpr -> Maybe OneArgAbs
matchOneArgAbs expr = case peelTco expr of
  Abs params body -> case NEA.toArray params of
    [ Tuple pId pLvl ] -> Just { pId, pLvl, body }
    _ -> Nothing
  UncurriedAbs [ Tuple pId pLvl ] body -> Just { pId, pLvl, body }
  _ -> Nothing

matchTwoArgAbs :: TcoExpr -> Maybe TwoArgAbs
matchTwoArgAbs expr = case peelTco expr of
  Abs params body -> case NEA.toArray params of
    [ Tuple p1Id p1Lvl, Tuple p2Id p2Lvl ] -> Just { p1Id, p1Lvl, p2Id, p2Lvl, body }
    [ Tuple p1Id p1Lvl ] -> case matchOneArgAbs body of
      Just { pId: p2Id, pLvl: p2Lvl, body: inner } -> Just { p1Id, p1Lvl, p2Id, p2Lvl, body: inner }
      Nothing -> Nothing
    _ -> Nothing
  UncurriedAbs [ Tuple p1Id p1Lvl, Tuple p2Id p2Lvl ] body ->
    Just { p1Id, p1Lvl, p2Id, p2Lvl, body }
  _ -> Nothing

isLocalTco :: Level -> TcoExpr -> Boolean
isLocalTco target expr = case peelTco expr of
  Local _ l -> l == target
  _ -> false

onlyTupleFields :: Level -> TcoExpr -> Boolean
onlyTupleFields target expr@(TcoExpr _ syntax) = case syntax of
  Typed _ inner -> onlyTupleFields target inner
  Syn.TypeApp inner _ -> onlyTupleFields target inner
  Accessor base
    (GetCtorField (Qualified (Just (ModuleName "Data.Tuple")) (Ident "Tuple")) _ _ _ prop _)
    | isLocalTco target base && (prop == "value0" || prop == "value1") ->
        true
  Local _ l | l == target ->
    false
  Let _ l val body ->
    onlyTupleFields target val && (l == target || onlyTupleFields target body)
  EffectBind _ l val body ->
    onlyTupleFields target val && (l == target || onlyTupleFields target body)
  Abs _ _ ->
    countTcoLevel target expr == 0
  UncurriedAbs _ _ ->
    countTcoLevel target expr == 0
  UncurriedEffectAbs _ _ ->
    countTcoLevel target expr == 0
  EffectDefer _ ->
    countTcoLevel target expr == 0
  LetRec _ _ _ ->
    countTcoLevel target expr == 0
  other ->
    foldl (\acc child -> acc && onlyTupleFields target child) true other

countTcoLevel :: Level -> TcoExpr -> Int
countTcoLevel target (TcoExpr _ syntax) = case syntax of
  Local _ l -> if l == target then 1 else 0
  Let _ l val body ->
    countTcoLevel target val + (if l == target then 0 else countTcoLevel target body)
  EffectBind _ l val body ->
    countTcoLevel target val + (if l == target then 0 else countTcoLevel target body)
  Abs params body ->
    if Array.any (\(Tuple _ l) -> l == target) (NEA.toArray params) then 0
    else countTcoLevel target body
  UncurriedAbs params body ->
    if Array.any (\(Tuple _ l) -> l == target) params then 0 else countTcoLevel target body
  UncurriedEffectAbs params body ->
    if Array.any (\(Tuple _ l) -> l == target) params then 0 else countTcoLevel target body
  LetRec l binds body ->
    if l == target then 0
    else foldl (\acc (Tuple _ v) -> acc + countTcoLevel target v) 0 (NEA.toArray binds)
      + countTcoLevel target body
  other -> foldl (\acc child -> acc + countTcoLevel target child) 0 other
