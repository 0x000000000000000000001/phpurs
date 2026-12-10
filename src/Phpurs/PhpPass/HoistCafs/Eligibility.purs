-- | Purity, closedness, and loop-presence predicates deciding which
-- | subexpressions `HoistCafs` may float into lazy CAF or LICM slots.
module Phpurs.PhpPass.HoistCafs.Eligibility
  ( collectImmutableLocals
  , hasLoop
  , isHoistable
  , isNonNullResult
  , isPureClosed
  ) where

import Prelude

import Data.Array as A
import Data.Foldable (all, any, foldl)
import Data.Map as Map
import Data.Maybe (Maybe(..), isJust)
import Data.Set (Set)
import Data.Set as Set
import Data.String as String
import Data.String.Pattern (Pattern(..))
import Data.Tuple (Tuple(..))
import Phpurs.Budget as Budget
import Phpurs.PhpAst (PhpExpr(..))
import Phpurs.PhpAst.Analysis (isTcoLoopLabel)
import Phpurs.PhpAst.Traversal (children, localChildren)

-- | Locals assigned strictly once by `PhpAssign` in `stmts` (outside nested
-- | closures) and never mutated via `PhpAssignExpr`, `PhpUnset`, `PhpTryCatch`,
-- | or parameter/capture bindings.
collectImmutableLocals :: Set String -> Array PhpExpr -> Set String
collectImmutableLocals excluded stmts =
  let
    st = foldl scan { counts: Map.empty, mutated: excluded } stmts
  in
    Set.fromFoldable
      ( A.mapMaybe
          ( \(Tuple v n) ->
              if n == 1 && not (Set.member v st.mutated) then Just v else Nothing
          )
          (Map.toUnfoldable st.counts :: Array (Tuple String Int))
      )
  where
  bump v m = Map.alter
    ( \mb -> Just
        ( case mb of
            Nothing -> 1
            Just n -> n + 1
        )
    )
    v
    m

  collectVars acc = case _ of
    PhpVar v -> Set.insert v acc
    other -> foldl collectVars acc (children other)

  scan acc = case _ of
    PhpAssign v rhs ->
      scan (acc { counts = bump v acc.counts }) rhs
    PhpAssignExpr lhs rhs ->
      scan (acc { mutated = collectVars acc.mutated lhs }) rhs
    PhpUnset v -> acc { mutated = Set.insert v acc.mutated }
    PhpTryCatch tryBody errVar catchBody ->
      let
        acc1 = foldl scan (acc { mutated = Set.insert errVar acc.mutated }) tryBody
      in
        foldl scan acc1 catchBody
    other -> foldl scan acc (localChildren other)

hasLoop :: Array PhpExpr -> Boolean
hasLoop = any checkExpr
  where
  checkExpr = case _ of
    PhpGoto lbl -> isTcoLoopLabel lbl
    PhpWhile _ _ -> true
    other -> any checkExpr (localChildren other)

isNonNullResult :: PhpExpr -> Boolean
isNonNullResult = case _ of
  PhpFunction _ _ _ _ -> true
  PhpNew _ _ -> true
  PhpAssocArray _ -> true
  _ -> false

-- | Eligibility predicate for hoisting a closed pure expression.
-- | Requires at least one allocating/computing form (`PhpCall`, non-nullary `PhpNew`,
-- | or `PhpAssocArray`) and a minimum size so trivial reads are untouched.
isHoistable :: Boolean -> Set String -> PhpExpr -> Boolean
isHoistable isLoop cafLocals expr = case expr of
  PhpFunction caps args _ _ ->
    all (\c -> Set.member c cafLocals) caps && A.length args > 0
  _ ->
    hasWorthwhileWork expr
      && exprNodes expr >= Budget.cafHoistMinNodes
      && isPureClosed isLoop cafLocals expr

hasWorthwhileWork :: PhpExpr -> Boolean
hasWorthwhileWork = case _ of
  PhpCall _ _ -> true
  PhpNew _ args -> not (A.null args)
  PhpAssocArray _ -> true
  other -> any hasWorthwhileWork (children other)

