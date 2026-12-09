-- | Direct PHP `while` loop lowering for array zipping and unzipping
-- | (`zipWithImpl`, tuple `zip`, and `unzip`).
module Phpurs.CodeGen.Loops.ArrayLoops.Zip
  ( lowerUnzip
  , lowerZipTuple
  , lowerZipWith
  , lowerZipWithVar
  ) where

import Prelude

import Data.Map as Map
import Phpurs.CodeGen.Context (TranslationContext, TranslationResult, valueContext)
import Phpurs.CodeGen.Expr.Support (Translate, translateValue)
import Phpurs.CodeGen.Loops.ArrayLoops.Support (incStmt, pushStmt, tupleClass)
import Phpurs.CodeGen.Loops.Common (TwoArgAbs)
import Phpurs.PhpAst (PhpExpr(..))
import PureScript.Backend.Optimizer.Codegen.Tco (TcoExpr)
import PureScript.Backend.Optimizer.FreeVars (localId)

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
