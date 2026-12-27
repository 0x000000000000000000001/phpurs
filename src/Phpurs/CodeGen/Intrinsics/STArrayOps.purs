-- | Low-level PHP lowering for `Data.Array.ST` operations on both unboxed
-- | local arrays and boxed `(object)["value" => ...]` `STArray` handles.
module Phpurs.CodeGen.Intrinsics.STArrayOps
  ( lowerClone
  , lowerFreeze
  , lowerPartialPeek
  , lowerPartialPoke
  , lowerPeekBoxed
  , lowerPoke
  , lowerPopOrShiftBoxed
  , lowerPush
  , lowerPushAll
  , lowerSplice
  , lowerThaw
  , lowerUnshiftAll
  , resolveSTArray
  ) where

import Prelude

import Data.Array as Array
import Data.Map as Map
import Data.Maybe (Maybe(..))
import Phpurs.Budget as Budget
import Phpurs.CodeGen.Context (TranslationContext, TranslationResult)
import Phpurs.CodeGen.Expr.Support (Translate, translateValue, translateValues)
import Phpurs.CodeGen.TcoHelpers (inBoundsCheck, justClass, nothingInstance, peelType)
import Phpurs.PhpAst (PhpExpr(..))
import Phpurs.PhpAst.Names (safeName)
import PureScript.Backend.Optimizer.Codegen.Tco (TcoExpr(..))
import PureScript.Backend.Optimizer.CoreFn (Literal(..))
import PureScript.Backend.Optimizer.FreeVars (localId)
import PureScript.Backend.Optimizer.Syntax (BackendSyntax(..))

type ResolvedArr =
  { stmts :: Array PhpExpr
  , arrExpr :: PhpExpr
  , pushLhs :: PhpExpr
  , indexLhs :: String -> PhpExpr
  , nextId :: Int
  }

resolveSTArray :: Translate -> TranslationContext -> Int -> TcoExpr -> ResolvedArr
resolveSTArray translate ctx nextId xs = case peelType xs of
  TcoExpr _ (Local ident level)
    | Just uVar <- Map.lookup (localId ident level) ctx.unboxedSTArrays ->
        { stmts: []
        , arrExpr: PhpVar uVar
        -- Append-LHS `$u[]` is matched by `PhpPass.StArrayHoist`.
        , pushLhs: PhpRaw ("$" <> uVar <> "[]")
        , indexLhs: \iVar -> PhpArrayIndex (PhpVar uVar) (PhpVar iVar)
        , nextId
        }
  _ ->
    let
      resXs = translateValue translate ctx nextId xs
    in
      case resXs.expr of
        PhpVar v ->
          let
            arrExpr = PhpPropertyAccess (PhpVar v) "value"
          in
            { stmts: resXs.stmts
            , arrExpr
            , pushLhs: PhpRaw ("($" <> safeName v <> ")->{'value'}[]")
            , indexLhs: \iVar -> PhpArrayIndex arrExpr (PhpVar iVar)
            , nextId: resXs.nextId
            }
        _ ->
          let
            uid = resXs.nextId
            xsVar = "__st_a_" <> show uid
            arrExpr = PhpPropertyAccess (PhpVar xsVar) "value"
          in
            { stmts: resXs.stmts <> [ PhpAssign xsVar resXs.expr ]
            , arrExpr
            , pushLhs: PhpRaw ("($" <> xsVar <> ")->{'value'}[]")
            , indexLhs: \iVar -> PhpArrayIndex arrExpr (PhpVar iVar)
            , nextId: uid + 1
            }

lowerPartialPeek
  :: Translate -> TranslationContext -> Int -> TcoExpr -> TcoExpr -> TranslationResult
lowerPartialPeek translate ctx nextId iArg xs =
  let
    resI = translateValue translate ctx nextId iArg
    arr = resolveSTArray translate ctx resI.nextId xs
  in
    { stmts: resI.stmts <> arr.stmts
    , expr: PhpArrayIndex arr.arrExpr resI.expr
    , nextId: arr.nextId
    }

lowerPartialPoke
  :: Translate
  -> TranslationContext
  -> Int
  -> Boolean
  -> TcoExpr
  -> TcoExpr
  -> TcoExpr
  -> TranslationResult
