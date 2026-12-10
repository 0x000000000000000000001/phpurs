-- | Closed-ADT constructor tables and acyclic TCO parameter-staging cleanup
-- | for `Phpurs.PhpPass.BranchClean`.
module Phpurs.PhpPass.BranchClean.TcoTemps
  ( ClosedAdtMap
  , buildClosedAdtMap
  , elimTcoTemps
  , exprReadsVar
  , isPureOrderFree
  ) where

import Prelude

import Data.Array as A
import Data.Foldable (all, any, foldl)
import Data.Map (Map)
import Data.Map as Map
import Data.Maybe (Maybe(..), isJust)
import Data.Set (Set)
import Data.Set as Set
import Data.String as String
import Data.String.Pattern (Pattern(..), Replacement(..))
import Phpurs.PhpAst (PhpExpr(..))
import Phpurs.PhpAst.Traversal (localChildren)
import PureScript.Backend.Optimizer.CoreFn (DataDecl)

type ClosedAdtMap = Map String (Set String)

type StagedPair = { temp :: String, param :: String, rhs :: PhpExpr }

-- | Canonical closed stdlib `data` ADTs (never `newtype`s).
knownStdlibClosedAdts :: ClosedAdtMap
knownStdlibClosedAdts = foldl addFamily Map.empty
  [ [ "\\Data\\Maybe\\Data_Maybe_Nothing", "\\Data\\Maybe\\Data_Maybe_Just" ]
  , [ "\\Data\\Either\\Data_Either_Left", "\\Data\\Either\\Data_Either_Right" ]
  , [ "\\Data\\Ordering\\Data_Ordering_LT"
    , "\\Data\\Ordering\\Data_Ordering_EQ"
    , "\\Data\\Ordering\\Data_Ordering_GT"
    ]
  , [ "\\Data\\List\\Types\\Data_List_Types_Nil", "\\Data\\List\\Types\\Data_List_Types_Cons" ]
  , [ "\\Data\\Map\\Internal\\Data_Map_Internal_Leaf"
    , "\\Data\\Map\\Internal\\Data_Map_Internal_Node"
    ]
  , [ "\\Control\\Monad\\Rec\\Class\\Control_Monad_Rec_Class_Loop"
    , "\\Control\\Monad\\Rec\\Class\\Control_Monad_Rec_Class_Done"
    ]
  , [ "\\Data\\Tuple\\Data_Tuple_Tuple" ]
  , [ "\\Data\\NonEmpty\\Data_NonEmpty_NonEmpty" ]
  ]

addFamily :: ClosedAdtMap -> Array String -> ClosedAdtMap
addFamily acc classes =
  if A.null classes then acc
  else
    let
      fam = Set.fromFoldable classes
    in
      foldl (\m cls -> Map.insert cls fam m) acc classes

buildClosedAdtMap :: String -> String -> Array DataDecl -> ClosedAdtMap
buildClosedAdtMap rawModName modPrefix dataDecls =
  foldl
    ( \acc decl ->
        addFamily acc
          (map (\ctor -> qualifyCtor rawModName modPrefix ctor.name) decl.constructors)
    )
    knownStdlibClosedAdts
    dataDecls

qualifyCtor :: String -> String -> String -> String
qualifyCtor rawModName modPrefix name =
  "\\" <> String.replaceAll (Pattern ".") (Replacement "\\") rawModName <> "\\"
    <> modPrefix
    <> String.replaceAll (Pattern "'") (Replacement "_prime_") name

isTcoTemp :: String -> Boolean
isTcoTemp name =
  isJust (String.stripPrefix (Pattern "__tco_") name)
    || isJust (String.stripPrefix (Pattern "__elt__") name)
    || isJust (String.stripPrefix (Pattern "__srt_") name)

