-- | Lower primitive operators to PHP expressions. Operand evaluation order is
-- | handled by CodeGen; in particular, statements for a short-circuiting right
-- | operand must stay inside that operand.
module Phpurs.CodeGen.Operators
  ( isLogicalShortCircuit
  , translateOperator1
  , translateOperator2
  ) where

import Prelude

import Data.Int (toNumber)
import Data.Maybe (Maybe(..))
import Data.String as String
import Data.String.Pattern (Pattern(..), Replacement(..))
import Phpurs.Budget as Budget
import Phpurs.PhpAst (PhpExpr(..))
import PureScript.Backend.Optimizer.CoreFn (Ident(..), ModuleName(..), Qualified(..))
import PureScript.Backend.Optimizer.Syntax
  ( BackendOperator1(..)
  , BackendOperator2(..)
  , BackendOperatorNum(..)
  , BackendOperatorOrd(..)
  )

isLogicalShortCircuit :: BackendOperator2 -> Boolean
isLogicalShortCircuit = case _ of
  OpBooleanAnd -> true
  OpBooleanOr -> true
  _ -> false

translateOperator1 :: BackendOperator1 -> PhpExpr -> PhpExpr
translateOperator1 operator expr = case operator of
  OpBooleanNot -> PhpUnaryOp "!" expr
  OpIntBitNot -> PhpUnaryOp "~" expr
  OpIntNegate -> PhpUnaryOp "-" expr
  OpNumberNegate -> PhpUnaryOp "-" expr
  OpArrayLength -> PhpNamedCall "count" [ expr ]
  OpIsTag (Qualified mbMod (Ident tag)) ->
    let
      safeTag = String.replaceAll (Pattern "'") (Replacement "_prime_") tag
      className = case mbMod of
        Just (ModuleName name) ->
          "\\" <> String.replaceAll (Pattern ".") (Replacement "\\") name
            <> "\\"
            <> String.replaceAll (Pattern ".") (Replacement "_") name
            <> "_"
            <> safeTag
        Nothing -> safeTag
    in
      PhpInstanceOf expr className

translateOperator2 :: BackendOperator2 -> PhpExpr -> PhpExpr -> PhpExpr
translateOperator2 operator left right = case operator of
  OpArrayIndex -> PhpArrayIndex left right
  OpBooleanAnd -> binary "&&"
  OpBooleanOr -> binary "||"
  OpBooleanOrd comparison -> translateComparison comparison left right
  OpCharOrd comparison -> translateComparison comparison left right
  OpIntBitAnd ->
    if isNonNegInt31Mask left || isNonNegInt31Mask right then binary "&"
    else wrapInt32 (binary "&")
  OpIntBitOr -> wrapInt32 (binary "|")
  OpIntBitXor -> wrapInt32 (binary "^")
  OpIntBitShiftLeft -> wrapInt32 (PhpBinOp "<<" left (maskShift right))
  OpIntBitShiftRight -> PhpBinOp ">>" (wrapInt32IfNeeded left) (maskShift right)
  OpIntBitZeroFillShiftRight ->
    let
      u32 = PhpBinOp "&" left (PhpRaw "0xffffffff")
      shift = maskShift right
      shifted = PhpBinOp ">>" u32 shift
    in
      case shift of
        PhpInt k | k > 0 -> shifted
        _ -> wrapInt32 shifted
  OpIntNum OpAdd -> binary "+"
  OpIntNum OpSubtract -> binary "-"
  OpIntNum OpMultiply -> translateIntMultiply left right
  -- PHP's `/` can return a float for integer operands.
  OpIntNum OpDivide -> PhpNamedCall "\\intdiv" [ left, right ]
  OpIntNum OpMod -> binary "%"
  OpIntOrd comparison -> translateComparison comparison left right
  OpNumberNum OpAdd -> binary "+"
  OpNumberNum OpSubtract -> binary "-"
  OpNumberNum OpMultiply -> binary "*"
  OpNumberNum OpDivide -> binary "/"
  OpNumberNum OpMod -> PhpNamedCall "\\fmod" [ left, right ]
  OpNumberOrd comparison -> translateComparison comparison left right
  OpStringAppend -> binary "."
  OpStringOrd comparison -> translateComparison comparison left right
  where
  binary symbol = PhpBinOp symbol left right

wrapInt32 :: PhpExpr -> PhpExpr
wrapInt32 expr = PhpBinOp ">>" (PhpBinOp "<<" expr (PhpInt 32)) (PhpInt 32)