lowerPartialPoke translate ctx nextId needRes iArg valArg xs =
  let
    resI = translateValue translate ctx nextId iArg
    resV = translateValue translate ctx resI.nextId valArg
    arr = resolveSTArray translate ctx resV.nextId xs
    writeStmt = PhpAssignExpr (PhpArrayIndex arr.arrExpr resI.expr) resV.expr
  in
    { stmts: resI.stmts <> resV.stmts <> arr.stmts <> [ writeStmt ]
    , expr: if needRes then PhpInt 1 else PhpNull
    , nextId: arr.nextId
    }

lowerPeekBoxed :: Translate -> TranslationContext -> Int -> TcoExpr -> TcoExpr -> TranslationResult
lowerPeekBoxed translate ctx nextId iArg xs =
  let
    resI = translateValue translate ctx nextId iArg
    arr = resolveSTArray translate ctx resI.nextId xs
    uid = arr.nextId
    iVar = "__st_i_" <> show uid
    inBounds = inBoundsCheck (PhpVar iVar) arr.arrExpr
  in
    { stmts: resI.stmts <> arr.stmts <> [ PhpAssign iVar resI.expr ]
    , expr: PhpTernary inBounds
        (PhpNew justClass [ PhpArrayIndex arr.arrExpr (PhpVar iVar) ])
        nothingInstance
    , nextId: uid + 1
    }

lowerPopOrShiftBoxed
  :: Translate -> TranslationContext -> Int -> String -> TcoExpr -> TranslationResult
lowerPopOrShiftBoxed translate ctx nextId phpFn xs =
  let
    arr = resolveSTArray translate ctx nextId xs
  in
    { stmts: arr.stmts
    , expr: PhpTernary (PhpBinOp ">" (PhpNamedCall "\\count" [ arr.arrExpr ]) (PhpInt 0))
        (PhpNew justClass [ PhpNamedCall phpFn [ arr.arrExpr ] ])
        nothingInstance
    , nextId: arr.nextId
    }

lowerPoke
  :: Translate
  -> TranslationContext
  -> Int
  -> Boolean
  -> TcoExpr
  -> TcoExpr
  -> TcoExpr
  -> TranslationResult
lowerPoke translate ctx nextId needRes iArg valArg xs =
  let
    resI = translateValue translate ctx nextId iArg
    resV = translateValue translate ctx resI.nextId valArg
    arr = resolveSTArray translate ctx resV.nextId xs
    uid = arr.nextId
    reuseIdx = case resI.expr of
      PhpVar v | Array.null resV.stmts && Array.null arr.stmts -> Just v
      _ -> Nothing
    iVar = case reuseIdx of
      Just v -> v
      Nothing -> "__st_i_" <> show uid
    iAssign = case reuseIdx of
      Just _ -> []
      Nothing -> [ PhpAssign iVar resI.expr ]
    okVar = "__st_ok_" <> show uid
    inBounds = inBoundsCheck (PhpVar iVar) arr.arrExpr
    writeStmt = PhpAssignExpr (arr.indexLhs iVar) resV.expr
  in
    if needRes then
      { stmts: resI.stmts <> resV.stmts <> arr.stmts <> iAssign <>
          [ PhpAssign okVar (PhpBoolean false)
          , PhpIf inBounds [ writeStmt, PhpAssign okVar (PhpBoolean true) ] []
          ]
      , expr: PhpVar okVar
      , nextId: uid + 1
      }
    else
      { stmts: resI.stmts <> resV.stmts <> arr.stmts <> iAssign <>
          [ PhpIf inBounds [ writeStmt ] [] ]
      , expr: PhpNull
      , nextId: uid + 1
      }

lowerPush
  :: Translate -> TranslationContext -> Int -> Boolean -> TcoExpr -> TcoExpr -> TranslationResult
lowerPush translate ctx nextId needRes valArg xs =
  let
    resV = translateValue translate ctx nextId valArg
    arr = resolveSTArray translate ctx resV.nextId xs
  in
    { stmts: resV.stmts <> arr.stmts <> [ PhpAssignExpr arr.pushLhs resV.expr ]
    , expr: if needRes then PhpNamedCall "\\count" [ arr.arrExpr ] else PhpNull
    , nextId: arr.nextId
    }

lowerPushAll
  :: Translate -> TranslationContext -> Int -> Boolean -> TcoExpr -> TcoExpr -> TranslationResult
