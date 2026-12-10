-- | Path-sensitive closed-ADT `instanceof` refinement for `BranchClean`.
-- |
-- | Tracks pure scrutinees (`$v`, `$v->value0`, `$v->field`) both positively
-- | (known class inside true branches / after `new Cls(...)`) and negatively
-- | (excluded classes after terminating `if (scrut instanceof \Cls)` checks),
-- | preserving exact `Failed pattern match` semantics on arbitrary PHP values.
module Phpurs.PhpPass.BranchClean.Refine
  ( refineKnownTags
  ) where

import Prelude

import Data.Array as A
import Data.Foldable (foldl)
import Data.Map (Map)
import Data.Map as Map
import Data.Maybe (Maybe(..))
import Data.Set (Set)
import Data.Set as Set
import Data.Tuple (Tuple(..))
import Phpurs.PhpAst (PhpExpr(..))
import Phpurs.PhpAst.Traversal (localChildren)
import Phpurs.PhpPass.BranchClean.TcoTemps (ClosedAdtMap)

type KnownEntry = { root :: String, cls :: String }
type ExclEntry = { root :: String, classes :: Set String }
type RefineState =
  { known :: Map String KnownEntry
  , excluded :: Map String ExclEntry
  }

emptyState :: RefineState
emptyState = { known: Map.empty, excluded: Map.empty }

refineKnownTags :: ClosedAdtMap -> Array PhpExpr -> Array PhpExpr
refineKnownTags closedAdts = go emptyState
  where
  go :: RefineState -> Array PhpExpr -> Array PhpExpr
  go st stmts = case A.uncons stmts of
    Nothing -> []
    Just { head, tail } -> case head of
      PhpLabel _ -> head A.: go emptyState tail
      PhpWhile cond body ->
        PhpWhile cond (go emptyState body) A.: go emptyState tail
      PhpIf cond t e -> refineIf closedAdts go st cond t e tail
      PhpSwitch subj cases mbDef ->
        let
          res = refineSwitch (go st) subj cases mbDef
        in
          res.stmt A.: go (invalidateRoots res.assigned st) tail
      PhpTryCatch tryB errVar catchB ->
        PhpTryCatch (go st tryB) errVar (go emptyState catchB) A.: go emptyState tail
      PhpAssign v rhs ->
        PhpAssign v rhs A.: go (updateAssignState v rhs st) tail
      PhpAssignExpr (PhpVar v) rhs ->
        PhpAssignExpr (PhpVar v) rhs A.: go (invalidateRoot v st) tail
      PhpUnset v ->
        PhpUnset v A.: go (invalidateRoot v st) tail
      other ->
        other A.: go (invalidateRoots (collectAssigned [ other ]) st) tail

refineIf
  :: ClosedAdtMap
  -> (RefineState -> Array PhpExpr -> Array PhpExpr)
  -> RefineState
  -> PhpExpr
  -> Array PhpExpr
  -> Array PhpExpr
  -> Array PhpExpr
  -> Array PhpExpr
