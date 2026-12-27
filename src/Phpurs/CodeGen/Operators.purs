-- | Lower primitive operators to PHP expressions. Operand evaluation order is
-- | handled by CodeGen; in particular, statements for a short-circuiting right
-- | operand must stay inside that operand.
module Phpurs.CodeGen.Operators
  ( isLogicalShortCircuit
  , translateOperator1
  , translateOperator2
  , wrapInt32
  , wrapInt32IfNeeded
  ) where

import Prelude

import Data.Int (toNumber)
import Data.Int.Bits ((.&.))
import Data.Maybe (Maybe(..), isJust)
import Data.String as String
import Data.String.Pattern (Pattern(..), Replacement(..))
import Phpurs.Budget as Budget
import Phpurs.CodeGen.TcoHelpers (qualifyCtorName)
import Phpurs.PhpAst (PhpExpr(..))
import Phpurs.RuntimeNames as RuntimeNames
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
  OpIntNegate -> translateIntNegate expr
  OpNumberNegate -> PhpUnaryOp "-" expr
  OpArrayLength -> PhpNamedCall "\\count" [ expr ]
  OpIsTag (Qualified mbMod (Ident tag)) ->
    let
      className = case mbMod of
        Just (ModuleName name) -> qualifyCtorName name tag
        Nothing -> String.replaceAll (Pattern "'") (Replacement "_prime_") tag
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
    if isNonNegInt31Mask left || isNonNegInt31Mask right then
      PhpBinOp "&" (stripLowBits left) (stripLowBits right)
    else if isKnownInt32 left && isKnownInt32 right then binary "&"
    else wrapInt32 (PhpBinOp "&" (stripLowBits left) (stripLowBits right))
  OpIntBitOr ->
    if isKnownInt32 left && isKnownInt32 right then binary "|"
    else wrapInt32 (PhpBinOp "|" (stripLowBits left) (stripLowBits right))
  OpIntBitXor ->
    if isKnownInt32 left && isKnownInt32 right then binary "^"
    else wrapInt32 (PhpBinOp "^" (stripLowBits left) (stripLowBits right))
  OpIntBitShiftLeft -> wrapInt32 (PhpBinOp "<<" (stripLowBits left) (maskShift right))
  OpIntBitShiftRight -> PhpBinOp ">>" (wrapInt32IfNeeded left) (maskShift right)
  OpIntBitZeroFillShiftRight ->
    let
      u32 = PhpBinOp "&" (stripLowBits left) uint32Mask
      shift = maskShift right
      shifted = PhpBinOp ">>" u32 shift
    in
      case shift of
        PhpInt k | k > 0 -> shifted
        _ -> wrapInt32 shifted
  OpIntNum OpAdd -> translateIntAddSub "+" left right
  OpIntNum OpSubtract -> translateIntAddSub "-" left right
  OpIntNum OpMultiply -> translateIntMultiply left right
  OpIntNum OpDivide -> translateIntDivide left right
  OpIntNum OpMod -> translateIntMod left right
  OpIntOrd comparison -> translateComparison comparison left right
  OpNumberNum OpAdd -> binary "+"
  OpNumberNum OpSubtract -> binary "-"
  OpNumberNum OpMultiply -> binary "*"
  OpNumberNum OpDivide -> PhpNamedCall "\\fdiv" [ left, right ]
  OpNumberNum OpMod -> PhpNamedCall "\\fmod" [ left, right ]
  OpNumberOrd comparison -> translateComparison comparison left right
  OpStringAppend -> binary "."
  OpStringOrd comparison -> translateStringComparison comparison left right
  where
  binary symbol = PhpBinOp symbol left right

-- | Unsigned 32-bit mask `0xffffffff`; PureScript `Int` is signed 32-bit and
-- | cannot represent `4294967295` as a `PhpInt`.
uint32Mask :: PhpExpr
uint32Mask = PhpRaw "0xffffffff"

wrapInt32 :: PhpExpr -> PhpExpr
wrapInt32 expr = PhpBinOp ">>" (PhpBinOp "<<" expr (PhpInt 32)) (PhpInt 32)

unwrapInt32 :: PhpExpr -> Maybe PhpExpr
unwrapInt32 = case _ of
  PhpBinOp ">>" (PhpBinOp "<<" inner (PhpInt 32)) (PhpInt 32) -> Just inner
  _ -> Nothing

translateIntNegate :: PhpExpr -> PhpExpr
translateIntNegate expr = case expr of
  PhpInt k | k /= bottom -> PhpInt (-k)
  PhpInt _ -> expr
  _ ->
    if isJust (intAbsBound expr) then PhpUnaryOp "-" expr
    else wrapInt32 (PhpUnaryOp "-" expr)

translateIntAddSub :: String -> PhpExpr -> PhpExpr -> PhpExpr
translateIntAddSub op left right =
  let
    fitsInt32 = case intAbsBound left, intAbsBound right of
      Just ba, Just bb -> toNumber ba + toNumber bb <= Budget.int32MaxFloat
      _, _ -> false
    raw = PhpBinOp op left right
  in
    if fitsInt32 then raw else wrapInt32 raw

translateIntDivide :: PhpExpr -> PhpExpr -> PhpExpr
translateIntDivide left right = case right of
  PhpInt 0 | isPureSimple left -> PhpInt 0
  PhpInt 1 -> wrapInt32IfNeeded left
  _ -> PhpNamedCall (RuntimeNames.qualified RuntimeNames.intDiv) [ left, right ]

