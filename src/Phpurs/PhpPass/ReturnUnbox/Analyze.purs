-- | Eligibility extraction and fixed-point product-signature analysis for
-- | `Phpurs.PhpPass.ReturnUnbox`.
module Phpurs.PhpPass.ReturnUnbox.Analyze
  ( computeProductSigs
  , extractFnInfo
  ) where

import Prelude

import Data.Array as A
import Data.Foldable (all, any, foldl)
import Data.Map (Map)
import Data.Map as Map
import Data.Maybe (Maybe(..))
import Data.Set (Set)
import Data.Set as Set
import Data.String as String
import Data.String.Pattern (Pattern(..))
import Data.Tuple (Tuple(..))
import Phpurs.PhpAst (PhpDecl, PhpExpr(..))
import Phpurs.PhpPass.ReturnUnbox.CafCleanup (collectConstNewCafs)
import Phpurs.PhpPass.ReturnUnbox.Support
  ( FnInfo
  , ProductSig
  , collectTopReturns
  , collectTrackedVars
  , containsTryCatch
  , isEligibleNew
  , isOutParamName
  , matchLocalCall
  , mentionsOutParam
  , mentionsVarInExpr
  , unboxSuffix
  )

extractFnInfo :: String -> Set String -> PhpDecl -> Maybe FnInfo
extractFnInfo modPrefix existingIds decl =
  let
    cloneId = decl.identifier <> unboxSuffix
  in
    if Set.member cloneId existingIds then Nothing
    else case String.stripPrefix (Pattern modPrefix) decl.identifier of
      Nothing -> Nothing
      Just localName -> case decl.expression of
        PhpPrivateFunction funcName args _ body -> checkFn localName funcName args body
        PhpUncurriedFunction funcName args _ body -> checkFn localName funcName args body
        PhpNativeFunction funcName args _ body -> checkFn localName funcName args body
        _ -> Nothing
  where
  checkFn localName funcName args body =
    if
      A.null args
        || A.any (\a -> a.type_ == "&") args
        || A.any (\a -> isOutParamName a.name) args
        || mentionsOutParam body
        || containsTryCatch body then Nothing
    else
      Just
        { declId: decl.identifier
        , localName
        , funcName
        , args
        , body
        , cafs: collectConstNewCafs body
        }

-- | Fixed-point analysis computing the exact product signature `(cls, numFields)`
-- | returned along every non-throwing path of each eligible function.
computeProductSigs
  :: Array String
  -> Map String String
  -> Array FnInfo
  -> Map String ProductSig
computeProductSigs ns localToId fnList = go Map.empty
  where
  go known =
    let
      next = Map.fromFoldable
        ( A.mapMaybe
            (\fn -> map (\sig -> Tuple fn.declId sig) (analyzeFnProduct ns localToId known fn))
            fnList
        )
    in
      if next == known then known else go next

data RetAnalysis
  = RetInvalid
  | RetEmpty
  | RetConcrete ProductSig
  | RetForwardOnly ProductSig

mergeAnalysis :: RetAnalysis -> RetAnalysis -> RetAnalysis
mergeAnalysis RetInvalid _ = RetInvalid
mergeAnalysis _ RetInvalid = RetInvalid
mergeAnalysis RetEmpty b = b
mergeAnalysis a RetEmpty = a
mergeAnalysis (RetConcrete s1) (RetConcrete s2) =
  if s1 == s2 then RetConcrete s1 else RetInvalid
mergeAnalysis (RetConcrete s1) (RetForwardOnly s2) =
  if s1 == s2 then RetConcrete s1 else RetInvalid
mergeAnalysis (RetForwardOnly s1) (RetConcrete s2) =
  if s1 == s2 then RetConcrete s1 else RetInvalid
mergeAnalysis (RetForwardOnly s1) (RetForwardOnly s2) =
  if s1 == s2 then RetForwardOnly s1 else RetInvalid

analyzeFnProduct
  :: Array String
  -> Map String String
  -> Map String ProductSig
  -> FnInfo
  -> Maybe ProductSig
analyzeFnProduct ns localToId known fn =
  let
    paramSet = Set.fromFoldable (map _.name fn.args)
    returns = collectTopReturns fn.body
  in
    if A.null returns then Nothing
    else case collectTrackedVars paramSet fn returns of
      Nothing -> Nothing
      Just { tracked, retExprs } ->
        -- Verify tracked variables are never captured, never read outside
        -- `return $v` or `$parent = $v` (where parent is tracked), and never
        -- assigned null except as dead-after-throw or pre-branch init.
        let
          validUses = all (\v -> isSafeTrackedVar tracked v fn.body)
            (Set.toUnfoldable tracked :: Array String)
        in
          if not validUses then Nothing
          else
            let
              resFromReturns = foldl
                (\acc e -> mergeAnalysis acc (classifyRhs ns localToId known fn tracked e))
                RetEmpty
                retExprs
              resFromAssigns = checkBlockAssigns ns localToId known fn tracked fn.body
            in
              case mergeAnalysis resFromReturns resFromAssigns of
                RetConcrete sig -> Just sig
                RetForwardOnly sig -> Just sig
                _ -> Nothing