translateIntMultiply :: PhpExpr -> PhpExpr -> PhpExpr
translateIntMultiply left right = case left, right of
  PhpInt 0, r | isPureSimple r -> PhpInt 0
  l, PhpInt 0 | isPureSimple l -> PhpInt 0
  _, _ ->
    let
      -- IEEE 754 float64 represents every integer in [-2^53, 2^53] exactly.
      -- When one operand is proven bounded in [-2^22, 2^22], |l * r| <= 2^31 * 2^22 = 2^53,
      -- so exact 64-bit integer multiplication is bit-for-bit identical to JS `(a * b) | 0`.
      -- Otherwise keep float64 multiplication to preserve exact PureScript/JS Int semantics.
      mbL = intAbsBound left
      mbR = intAbsBound right
      lSmall = case mbL of
        Just _ -> true
        Nothing -> false
      rSmall = case mbR of
        Just _ -> true
        Nothing -> false
      l = if lSmall then left else wrapInt32IfNeeded left
      r = if rSmall then right else wrapInt32IfNeeded right
      fitsInt32 = case mbL, mbR of
        Just ba, Just bb -> toNumber ba * toNumber bb <= Budget.int32MaxFloat
        _, _ -> false
    in
      if fitsInt32 then PhpBinOp "*" l r
      else if lSmall || rSmall then wrapInt32 (PhpBinOp "*" l r)
      else wrapInt32
        (PhpUnaryOp "(int) " (PhpBinOp "*" (PhpUnaryOp "(float) " l) (PhpUnaryOp "(float) " r)))

intAbsBound :: PhpExpr -> Maybe Int
intAbsBound = case _ of
  PhpInt k
    | k >= -Budget.int32SafeMulBound && k <= Budget.int32SafeMulBound ->
        Just (if k < 0 then -k else k)
  PhpBinOp ">>" (PhpBinOp "<<" inner (PhpInt 32)) (PhpInt 32) -> intAbsBound inner
  PhpBinOp "%" _ (PhpInt k)
    | k /= 0 && k >= -Budget.int32SafeMulBound && k <= Budget.int32SafeMulBound ->
        Just ((if k < 0 then -k else k) - 1)
  PhpBinOp "&" _ (PhpInt m)
    | m >= 0 && m <= Budget.int32SafeMulBound -> Just m
  PhpBinOp "&" (PhpInt m) _
    | m >= 0 && m <= Budget.int32SafeMulBound -> Just m
  PhpBinOp "+" a b -> do
    ba <- intAbsBound a
    bb <- intAbsBound b
    if ba + bb <= Budget.int32SafeMulBound then Just (ba + bb) else Nothing
  PhpBinOp "-" a b -> do
    ba <- intAbsBound a
    bb <- intAbsBound b
    if ba + bb <= Budget.int32SafeMulBound then Just (ba + bb) else Nothing
  PhpUnaryOp "-" a -> intAbsBound a
  _ -> Nothing

isNonNegInt31Mask :: PhpExpr -> Boolean
isNonNegInt31Mask = case _ of
  PhpInt m -> m >= 0
  _ -> false

isPureSimple :: PhpExpr -> Boolean
isPureSimple = case _ of
  PhpVar _ -> true
  PhpInt _ -> true
  PhpBinOp ">>" (PhpBinOp "<<" inner (PhpInt 32)) (PhpInt 32) -> isPureSimple inner
  _ -> false

wrapInt32IfNeeded :: PhpExpr -> PhpExpr
wrapInt32IfNeeded expr = case expr of
  PhpInt _ -> expr
  PhpBinOp ">>" (PhpBinOp "<<" _ (PhpInt 32)) (PhpInt 32) -> expr
  PhpBinOp ">>" (PhpBinOp "&" _ (PhpRaw "0xffffffff")) (PhpInt k) | k > 0 -> expr
  PhpBinOp "&" a b | isNonNegInt31Mask a || isNonNegInt31Mask b -> expr
  _ | Just _ <- intAbsBound expr -> expr
  _ -> wrapInt32 expr

maskShift :: PhpExpr -> PhpExpr
maskShift = case _ of
  PhpInt n -> PhpInt (mod n 32)
  expr -> PhpBinOp "&" expr (PhpInt 31)

translateComparison :: BackendOperatorOrd -> PhpExpr -> PhpExpr -> PhpExpr
translateComparison operator = PhpBinOp case operator of
  OpEq -> "==="
  OpNotEq -> "!=="
  OpGt -> ">"
  OpGte -> ">="
  OpLt -> "<"
  OpLte -> "<="
