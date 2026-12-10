-- | Direct PHP `while` loop lowering for array zipping and unzipping
-- | (`zipWithImpl`, tuple `zip`, and `unzip`).
module Phpurs.CodeGen.Loops.ArrayLoops.Zip
  ( lowerUnzip
  , lowerZipTuple
  , lowerZipWith
  , lowerZipWithVar
  ) where

import Prelude

import Data.Tuple (Tuple(..))
import Phpurs.CodeGen.Context (TranslationContext, TranslationResult, valueContext)
import Phpurs.CodeGen.Expr.Support (Translate, translateValue)
import Phpurs.CodeGen.Loops.Common (TwoArgAbs, bindLoopVars, incStmt, pushStmt, tupleClass)
import Phpurs.PhpAst (PhpExpr(..))
import PureScript.Backend.Optimizer.Codegen.Tco (TcoExpr)
import PureScript.Backend.Optimizer.FreeVars (localId)

-- | Lower `Data.Array.zipWithImpl` for an inline 2-arg abstraction.
lowerZipWith
  :: Translate -> TranslationContext -> Int -> TwoArgAbs -> TcoExpr -> TcoExpr -> TranslationResult
lowerZipWith translate ctx nextId zipAbs xs ys =
  let
    resXs = translateValue translate ctx nextId xs
    resYs = translateValue translate ctx resXs.nextId ys
    baseId = resYs.nextId
    oldA = localId zipAbs.p1Id zipAbs.p1Lvl
    oldB = localId zipAbs.p2Id zipAbs.p2Lvl
    aVar = oldA <> "_" <> show (baseId + 1)
    bVar = oldB <> "_" <> show (baseId + 2)
    bodyCtx = bindLoopVars [ Tuple oldA aVar, Tuple oldB bVar ] (valueContext ctx)
    resBody = translateValue translate bodyCtx (baseId + 3) zipAbs.body
  in
    emitZipLoop baseId (resXs.stmts <> resYs.stmts) resXs.expr resYs.expr resBody.nextId
      \xsVar ysVar outVar iVar ->
        [ PhpAssign aVar (PhpArrayIndex (PhpVar xsVar) (PhpVar iVar))
        , PhpAssign bVar (PhpArrayIndex (PhpVar ysVar) (PhpVar iVar))
        ]
          <> resBody.stmts
          <> [ pushStmt outVar resBody.expr, incStmt iVar ]

-- | Lower `Data.Array.zipWithImpl Tuple xs ys` directly without curried wrapper calls.
lowerZipTuple :: Translate -> TranslationContext -> Int -> TcoExpr -> TcoExpr -> TranslationResult
lowerZipTuple translate ctx nextId xs ys =
  let
    resXs = translateValue translate ctx nextId xs
    resYs = translateValue translate ctx resXs.nextId ys
    baseId = resYs.nextId
  in
    emitZipLoop baseId (resXs.stmts <> resYs.stmts) resXs.expr resYs.expr (baseId + 1)
      \xsVar ysVar outVar iVar ->
        [ pushStmt outVar
            ( PhpNew tupleClass
                [ PhpArrayIndex (PhpVar xsVar) (PhpVar iVar)
                , PhpArrayIndex (PhpVar ysVar) (PhpVar iVar)
                ]
            )
        , incStmt iVar
        ]

-- | Lower `Data.Array.zipWithImpl fn xs ys` when `fn` is a top-level function ref.
lowerZipWithVar
  :: Translate -> TranslationContext -> Int -> TcoExpr -> TcoExpr -> TcoExpr -> TranslationResult
lowerZipWithVar translate ctx nextId fn xs ys =
  let
    resFn = translateValue translate ctx nextId fn
    resXs = translateValue translate ctx resFn.nextId xs
    resYs = translateValue translate ctx resXs.nextId ys
    baseId = resYs.nextId
  in
    emitZipLoop baseId (resFn.stmts <> resXs.stmts <> resYs.stmts) resXs.expr resYs.expr
      (baseId + 1)
      \xsVar ysVar outVar iVar ->
        [ pushStmt outVar
            ( PhpCall resFn.expr
                [ PhpArrayIndex (PhpVar xsVar) (PhpVar iVar)
                , PhpArrayIndex (PhpVar ysVar) (PhpVar iVar)
                ]
            )
        , incStmt iVar
        ]

emitZipLoop
  :: Int
  -> Array PhpExpr
  -> PhpExpr
  -> PhpExpr
  -> Int
  -> (String -> String -> String -> String -> Array PhpExpr)
  -> TranslationResult
emitZipLoop baseId preStmts xsExpr ysExpr finalNextId mkBody =
  let
    xsVar = "__al_xs_" <> show baseId
    ysVar = "__al_ys_" <> show baseId
    lenVar = "__al_len_" <> show baseId
    outVar = "__al_out_" <> show baseId
    iVar = "__al_i_" <> show baseId
  in
    { stmts:
        preStmts <>
          [ PhpAssign xsVar xsExpr
          , PhpAssign ysVar ysExpr
          , PhpAssign lenVar
              ( PhpNamedCall "\\min"
                  [ PhpNamedCall "\\count" [ PhpVar xsVar ]
                  , PhpNamedCall "\\count" [ PhpVar ysVar ]
                  ]
              )
          , PhpAssign outVar (PhpArray [])
          , PhpAssign iVar (PhpInt 0)
          , PhpWhile (PhpBinOp "<" (PhpVar iVar) (PhpVar lenVar))
              (mkBody xsVar ysVar outVar iVar)
          ]
    , expr: PhpVar outVar
    , nextId: finalNextId
    }

-- | Lower `Data.Array.unzip xs` into a single `while` pass building both arrays.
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