translateIntMod :: PhpExpr -> PhpExpr -> PhpExpr
translateIntMod left right = case right of
  PhpInt 0 | isPureSimple left -> PhpInt 0
  PhpInt 1 | isPureSimple left -> PhpInt 0
  PhpInt k | k > 0 && (k .&. (k - 1)) == 0 ->
    PhpBinOp "&" (stripLowBits left) (PhpInt (k - 1))
  PhpInt k | k > 0 ->
    PhpBinOp "%"
      (PhpBinOp "+" (PhpBinOp "%" (wrapInt32IfNeeded left) (PhpInt k)) (PhpInt k))
      (PhpInt k)
  _ -> PhpNamedCall (RuntimeNames.qualified RuntimeNames.intMod) [ left, right ]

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
      lSmall = isJust mbL
      rSmall = isJust mbR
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
intAbsBound expr = case unwrapInt32 expr of
  Just inner -> intAbsBound inner
  Nothing -> case expr of
    PhpInt k
      | k >= -Budget.int32SafeMulBound && k <= Budget.int32SafeMulBound ->
          Just (if k < 0 then -k else k)
    PhpBinOp "%" (PhpBinOp "+" (PhpBinOp "%" _ (PhpInt k1)) (PhpInt k2)) (PhpInt k3)
      | k1 == k2 && k2 == k3 && k1 > 0 && k1 <= Budget.int32SafeMulBound ->
          Just (k1 - 1)
    PhpBinOp "%" _ (PhpInt k)
      | k /= 0 && k >= -Budget.int32SafeMulBound && k <= Budget.int32SafeMulBound ->
          Just ((if k < 0 then -k else k) - 1)
    PhpNamedCall fn [ _, PhpInt k ]
      | fn == RuntimeNames.qualified RuntimeNames.intMod
      , k /= 0 && k >= -Budget.int32SafeMulBound && k <= Budget.int32SafeMulBound ->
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
isPureSimple expr = case unwrapInt32 expr of
  Just inner -> isPureSimple inner
  Nothing -> case expr of
    PhpVar _ -> true
    PhpInt _ -> true
    _ -> false

-- | True when `expr` already produces a sign-extended 32-bit signed integer on
-- | 64-bit PHP, so an outer `($e << 32) >> 32` wrap is redundant.
isKnownInt32 :: PhpExpr -> Boolean
isKnownInt32 expr
  | isJust (unwrapInt32 expr) = true
  | otherwise = case expr of
      PhpInt _ -> true
      PhpBinOp ">>" (PhpBinOp "&" _ mask) (PhpInt k) | mask == uint32Mask && k > 0 -> true
      PhpBinOp "&" a b | isNonNegInt31Mask a || isNonNegInt31Mask b -> true
      PhpBinOp op a b | op == "&" || op == "|" || op == "^" -> isKnownInt32 a && isKnownInt32 b
      PhpUnaryOp "~" a -> isKnownInt32 a
      _ -> isJust (intAbsBound expr)

-- | Strip redundant inner 32-bit sign-extension wraps when only the low 32 bits
-- | of `expr` are observed (e.g. under `& mask32`, `wrapInt32 (x << k)`, or
-- | `wrapInt32 (a op b)` for bitwise `op`). Stops at non-bitwise producers after
-- | stripping one outer wrap so arithmetic operands remain 32-bit bounded.
stripLowBits :: PhpExpr -> PhpExpr
stripLowBits expr = case unwrapInt32 expr of
  Just inner -> stripBitwiseOnly inner
  Nothing -> stripBitwiseOnly expr
  where
  stripBitwiseOnly = case _ of
    PhpBinOp op a b | op == "&" || op == "|" || op == "^" ->
      PhpBinOp op (stripLowBits a) (stripLowBits b)
    PhpBinOp "<<" a b -> PhpBinOp "<<" (stripLowBits a) b
    PhpUnaryOp "~" a -> PhpUnaryOp "~" (stripLowBits a)
    other -> other

wrapInt32IfNeeded :: PhpExpr -> PhpExpr
wrapInt32IfNeeded expr = if isKnownInt32 expr then expr else wrapInt32 expr

maskShift :: PhpExpr -> PhpExpr
maskShift = case _ of
  PhpInt n -> PhpInt (mod n 32)
  expr -> PhpBinOp "&" (stripLowBits expr) (PhpInt 31)

translateComparison :: BackendOperatorOrd -> PhpExpr -> PhpExpr -> PhpExpr
translateComparison operator = PhpBinOp case operator of
  OpEq -> "==="
  OpNotEq -> "!=="
  OpGt -> ">"
  OpGte -> ">="
  OpLt -> "<"
  OpLte -> "<="

-- | PureScript `String` ordering is lexicographical; PHP `<`/`<=`/`>`/`>=`
-- | coerces numeric strings (`"01"` vs `"1"`, `"10"` vs `"2"`, `"0"` vs `"0e123"`).
translateStringComparison :: BackendOperatorOrd -> PhpExpr -> PhpExpr -> PhpExpr
translateStringComparison operator left right = case operator of
  OpEq -> PhpBinOp "===" left right
  OpNotEq -> PhpBinOp "!==" left right
  OpGt -> PhpBinOp ">" (PhpNamedCall "\\strcmp" [ left, right ]) (PhpInt 0)
  OpGte -> PhpBinOp ">=" (PhpNamedCall "\\strcmp" [ left, right ]) (PhpInt 0)
  OpLt -> PhpBinOp "<" (PhpNamedCall "\\strcmp" [ left, right ]) (PhpInt 0)
  OpLte -> PhpBinOp "<=" (PhpNamedCall "\\strcmp" [ left, right ]) (PhpInt 0)
