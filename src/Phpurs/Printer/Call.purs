-- | Resolve and render direct native, exact-arity and dynamic PHP calls.
module Phpurs.Printer.Call
  ( printCall
  ) where

import Prelude

import Data.Array (length)
import Data.Array as Array
import Data.Map as Map
import Data.Maybe (Maybe(..))
import Data.Set as Set
import Data.String (joinWith)
import Data.Tuple (Tuple(..))
import Phpurs.PhpAst (PhpExpr(..), directExactArityOffset, foreignValueArity)
import Phpurs.PhpAst.Analysis (flattenCalls)
import Phpurs.Printer.Context (PrinterContext, exactSuffix)
import Phpurs.Printer.Names (globalIdentifier, nativeName, printGlobal, safeName)

type NativeCallTarget =
  { funcName :: String
  , arity :: Int
  , hasExact :: Boolean
  , splitExcess :: Boolean
  }

resolveNativeTarget :: PrinterContext -> PhpExpr -> Int -> Maybe NativeCallTarget
resolveNativeTarget ctx flatFn argCount = case flatFn of
  PhpGlobalVar mbMod ident ->
    let
      fullName = globalIdentifier mbMod ident
      idStr = safeName fullName
      funcName = nativeName mbMod ident
    in
      case Map.lookup idStr ctx.arities of
        Just rawArity
          | rawArity > 0 && argCount >= rawArity ->
              let
                isExact =
                  if ctx.allowExternalExacts then not (Set.member idStr ctx.nonExactLocals)
                  else Set.member idStr ctx.localExacts
              in
                Just { funcName, arity: rawArity, hasExact: isExact, splitExcess: isExact }
          | rawArity <= -directExactArityOffset
              && argCount >= (-(rawArity) - directExactArityOffset) ->
              Just
                { funcName
                , arity: -(rawArity) - directExactArityOffset
                , hasExact: false
                , splitExcess: true
                }
          | rawArity < foreignValueArity
              && rawArity > -directExactArityOffset
              && argCount >= (-(rawArity) - 1) ->
              Just { funcName, arity: -(rawArity) - 1, hasExact: false, splitExcess: false }
        _ -> Nothing
  _ -> Nothing

printNativeCall :: (PhpExpr -> String) -> NativeCallTarget -> Array PhpExpr -> String
printNativeCall render { funcName, arity, hasExact, splitExcess } flatArgs =
  if splitExcess then
    let
      directArgs = Array.take arity flatArgs
      remainingArgs = Array.drop arity flatArgs
      callStr = funcName <> (if hasExact then exactSuffix else "") <> "("
        <> joinWith ", " (map render directArgs)
        <> ")"
    in
      if length remainingArgs > 0 then
        "(" <> callStr <> ")(" <> joinWith ", " (map render remainingArgs) <> ")"
      else
        callStr
  else
    funcName <> "(" <> joinWith ", " (map render flatArgs) <> ")"

printDynamicCall :: PrinterContext -> (PhpExpr -> String) -> PhpExpr -> Array PhpExpr -> String
printDynamicCall ctx render callee args = case callee of
  PhpGlobalVar mbMod ident ->
    "(" <> printGlobal ctx.arities mbMod ident <> ")("
      <> joinWith ", " (map render args)
      <> ")"
  PhpRaw raw -> raw <> "(" <> joinWith ", " (map render args) <> ")"
  abs -> "(" <> render abs <> ")(" <> joinWith ", " (map render args) <> ")"

printCall :: PrinterContext -> (PhpExpr -> String) -> PhpExpr -> Array PhpExpr -> String
printCall ctx render callee args
  | Array.null args = printDynamicCall ctx render callee []
  | otherwise =
      let
        Tuple flatFn prevArgs = flattenCalls callee
        flatArgs = prevArgs <> args
      in
        case resolveNativeTarget ctx flatFn (length flatArgs) of
          Just target -> printNativeCall render target flatArgs
          Nothing -> printDynamicCall ctx render flatFn flatArgs