lowerPushAll translate ctx nextId needRes asArg xs = case peelType asArg of
  TcoExpr _ (Lit (LitArray elems)) | Array.null elems ->
    let
      arr = resolveSTArray translate ctx nextId xs
    in
      { stmts: arr.stmts
      , expr: if needRes then PhpNamedCall "\\count" [ arr.arrExpr ] else PhpNull
      , nextId: arr.nextId
      }
  -- `\array_push` returns the new array count directly, so `needRes` does not
  -- need a separate `\count` call on this variadic literal fast path.
  TcoExpr _ (Lit (LitArray elems)) | Array.length elems <= Budget.stArrayPushLiteralMax ->
    let
      resElems = translateValues translate ctx nextId elems
      arr = resolveSTArray translate ctx resElems.nextId xs
    in
      { stmts: resElems.stmts <> arr.stmts
      , expr: PhpNamedCall "\\array_push" (Array.cons arr.arrExpr resElems.exprs)
      , nextId: arr.nextId
      }
  _ ->
    let
      resAs = translateValue translate ctx nextId asArg
      arr = resolveSTArray translate ctx resAs.nextId xs
      uid = arr.nextId
      asVar = "__st_as_" <> show uid
      pushStmt = PhpIf (PhpBinOp "===" arr.arrExpr (PhpArray []))
        [ PhpAssignExpr arr.arrExpr (PhpVar asVar) ]
        -- PHP spread syntax `...$arr` has no dedicated `PhpAst` node.
        [ PhpNamedCall "\\array_push" [ arr.arrExpr, PhpRaw ("...$" <> asVar) ] ]
    in
      { stmts: resAs.stmts <> arr.stmts <> [ PhpAssign asVar resAs.expr, pushStmt ]
      , expr: if needRes then PhpNamedCall "\\count" [ arr.arrExpr ] else PhpNull
      , nextId: uid + 1
      }

lowerUnshiftAll :: Translate -> TranslationContext -> Int -> TcoExpr -> TcoExpr -> TranslationResult
lowerUnshiftAll translate ctx nextId asArg xs =
  let
    resAs = translateValue translate ctx nextId asArg
    arr = resolveSTArray translate ctx resAs.nextId xs
    uid = arr.nextId
    asVar = "__st_as_" <> show uid
  in
    { stmts: resAs.stmts <> arr.stmts <> [ PhpAssign asVar resAs.expr ]
    , expr: PhpNamedCall "\\array_unshift" [ arr.arrExpr, PhpRaw ("...$" <> asVar) ]
    , nextId: uid + 1
    }

lowerSplice
  :: Translate
  -> TranslationContext
  -> Int
  -> TcoExpr
  -> TcoExpr
  -> TcoExpr
  -> TcoExpr
  -> TranslationResult
lowerSplice translate ctx nextId iArg nArg bsArg xs =
  let
    resI = translateValue translate ctx nextId iArg
    resN = translateValue translate ctx resI.nextId nArg
    resBs = translateValue translate ctx resN.nextId bsArg
    arr = resolveSTArray translate ctx resBs.nextId xs
  in
    { stmts: resI.stmts <> resN.stmts <> resBs.stmts <> arr.stmts
    , expr: PhpNamedCall "\\array_splice" [ arr.arrExpr, resI.expr, resN.expr, resBs.expr ]
    , nextId: arr.nextId
    }

lowerFreeze :: Translate -> TranslationContext -> Int -> TcoExpr -> TranslationResult
lowerFreeze translate ctx nextId xs =
  let
    arr = resolveSTArray translate ctx nextId xs
  in
    { stmts: arr.stmts, expr: arr.arrExpr, nextId: arr.nextId }

lowerThaw :: Translate -> TranslationContext -> Int -> TcoExpr -> TranslationResult
lowerThaw translate ctx nextId xs =
  let
    resXs = translateValue translate ctx nextId xs
  in
    { stmts: resXs.stmts
    , expr: PhpAssocArray [ { key: "value", value: resXs.expr } ]
    , nextId: resXs.nextId
    }

lowerClone :: Translate -> TranslationContext -> Int -> TcoExpr -> TranslationResult
lowerClone translate ctx nextId xs =
  let
    arr = resolveSTArray translate ctx nextId xs
  in
    { stmts: arr.stmts
    , expr: PhpAssocArray [ { key: "value", value: arr.arrExpr } ]
    , nextId: arr.nextId
    }
