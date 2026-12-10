-- | Direct lowering for `Data.Lazy` (`defer` and `force`) intrinsics.
module Phpurs.CodeGen.Intrinsics.Lazy
  ( translateLazyIntrinsic
  ) where

import Prelude

import Data.Array as Array
import Data.Array.NonEmpty as NEA
import Data.Maybe (Maybe(..))
import Data.Tuple (Tuple(..))
import Phpurs.CodeGen.Context
  ( TranslationContext
  , TranslationResult
  , clearDeforested
  , valueContext
  )
import Phpurs.CodeGen.Expr.Support
  ( Translate
  , closureCaptures
  , totalUsagesOf
  , translateValue
  , translateValues
  )
import Phpurs.CodeGen.TcoHelpers (peelType)
import Phpurs.PhpAst (PhpExpr(..))
import PureScript.Backend.Optimizer.Codegen.Tco (TcoExpr(..), TcoRef(..), tcoAnalysisOf)
import PureScript.Backend.Optimizer.CoreFn (Literal(..))
import PureScript.Backend.Optimizer.Syntax (BackendSyntax(..))

translateLazyIntrinsic
  :: Translate -> TranslationContext -> Int -> String -> Array TcoExpr -> Maybe TranslationResult
translateLazyIntrinsic translate ctx nextId fnName args = case fnName, args of
  "defer", [ arg ] -> Just (lowerLazyDefer translate ctx nextId arg)
  "force", argsArr | Just { head: arg, tail: extra } <- Array.uncons argsArr ->
    Just (lowerLazyForce translate ctx nextId arg extra)
  _, _ -> Nothing

lowerLazyDefer :: Translate -> TranslationContext -> Int -> TcoExpr -> TranslationResult
lowerLazyDefer translate ctx nextId arg = case peelType arg of
  TcoExpr _ (Abs params body)
    | [ Tuple pId pLvl ] <- NEA.toArray params
    , totalUsagesOf (TcoLocal pId pLvl) (tcoAnalysisOf body) == 0 ->
        if isCheapLazyVal body then
          let
            resVal = translateValue translate ctx nextId body
          in
            { stmts: resVal.stmts
            , expr: PhpNamedCall "\\Data\\Lazy\\Phpurs_Lazy::of" [ resVal.expr ]
            , nextId: resVal.nextId
            }
        else
          let
            bodyCtx = clearDeforested (valueContext ctx)
            resBody = translate bodyCtx nextId body
            useVars = Array.nub (closureCaptures ctx body)
          in
            { stmts: []
            , expr: PhpNew "\\Data\\Lazy\\Phpurs_Lazy"
                [ PhpFunction useVars [] "" (resBody.stmts <> [ PhpReturn resBody.expr ]) ]
            , nextId: resBody.nextId
            }
  _ ->
    let
      resArg = translateValue translate ctx nextId arg
    in
      { stmts: resArg.stmts
      , expr: PhpNew "\\Data\\Lazy\\Phpurs_Lazy" [ resArg.expr ]
      , nextId: resArg.nextId
      }

lowerLazyForce
  :: Translate -> TranslationContext -> Int -> TcoExpr -> Array TcoExpr -> TranslationResult
lowerLazyForce translate ctx nextId arg extra =
  let
    resArg = translateValue translate ctx nextId arg
    lzVar = "__lz_" <> show resArg.nextId
    -- Method call on a compiler-generated temp; `PhpAst` has no method-call node.
    forced = PhpTernary
      (PhpPropertyAccess (PhpVar lzVar) "done")
      (PhpPropertyAccess (PhpVar lzVar) "v")
      (PhpRaw ("($" <> lzVar <> ")->force()"))
  in
    if Array.null extra then
      { stmts: resArg.stmts <> [ PhpAssign lzVar resArg.expr ]
      , expr: forced
      , nextId: resArg.nextId + 1
      }
    else
      let
        resExtra = translateValues translate ctx (resArg.nextId + 1) extra
      in
        { stmts: resArg.stmts <> [ PhpAssign lzVar resArg.expr ] <> resExtra.stmts
        , expr: PhpCall forced resExtra.exprs
        , nextId: resExtra.nextId
        }

isCheapLazyVal :: TcoExpr -> Boolean
isCheapLazyVal e = case peelType e of
  TcoExpr _ (Lit (LitInt _)) -> true
  TcoExpr _ (Lit (LitNumber _)) -> true
  TcoExpr _ (Lit (LitString _)) -> true
  TcoExpr _ (Lit (LitChar _)) -> true
  TcoExpr _ (Lit (LitBoolean _)) -> true
  TcoExpr _ (Local _ _) -> true
  TcoExpr _ (Var _) -> true
  _ -> false