-- | Count AST nodes across all scopes (including closure bodies) so hoisting
-- | decisions account for work inside constructed closures.
exprNodes :: PhpExpr -> Int
exprNodes e = 1 + foldl (\acc c -> acc + exprNodes c) 0 (children e)

isPureClosed :: Boolean -> Set String -> PhpExpr -> Boolean
isPureClosed isLoop cafLocals = go
  where
  go = case _ of
    PhpVar v -> Set.member v cafLocals
    PhpFunction caps args _ _ ->
      all (\c -> Set.member c cafLocals) caps && A.length args > 0
    PhpGlobalVar mbMod ident -> isPureModuleRef mbMod ident
    PhpCall fn args -> calleeAllowed isLoop fn && go fn && all go args
    PhpNew _ args -> all go args
    PhpArray xs -> all go xs
    PhpAssocArray [] -> false
    -- Exclude 1-field `{ value: ... }` mutable `Ref`/`STRef` boxes from CAF hoisting.
    PhpAssocArray [ { key: "value" } ] -> false
    PhpAssocArray xs -> all (\p -> go p.value) xs
    PhpPropertyAccess e _ -> go e
    PhpRecordAccess e _ -> go e
    PhpArrayIndex a i -> go a && go i
    PhpBinOp _ a b -> go a && go b
    PhpUnaryOp _ e -> go e
    PhpInstanceOf e _ -> go e
    PhpClone e -> go e
    PhpTernary c t e -> go c && go t && go e
    PhpMatch s cs d -> go s && all (\c -> go c.val && go c.body) cs && go d
    PhpInt _ -> true
    PhpNumber _ -> true
    PhpString _ -> true
    PhpBoolean _ -> true
    PhpNull -> true
    _ -> false

-- | For cross-call static CAF hoisting (non-loop), restrict calls to pure stdlib
-- | dictionary/combinator modules (`Data.*`, `Control.*`, `Foreign.Object`, `Record.*`).
-- | Inside a TCO loop (per-call LICM, zero cross-call state), any pure module is allowed.
calleeAllowed :: Boolean -> PhpExpr -> Boolean
calleeAllowed isLoop fn =
  if isLoop then true
  else case fn of
    PhpGlobalVar (Just parts) _ -> isStdPureLib parts
    PhpCall inner _ -> calleeAllowed isLoop inner
    PhpRecordAccess _ _ -> true
    PhpPropertyAccess _ _ -> true
    _ -> false

isStdPureLib :: Array String -> Boolean
isStdPureLib parts = case A.head parts of
  Just "Data" -> not (A.elem "ST" parts) && parts /= [ "Data", "Lazy" ]
  Just "Control" -> not (A.elem "ST" parts)
  Just "Record" -> not (A.elem "ST" parts)
  Just "Foreign" -> parts == [ "Foreign", "Object" ]
  _ -> false

isPureModuleRef :: Maybe (Array String) -> String -> Boolean
isPureModuleRef mbMod ident = case mbMod of
  Nothing -> true
  Just parts -> case A.head parts of
    Just "Effect" ->
      (parts == [ "Effect" ] || parts == [ "Effect", "Class" ]) && isPureDictIdent ident
    Just "Bench" -> false
    Just "Debug" -> false
    Just "Partial" -> false
    Just "Node" -> false
    Just "Random" -> false
    Just "Unsafe" -> false
    Just "Test" -> not (A.elem "QuickCheck" parts)
    Just _ -> not (A.elem "ST" parts) && parts /= [ "Data", "Lazy" ]
    Nothing -> false

isPureDictIdent :: String -> Boolean
isPureDictIdent name =
  isJust (String.stripPrefix (Pattern "monad") name)
    || isJust (String.stripPrefix (Pattern "functor") name)
    || isJust (String.stripPrefix (Pattern "apply") name)
    || isJust (String.stripPrefix (Pattern "applicative") name)
    || isJust (String.stripPrefix (Pattern "bind") name)