isTcoGoto :: PhpExpr -> Boolean
isTcoGoto = case _ of
  PhpGoto lbl ->
    String.contains (Pattern "tco_loop_") lbl
      || String.contains (Pattern "tco_eff_loop_") lbl
  _ -> false

-- | Eliminate redundant `$__tco_*` / `$__elt__*` staging assignments before a
-- | TCO back-edge `goto` whenever updates are acyclic (preserving swap cycles
-- | and side-effect ordering).
elimTcoTemps :: Array PhpExpr -> Array PhpExpr
elimTcoTemps stmts =
  let
    recursed = map elimSub stmts
  in
    rewriteTailStaging recursed

elimSub :: PhpExpr -> PhpExpr
elimSub = case _ of
  PhpIf cond t e -> PhpIf cond (elimTcoTemps t) (elimTcoTemps e)
  PhpWhile cond body -> PhpWhile cond (elimTcoTemps body)
  PhpTryCatch tryB errVar catchB -> PhpTryCatch (elimTcoTemps tryB) errVar (elimTcoTemps catchB)
  PhpSwitch subj cases mbDef ->
    PhpSwitch subj (map (\c -> c { stmts = elimTcoTemps c.stmts }) cases) (map elimTcoTemps mbDef)
  PhpFunction caps args ret body -> PhpFunction caps args ret (elimTcoTemps body)
  PhpCompactFunction caps args ret body -> PhpCompactFunction caps args ret (elimTcoTemps body)
  other -> other

rewriteTailStaging :: Array PhpExpr -> Array PhpExpr
rewriteTailStaging stmts = case A.unsnoc stmts of
  Just { init, last } | isTcoGoto last ->
    case extractStaging init of
      Just { prefix, pairs } ->
        prefix <> emitOrderedUpdates pairs <> [ last ]
      Nothing -> stmts
  _ -> stmts

extractStaging :: Array PhpExpr -> Maybe { prefix :: Array PhpExpr, pairs :: Array StagedPair }
extractStaging stmts =
  let
    n = A.length stmts
    maxK = n / 2
  in
    findK maxK
  where
  findK k
    | k <= 0 = Nothing
    | otherwise =
        let
          start = A.length stmts - 2 * k
          saves = A.slice start (start + k) stmts
          writes = A.slice (start + k) (A.length stmts) stmts
        in
          case matchStagingSlice saves writes of
            Just pairs -> Just { prefix: A.take start stmts, pairs }
            Nothing -> findK (k - 1)