refineIf closedAdts go st cond t e tail = case evalCond closedAdts st cond of
  KnownTrue -> go st (t <> tail)
  KnownFalse -> go st (e <> tail)
  Refined cond' added ->
    let
      tSt = { known: Map.union added st.known, excluded: st.excluded }
      t' = go tSt t
      e' = go st e
      tTerm = blockTerminates t'
      eTerm = not (A.null e') && blockTerminates e'
      assignedT = if tTerm then Set.empty else collectAssigned t'
      assignedE = if eTerm then Set.empty else collectAssigned e'
      baseNext = invalidateRoots (Set.union assignedT assignedE) st
      nextSt = case cond' of
        PhpInstanceOf scrut cls
          | tTerm && A.null e'
          , Just { key, root } <- pureScrutKey scrut ->
              addExcluded key root cls baseNext
        _ -> baseNext
    in
      PhpIf cond' t' e' A.: go nextSt tail

addExcluded :: String -> String -> String -> RefineState -> RefineState
addExcluded key root cls st =
  let
    prev = case Map.lookup key st.excluded of
      Just entry -> entry.classes
      Nothing -> Set.empty
  in
    st { excluded = Map.insert key { root, classes: Set.insert cls prev } st.excluded }

pureScrutKey :: PhpExpr -> Maybe { key :: String, root :: String }
pureScrutKey = case _ of
  PhpVar v -> Just { key: v, root: v }
  PhpPropertyAccess base prop -> do
    r <- pureScrutKey base
    Just { key: r.key <> "." <> prop, root: r.root }
  PhpRecordAccess base prop -> do
    r <- pureScrutKey base
    Just { key: r.key <> "->" <> prop, root: r.root }
  _ -> Nothing

updateAssignState :: String -> PhpExpr -> RefineState -> RefineState
updateAssignState v rhs st =
  let
    cleared = invalidateRoot v st
  in
    case rhs of
      PhpNew cls _ -> cleared { known = Map.insert v { root: v, cls } cleared.known }
      _ -> case pureScrutKey rhs of
        Just { key } ->
          let
            known' = case Map.lookup key st.known of
              Just entry | entry.root /= v -> Map.insert v { root: v, cls: entry.cls } cleared.known
              _ -> cleared.known
            excl' = case Map.lookup key st.excluded of
              Just entry | entry.root /= v ->
                Map.insert v { root: v, classes: entry.classes } cleared.excluded
              _ -> cleared.excluded
          in
            { known: known', excluded: excl' }
        Nothing -> cleared

invalidateRoot :: String -> RefineState -> RefineState
invalidateRoot v st =
  { known: Map.filter (\e -> e.root /= v) st.known
  , excluded: Map.filter (\e -> e.root /= v) st.excluded
  }

invalidateRoots :: Set String -> RefineState -> RefineState
invalidateRoots vars st =
  if Set.isEmpty vars then st
  else
    { known: Map.filter (\e -> not (Set.member e.root vars)) st.known
    , excluded: Map.filter (\e -> not (Set.member e.root vars)) st.excluded
    }

stmtTerminates :: PhpExpr -> Boolean
stmtTerminates = case _ of
  PhpGoto _ -> true
  PhpReturn _ -> true
  PhpThrow _ -> true
  PhpIf _ t e -> blockTerminates t && blockTerminates e
  _ -> false

blockTerminates :: Array PhpExpr -> Boolean
blockTerminates stmts = case A.last stmts of
  Just s -> stmtTerminates s
  Nothing -> false

refineSwitch
  :: (Array PhpExpr -> Array PhpExpr)
  -> PhpExpr
  -> Array { matchCases :: Array PhpExpr, stmts :: Array PhpExpr }
  -> Maybe (Array PhpExpr)
  -> { stmt :: PhpExpr, assigned :: Set String }
refineSwitch goBlock subj cases mbDef =
  let
    cases' = map (\c -> c { stmts = goBlock c.stmts }) cases
    mbDef' = map goBlock mbDef
    defAssigned = case mbDef' of
      Just d | not (blockTerminates d) -> collectAssigned d
      _ -> Set.empty
    assigned = foldl
      (\s c -> if blockTerminates c.stmts then s else Set.union s (collectAssigned c.stmts))
      defAssigned
      cases'
  in
    { stmt: PhpSwitch subj cases' mbDef', assigned }

data CondEval
  = KnownTrue
  | KnownFalse
  | Refined PhpExpr (Map String KnownEntry)

evalCond :: ClosedAdtMap -> RefineState -> PhpExpr -> CondEval
evalCond closedAdts st = case _ of
  PhpInstanceOf scrut cls | Just { key, root } <- pureScrutKey scrut ->
    case Map.lookup key st.known of
      Just entry
        | entry.cls == cls -> KnownTrue
        | isDisjointSibling closedAdts entry.cls cls -> KnownFalse
      _ -> case Map.lookup key st.excluded of
        Just ex | Set.member cls ex.classes -> KnownFalse
        _ -> Refined (PhpInstanceOf scrut cls) (Map.singleton key { root, cls })
  PhpBinOp "&&" l r -> case evalCond closedAdts st l of
    KnownFalse -> KnownFalse
    KnownTrue -> evalCond closedAdts st r
    Refined l' addL ->
      let
        st' = st { known = Map.union addL st.known }
      in
        case evalCond closedAdts st' r of
          KnownFalse -> KnownFalse
          KnownTrue -> Refined l' addL
          Refined r' addR -> Refined (PhpBinOp "&&" l' r') (Map.union addR addL)
  other -> Refined other Map.empty

preludeTwoCtorComplement :: Map String String
preludeTwoCtorComplement = Map.fromFoldable
  [ Tuple "\\Data\\Maybe\\Data_Maybe_Just" "\\Data\\Maybe\\Data_Maybe_Nothing"
  , Tuple "\\Data\\Maybe\\Data_Maybe_Nothing" "\\Data\\Maybe\\Data_Maybe_Just"
  , Tuple "\\Data\\Either\\Data_Either_Left" "\\Data\\Either\\Data_Either_Right"
  , Tuple "\\Data\\Either\\Data_Either_Right" "\\Data\\Either\\Data_Either_Left"
  , Tuple "\\Data\\List\\Types\\Data_List_Types_Cons" "\\Data\\List\\Types\\Data_List_Types_Nil"
  , Tuple "\\Data\\List\\Types\\Data_List_Types_Nil" "\\Data\\List\\Types\\Data_List_Types_Cons"
  , Tuple "\\Data\\Map\\Internal\\Data_Map_Internal_Node"
      "\\Data\\Map\\Internal\\Data_Map_Internal_Leaf"
  , Tuple "\\Data\\Map\\Internal\\Data_Map_Internal_Leaf"
      "\\Data\\Map\\Internal\\Data_Map_Internal_Node"
  ]

isDisjointSibling :: ClosedAdtMap -> String -> String -> Boolean
isDisjointSibling closedAdts clsA clsB = case Map.lookup clsA closedAdts of
  Just family -> clsA /= clsB && Set.member clsB family
  Nothing -> Map.lookup clsA preludeTwoCtorComplement == Just clsB

collectAssigned :: Array PhpExpr -> Set String
collectAssigned = foldl go Set.empty
  where
  go acc = case _ of
    PhpAssign v rhs -> go (Set.insert v acc) rhs
    PhpAssignExpr (PhpVar v) rhs -> go (Set.insert v acc) rhs
    PhpUnset v -> Set.insert v acc
    PhpFunction _ _ _ _ -> acc
    PhpCompactFunction _ _ _ _ -> acc
    other -> foldl go acc (localChildren other)
