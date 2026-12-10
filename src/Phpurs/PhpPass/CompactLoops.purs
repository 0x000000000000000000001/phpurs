-- | Compact captured functions in a proven local flow through a single TCO loop.
-- |
-- | Preconditions:
-- |   1. The function takes one trailing curried scalar argument and returns a scalar.
-- |   2. Exactly one parameter has the matching unary scalar function type (the seed).
-- |   3. The body fits `Budget.compactBodyNodes` and contains a TCO back-edge to `loopLabel`.
-- |   4. Every tracked closure value is captured by value, never escapes, and its
-- |      body contains no raw PHP or nested closures.
module Phpurs.PhpPass.CompactLoops (optimize) where

import Prelude

import Data.Array as Array
import Data.Foldable (all, any)
import Data.Maybe (Maybe(..), fromMaybe)
import Phpurs.Budget as Budget
import Phpurs.PhpAst (PhpExpr(..))
import Phpurs.PhpAst.Analysis (localNodes, stripRef)
import Phpurs.PhpAst.Traversal (localChildren, mapBranches)
import PureScript.Backend.Optimizer.CoreFn (ExprType(..))

type Signature = { fArgs :: Array ExprType, fRet :: ExprType }

-- Closure results are restricted to scalars, so invoking a captured function
-- cannot return another internal function that needs tracking/conversion.
scalar :: ExprType -> Boolean
scalar = case _ of
  Int -> true
  Number -> true
  String -> true
  Boolean -> true
  Unit -> true
  _ -> false

mentionsTracked :: Array String -> PhpExpr -> Boolean
mentionsTracked tracked = case _ of
  PhpVar v -> Array.elem v tracked
  PhpFunction caps _ _ _ -> any (\v -> Array.elem (stripRef v) tracked) caps
  PhpCompactFunction caps _ _ _ -> any (\v -> Array.elem (stripRef v) tracked) caps
  e -> any (mentionsTracked tracked) (localChildren e)

closeTracked :: Array PhpExpr -> Int -> Array String -> Maybe (Array String)
closeTracked _ 0 _ = Nothing
closeTracked ns n tracked =
  let
    next = Array.nub $ tracked <> Array.mapMaybe
      ( case _ of
          PhpAssign v e | mentionsTracked tracked e -> Just v
          _ -> Nothing
      )
      ns
  in
    if next == tracked then Just tracked else closeTracked ns (n - 1) next

optimize :: String -> Maybe Signature -> PhpExpr -> PhpExpr
optimize loopLabel (Just signature) original@(PhpNativeFunction name args ret body)
  | [ input ] <- Array.drop (Array.length args) signature.fArgs
  , scalar input && scalar signature.fRet
  , [ seed ] <-
      Array.mapMaybe identity
        ( Array.zipWith
            (\arg ty -> if ty == Func [ input ] signature.fRet then Just arg.name else Nothing)
            args
            signature.fArgs
        ) =
      let
        ns = Array.concatMap localNodes body
      in
        if Array.length ns > Budget.compactBodyNodes then original
        else
          -- Propagate through local copies, phi slots and captures until fixed point.
          -- The cap is conservative: failure to converge keeps the original code.
          case closeTracked ns Budget.compactCaptures [ seed ] of
            Just tracked -> rewriteLoop loopLabel original name args ret body ns tracked
            Nothing -> original
optimize _ _ original = original

rewriteLoop
  :: String
  -> PhpExpr
  -> String
  -> Array { name :: String, type_ :: String }
  -> String
  -> Array PhpExpr
  -> Array PhpExpr
  -> Array String
  -> PhpExpr
rewriteLoop loopLabel original name args ret body ns tracked =
  let
    -- Requiring a back edge ensures this pass is confined to loop code.
    hasLoop = any
      ( case _ of
          PhpGoto l -> l == loopLabel
          _ -> false
      )
      ns
    hasCand = any (isCandidate tracked) ns
  in
    if hasLoop && hasCand && all (isSafeOuter tracked) body then
      PhpCompactLoop name args ret (rewriteBody tracked body)
    else original