matchStagingSlice :: Array PhpExpr -> Array PhpExpr -> Maybe (Array StagedPair)
matchStagingSlice saves writes = do
  pairs <- A.zipWithA matchPair saves writes
  let
    temps = map _.temp pairs
    params = map _.param pairs
    tempSet = Set.fromFoldable temps
    paramSet = Set.fromFoldable params
  if Set.size tempSet /= A.length pairs || Set.size paramSet /= A.length pairs then Nothing
  else if any (\p -> any (\t -> exprReadsVar t p.rhs) temps) pairs then Nothing
  else Just pairs
  where
  matchPair (PhpAssign t rhs) (PhpAssign p (PhpVar t'))
    | isTcoTemp t && t == t' && p /= t = Just { temp: t, param: p, rhs }
  matchPair _ _ = Nothing

emitOrderedUpdates :: Array StagedPair -> Array PhpExpr
emitOrderedUpdates pairs = case pairs of
  [ single ] -> [ PhpAssign single.param single.rhs ]
  _ ->
    let
      res = peelPrefixDirect [] pairs
    in
      res.emitted <> emitPureOrFallback res.rest

-- | Emit leading updates in exact original order as long as each target param
-- | is never read by any subsequent RHS (sound even for side-effecting calls).
peelPrefixDirect
  :: Array PhpExpr -> Array StagedPair -> { emitted :: Array PhpExpr, rest :: Array StagedPair }
peelPrefixDirect acc remaining = case A.uncons remaining of
  Nothing -> { emitted: acc, rest: [] }
  Just { head, tail } ->
    if any (\u -> exprReadsVar head.param u.rhs) tail then
      { emitted: acc, rest: remaining }
    else
      peelPrefixDirect (A.snoc acc (PhpAssign head.param head.rhs)) tail

-- | Emit acyclic updates in dependency order when reordering cannot cross two
-- | potentially side-effecting expressions: any chosen update must have no
-- | remaining readers, and either be pure or have only pure items ahead of it.
emitPureOrFallback :: Array StagedPair -> Array PhpExpr
emitPureOrFallback remaining
  | A.null remaining = []
  | otherwise = go [] remaining
      where
      go acc left = case left of
        [] -> acc
        [ single ] -> A.snoc acc (PhpAssign single.param single.rhs)
        _ -> case findSchedulable 0 left of
          Just idx -> case A.index left idx of
            Just chosen ->
              let
                rest = A.take idx left <> A.drop (idx + 1) left
              in
                go (A.snoc acc (PhpAssign chosen.param chosen.rhs)) rest
            Nothing -> acc <> stageFallback left
          Nothing -> acc <> stageFallback left

findSchedulable :: Int -> Array StagedPair -> Maybe Int
findSchedulable idx left = case A.index left idx of
  Nothing -> Nothing
  Just cand ->
    let
      earlierPure = all (\u -> isPureOrderFree u.rhs) (A.take idx left)
      canMove = isPureOrderFree cand.rhs || earlierPure
    in
      if isIndependent left cand && canMove then Just idx
      else findSchedulable (idx + 1) left

isIndependent :: Array StagedPair -> StagedPair -> Boolean
isIndependent allPairs candidate =
  not (any (\u -> u.param /= candidate.param && exprReadsVar candidate.param u.rhs) allPairs)

stageFallback :: Array StagedPair -> Array PhpExpr
stageFallback pairs =
  map (\u -> PhpAssign u.temp u.rhs) pairs
    <> map (\u -> PhpAssign u.param (PhpVar u.temp)) pairs

exprReadsVar :: String -> PhpExpr -> Boolean
exprReadsVar target = go
  where
  go = case _ of
    PhpVar v -> v == target
    PhpFunction caps _ _ body -> A.elem target caps || any go body
    PhpCompactFunction caps _ _ body -> A.elem target caps || any go body
    PhpRaw s
      | String.contains (Pattern "::$instance") s -> false
      | s == "\"Failed pattern match at \" . __FILE__ . \":\" . __LINE__" -> false
      | otherwise -> String.contains (Pattern "$") s
    other -> any go (localChildren other)

isPureOrderFree :: PhpExpr -> Boolean
isPureOrderFree = go
  where
  go = case _ of
    PhpVar _ -> true
    PhpInt _ -> true
    PhpNumber _ -> true
    PhpString _ -> true
    PhpBoolean _ -> true
    PhpNull -> true
    PhpGlobalVar _ _ -> true
    PhpGlobalSlot _ -> true
    PhpPropertyAccess e _ -> go e
    PhpRecordAccess e _ -> go e
    PhpArray xs -> all go xs
    PhpAssocArray xs -> all (go <<< _.value) xs
    PhpNew _ args -> all go args
    PhpClone e -> go e
    PhpBinOp op a (PhpInt d) | (op == "/" || op == "%") && d /= 0 -> go a
    PhpBinOp op a b -> op /= "/" && op /= "%" && go a && go b
    PhpUnaryOp _ e -> go e
    PhpTernary c t e -> go c && go t && go e
    PhpMatch s cs d -> go s && all (\c -> go c.val && go c.body) cs && go d
    PhpInstanceOf e _ -> go e
    PhpRaw s -> not (String.contains (Pattern "$") s)
    PhpFunction _ _ _ _ -> true
    PhpCompactFunction _ _ _ _ -> true
    _ -> false
