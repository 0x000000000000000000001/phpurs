-- | Direct PHP `while` loop lowering for `Data.Functor.arrayMap fn xs` when
-- | `fn` is a top-level function reference, including primitive intrinsic
-- | inlining and `map toCharCode (toCharArray s)` ASCII `unpack` fusion.
module Phpurs.CodeGen.Loops.ArrayLoops.MapVar
  ( lowerArrayMapVar
  ) where

import Prelude

import Data.Maybe (Maybe(..))
import Phpurs.CodeGen.Context (TranslationContext, TranslationResult, valueContext)
import Phpurs.CodeGen.Expr.Support (Translate, translateValue)
import Phpurs.CodeGen.Intrinsics.Primitives (translatePrimitiveIntrinsic)
import Phpurs.CodeGen.Loops.ArrayLoops.Support
  ( isToCharCodeVar
  , matchCall1
  , normalizeIterableStmt
  )
import Phpurs.CodeGen.Loops.Common (bindLoopVar, incStmt, pushStmt)
import Phpurs.CodeGen.TcoHelpers (exactGlobalFn)
import Phpurs.PhpAst (PhpExpr(..))
import PureScript.Backend.Optimizer.Codegen.Tco (TcoExpr(..))
import PureScript.Backend.Optimizer.CoreFn (Ident(..))
import PureScript.Backend.Optimizer.FreeVars (localId)
import PureScript.Backend.Optimizer.Syntax (BackendSyntax(..), Level(..))

-- | Lower `Data.Functor.arrayMap fn xs` when `fn` is a top-level function ref.
lowerArrayMapVar
  :: Translate -> TranslationContext -> Int -> TcoExpr -> TcoExpr -> TranslationResult
lowerArrayMapVar translate ctx nextId fn xs
  | isToCharCodeVar fn
  , Just sArg <- matchCall1 "Data.String.CodeUnits" "toCharArray" xs =
      lowerToCharCodesFromString translate ctx nextId sArg
  | otherwise =
      let
        resXs = translateValue translate ctx nextId xs
        baseId = resXs.nextId
        srcVar = "__al_src_" <> show baseId
        lenVar = "__al_len_" <> show baseId
        outVar = "__al_out_" <> show baseId
        iVar = "__al_i_" <> show baseId
        elemVar = "__al_el_" <> show baseId
        elemAnn = case fn of
          TcoExpr ann _ -> ann
        elemKey = localId (Just (Ident "__al_el")) (Level (-1))
        elemTco = TcoExpr elemAnn (Local (Just (Ident "__al_el")) (Level (-1)))
        bodyCtx = bindLoopVar elemKey elemVar (valueContext ctx)
      in
        case translatePrimitiveIntrinsic translate bodyCtx (baseId + 1) fn [ elemTco ] of
          Just resBody ->
            { stmts:
                resXs.stmts <>
                  [ PhpAssign srcVar resXs.expr
                  , normalizeIterableStmt srcVar
                  , PhpAssign lenVar (PhpNamedCall "\\count" [ PhpVar srcVar ])
                  , PhpAssign outVar (PhpArray [])
                  , PhpAssign iVar (PhpInt 0)
                  , PhpWhile (PhpBinOp "<" (PhpVar iVar) (PhpVar lenVar))
                      ( [ PhpAssign elemVar (PhpArrayIndex (PhpVar srcVar) (PhpVar iVar)) ]
                          <> resBody.stmts
                          <> [ pushStmt outVar resBody.expr, incStmt iVar ]
                      )
                  ]
            , expr: PhpVar outVar
            , nextId: resBody.nextId
            }
          Nothing ->
            let
              resFn = translateValue translate ctx (baseId + 1) fn
            in
              { stmts:
                  resXs.stmts <> resFn.stmts <>
                    [ PhpAssign srcVar resXs.expr
                    , normalizeIterableStmt srcVar
                    , PhpAssign lenVar (PhpNamedCall "\\count" [ PhpVar srcVar ])
                    , PhpAssign outVar (PhpArray [])
                    , PhpAssign iVar (PhpInt 0)
                    , PhpWhile (PhpBinOp "<" (PhpVar iVar) (PhpVar lenVar))
                        [ pushStmt outVar
                            (PhpCall resFn.expr [ PhpArrayIndex (PhpVar srcVar) (PhpVar iVar) ])
                        , incStmt iVar
                        ]
                    ]
              , expr: PhpVar outVar
              , nextId: resFn.nextId
              }

lowerToCharCodesFromString
  :: Translate -> TranslationContext -> Int -> TcoExpr -> TranslationResult
lowerToCharCodesFromString translate ctx nextId sArg =
  let
    resS = translateValue translate ctx nextId sArg
    baseId = resS.nextId
    sVar = "__al_s_" <> show baseId
    srcVar = "__al_src_" <> show baseId
    lenVar = "__al_len_" <> show baseId
    outVar = "__al_out_" <> show baseId
    iVar = "__al_i_" <> show baseId
    asciiCheck = PhpBinOp "==="
      (PhpNamedCall "\\preg_match" [ PhpString "/[\\x80-\\xff]/", PhpVar sVar ])
      (PhpInt 0)
    asciiExpr = PhpTernary (PhpBinOp "===" (PhpVar sVar) (PhpString ""))
      (PhpArray [])
      (PhpNamedCall "\\array_values" [ PhpNamedCall "\\unpack" [ PhpString "C*", PhpVar sVar ] ])
    fallbackLoop =
      [ PhpAssign srcVar
          (PhpNamedCall (exactGlobalFn "Data.String.CodeUnits" "toCharArray") [ PhpVar sVar ])
      , PhpAssign lenVar (PhpNamedCall "\\count" [ PhpVar srcVar ])
      , PhpAssign outVar (PhpArray [])
      , PhpAssign iVar (PhpInt 0)
      , PhpWhile (PhpBinOp "<" (PhpVar iVar) (PhpVar lenVar))
          [ pushStmt outVar
              ( PhpNamedCall (exactGlobalFn "Data.Enum" "toCharCode")
                  [ PhpArrayIndex (PhpVar srcVar) (PhpVar iVar) ]
              )
          , incStmt iVar
          ]
      ]
  in
    { stmts: resS.stmts <>
        [ PhpAssign sVar resS.expr
        , PhpIf asciiCheck [ PhpAssign outVar asciiExpr ] fallbackLoop
        ]
    , expr: PhpVar outVar
    , nextId: baseId + 1
    }