-- | Check that a tracked return variable is never captured, never passed to
-- | arbitrary expressions, and never left `null` on a live path.
isSafeTrackedVar :: Set String -> String -> Array PhpExpr -> Boolean
isSafeTrackedVar tracked target = checkStmts
  where
  checkStmts xs = go 0
    where
    len = A.length xs
    go i
      | i >= len = true
      | otherwise = case A.index xs i of
          Nothing -> true
          Just stmt -> checkTrackedStmt tracked target checkStmts xs i stmt && go (i + 1)

checkTrackedStmt
  :: Set String
  -> String
  -> (Array PhpExpr -> Boolean)
  -> Array PhpExpr
  -> Int
  -> PhpExpr
  -> Boolean
checkTrackedStmt tracked target checkStmts xs i = case _ of
  PhpAssign v PhpNull | v == target ->
    -- Allowed either before a branching statement (branch init)
    -- or immediately after `PhpThrow` (unreachable dead code).
    let
      prevIsUnreachable = case A.index xs (i - 1) of
        Just (PhpThrow _) -> true
        Just (PhpGoto _) -> true
        _ -> false
      nextIsBranch = hasLaterBranchBeforeRead target (A.drop (i + 1) xs)
    in
      prevIsUnreachable || nextIsBranch
  PhpAssign v rhs | v == target -> not (mentionsVarInExpr target rhs)
  PhpAssign lhs (PhpVar rhs) | rhs == target -> Set.member lhs tracked
  PhpAssign _ rhs -> not (mentionsVarInExpr target rhs)
  PhpReturn (PhpVar v) | v == target -> true
  PhpReturn e -> not (mentionsVarInExpr target e)
  PhpIf cond t e -> not (mentionsVarInExpr target cond) && checkStmts t && checkStmts e
  PhpWhile cond b -> not (mentionsVarInExpr target cond) && checkStmts b
  PhpSwitch subj cases def ->
    not (mentionsVarInExpr target subj)
      && all (\c -> not (any (mentionsVarInExpr target) c.matchCases) && checkStmts c.stmts) cases
      && case def of
        Just d -> checkStmts d
        Nothing -> true
  other -> not (mentionsVarInExpr target other)

hasLaterBranchBeforeRead :: String -> Array PhpExpr -> Boolean
hasLaterBranchBeforeRead v ys = case A.uncons ys of
  Nothing -> false
  Just { head: s, tail: r } -> case s of
    PhpIf _ _ _ -> true
    PhpSwitch _ _ _ -> true
    PhpReturn _ -> false
    other -> not (mentionsVarInExpr v other) && hasLaterBranchBeforeRead v r

classifyRhs
  :: Array String
  -> Map String String
  -> Map String ProductSig
  -> FnInfo
  -> Set String
  -> PhpExpr
  -> RetAnalysis
classifyRhs ns localToId known fn tracked expr = case expr of
  PhpNew cls args | isEligibleNew cls args -> RetConcrete { cls, numFields: A.length args }
  PhpVar v
    | Just caf <- Map.lookup v fn.cafs ->
        RetConcrete { cls: caf.cls, numFields: A.length caf.args }
    | Set.member v tracked -> RetEmpty
  _ -> case matchLocalCall ns localToId expr of
    Just { targetId, args } ->
      if targetId == fn.declId && A.length args == A.length fn.args then
        -- Self-recursive tail return; requires another concrete path in `fn`.
        RetEmpty
      else case Map.lookup targetId known of
        Just sig -> RetForwardOnly sig
        Nothing -> RetInvalid
    Nothing -> RetInvalid

checkBlockAssigns
  :: Array String
  -> Map String String
  -> Map String ProductSig
  -> FnInfo
  -> Set String
  -> Array PhpExpr
  -> RetAnalysis
checkBlockAssigns ns localToId known fn tracked = foldl step RetEmpty
  where
  step acc stmt = case acc of
    RetInvalid -> RetInvalid
    _ -> case stmt of
      PhpAssign v PhpNull | Set.member v tracked -> acc
      PhpAssign v rhs | Set.member v tracked ->
        mergeAnalysis acc (classifyRhs ns localToId known fn tracked rhs)
      PhpIf _ t e ->
        mergeAnalysis
          (mergeAnalysis acc (checkBlockAssigns ns localToId known fn tracked t))
          (checkBlockAssigns ns localToId known fn tracked e)
      PhpWhile _ b ->
        mergeAnalysis acc (checkBlockAssigns ns localToId known fn tracked b)
      PhpSwitch _ cases def ->
        let
          acc1 = foldl
            (\a c -> mergeAnalysis a (checkBlockAssigns ns localToId known fn tracked c.stmts))
            acc
            cases
        in
          case def of
            Just d -> mergeAnalysis acc1 (checkBlockAssigns ns localToId known fn tracked d)
            Nothing -> acc1
      _ -> acc