-- A candidate captures the previous function by value; its body may
-- invoke it but cannot inspect, return or pass that function onwards.
isCandidate :: Array String -> PhpExpr -> Boolean
isCandidate tracked = case _ of
  PhpFunction caps params _ stmts ->
    Array.length params == 1 && any isTracked caps
      && all (\v -> stripRef v == v) caps
      && all (\a -> not (isTracked a.name)) params
      && all (safeInner tracked) stmts
  _ -> false
  where
  isTracked v = Array.elem v tracked

isSafeValue :: Array String -> PhpExpr -> Boolean
isSafeValue tracked = case _ of
  PhpVar v | Array.elem v tracked -> true
  fn@(PhpFunction _ _ _ _) | mentionsTracked tracked fn -> isCandidate tracked fn
  e -> not (mentionsTracked tracked e) && isSafeOuter tracked e

isSafeOuter :: Array String -> PhpExpr -> Boolean
isSafeOuter tracked = case _ of
  PhpAssign _ e -> isSafeValue tracked e
  PhpReturn e -> isSafeValue tracked e
  PhpIf c t e -> clean c && all (isSafeOuter tracked) t && all (isSafeOuter tracked) e
  PhpSwitch s cs d -> clean s
    && all (\c -> all clean c.matchCases && all (isSafeOuter tracked) c.stmts) cs
    && all (isSafeOuter tracked) (fromMaybe [] d)
  PhpGoto _ -> true
  PhpLabel _ -> true
  PhpNull -> true
  PhpRaw "null" -> true
  e -> clean e
  where
  clean e = not (mentionsTracked tracked e) && safeInner [] e

convertCandidate :: Array String -> PhpExpr -> PhpExpr
convertCandidate tracked = case _ of
  fn@(PhpFunction caps params r stmts) | isCandidate tracked fn ->
    PhpCompactFunction caps params r stmts
  e -> e

rewriteBody :: Array String -> Array PhpExpr -> Array PhpExpr
rewriteBody tracked = map case _ of
  PhpAssign v e -> PhpAssign v (convertCandidate tracked e)
  PhpReturn e -> PhpReturn (convertCandidate tracked e)
  e -> mapBranches (rewriteBody tracked) e

-- All raw code and nested closures are excluded from a compact capture body.
-- Passing tracked values to a call is forbidden because `go` rejects tracked
-- `PhpVar`s and all closures. A direct call of the captured function is allowed;
-- its scalar result follows from the TAST signature checked above.
safeInner :: Array String -> PhpExpr -> Boolean
safeInner tracked = go
  where
  go = case _ of
    PhpVar v -> not (Array.elem v tracked)
    PhpGlobalVar _ _ -> true
    PhpInt _ -> true
    PhpNumber _ -> true
    PhpString _ -> true
    PhpBoolean _ -> true
    PhpNull -> true
    PhpRaw "null" -> true
    PhpCall (PhpVar v) xs | Array.elem v tracked -> all go xs
    PhpCall f xs -> go f && all go xs
    PhpDirectCall _ xs -> all go xs
    PhpAssign v e -> not (Array.elem v tracked) && go e
    PhpIf c t e -> go c && all go t && all go e
    PhpMatch s cs d -> go s && all (\c -> go c.val && go c.body) cs && go d
    PhpReturn e -> go e
    PhpBinOp _ a b -> go a && go b
    PhpUnaryOp _ e -> go e
    PhpGlobalSlot _ -> true
    PhpNamedCall _ xs -> all go xs
    PhpTernary c t e -> go c && go t && go e
    PhpArray xs -> all go xs
    PhpAssocArray xs -> all (go <<< _.value) xs
    PhpPropertyAccess e _ -> go e
    PhpRecordAccess e _ -> go e
    PhpArrayIndex e ix -> go e && go ix
    PhpNew _ xs -> all go xs
    PhpInstanceOf e _ -> go e
    PhpThrow e -> go e
    PhpSwitch s cs d -> go s && all (\c -> all go c.matchCases && all go c.stmts) cs && all go
      (fromMaybe [] d)
    _ -> false
