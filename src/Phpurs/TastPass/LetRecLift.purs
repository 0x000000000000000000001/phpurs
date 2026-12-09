-- | General `LetRec` unwrapping, top-level eta-expansion, single-property
-- | hoisting, and top-down singleton + mutual local lambda-lifting on `NeutralExpr`.
-- |
-- | 1. Top-level `f = let rec go = \qs -> body in go` becomes a direct top-level
-- |    recursive function (eliminating `_closure` globals and IIFEs).
-- | 2. Top-level `f ps = [cheap pure lets / pure Abs LetRecs] in (go | \qs -> body)`
-- |    is eta-expanded to arity `|ps| + |qs|`, eliminating per-call closure
-- |    allocation (and cyclic `use (&$go)` GC cycles) in `Data.Map.Internal`,
-- |    `Data.Set`, `Data.List.sortBy`, etc.
-- | 3. Free variables accessed only via a single constant record property inside
-- |    a recursive worker (e.g. `dict.compare`) are hoisted once before recursion.
-- | 4. Non-escaping local recursive `LetRec` groups (both singleton and mutual
-- |    2..6-binding groups like `Data.List.sortBy`'s `descending`/`ascending`/
-- |    `sequences`, lifted top-down so outer workers become top-level `Var`s
-- |    before lifting inner workers like `merge`/`mergePairs`) are lifted to
-- |    module-level `PhpPrivateFunction` workers, except immediate single-use
-- |    self-TCO loops which `Statements.purs` inlines directly into `goto` loops.
module Phpurs.TastPass.LetRecLift (optimize) where

import Prelude

import Control.Monad.State (State, get, modify_, runState)
import Data.Array as A
import Data.Array.NonEmpty as NEA
import Data.Foldable (all, any, foldl, foldr)
import Data.Map (Map)
import Data.Map as Map
import Data.Maybe (Maybe(..))
import Data.Newtype (unwrap)
import Data.Set (Set)
import Data.Set as Set
import Data.String as String
import Data.String.Pattern (Pattern(..), Replacement(..))
import Data.Traversable (traverse)
import Data.Tuple (Tuple(..))
import Phpurs.TastPass.Common.Names (freshPrefixFor)
import Phpurs.TastPass.Protocol (Result)
import PureScript.Backend.Optimizer.Convert (BackendBindingGroup, BackendModule)
import PureScript.Backend.Optimizer.CoreFn
  ( ExprType
  , Ident(..)
  , Literal(..)
  , ModuleName
  , Qualified(..)
  )
import PureScript.Backend.Optimizer.Semantics (NeutralExpr(..))
import PureScript.Backend.Optimizer.Syntax
  ( BackendAccessor(..)
  , BackendOperator(..)
  , BackendSyntax(..)
  , Level(..)
  , Pair(..)
  )
import PureScript.Backend.Optimizer.Syntax as Syn

type Binder = Tuple (Maybe Ident) Level

type LetFrame = { ident :: Maybe Ident, level :: Level, value :: NeutralExpr }

data PureFrame
  = PureLet LetFrame
  | PureLetRec Level (NEA.NonEmptyArray (Tuple Ident NeutralExpr))

type LiftState =
  { modName :: ModuleName
  , prefix :: String
  , nextWorker :: Int
  , liftedGroups :: Array (BackendBindingGroup Ident NeutralExpr)
  , privateNames :: Set Ident
  }

optimize :: BackendModule -> Result
optimize mod =
  let
    prefix = freshPrefixFor "__phpurs_lift_" mod
    initState =
      { modName: mod.name
      , prefix
      , nextWorker: 0
      , liftedGroups: []
      , privateNames: Set.empty
      }
    Tuple newGroups st = runState (processGroups mod.bindings) initState
  in
    { module_: mod { bindings = A.concat newGroups }
    , privateNames: st.privateNames
    }

processGroups
  :: Array (BackendBindingGroup Ident NeutralExpr)
  -> State LiftState (Array (Array (BackendBindingGroup Ident NeutralExpr)))
processGroups = traverse processGroup

processGroup
  :: BackendBindingGroup Ident NeutralExpr
  -> State LiftState (Array (BackendBindingGroup Ident NeutralExpr))
processGroup group = do
  st <- get
  let modName = st.modName
  let canSplit = not group.recursive || A.length group.bindings == 1
  if canSplit then do
    pieces <- traverse (processSingleBinding modName group.recursive) group.bindings
    pure (A.concat pieces)
  else do
    rewritten <- traverse
      (\(Tuple ident expr) -> Tuple ident <$> liftExpr expr)
      group.bindings
    lifted <- takeLiftedGroups
    pure (lifted <> [ group { bindings = rewritten } ])

processSingleBinding
  :: ModuleName
  -> Boolean
  -> Tuple Ident NeutralExpr
  -> State LiftState (Array (BackendBindingGroup Ident NeutralExpr))
processSingleBinding modName wasRec (Tuple ident expr) = do
  let
    Tuple nowRec unwrapped = case tryUnwrapTopLetRec modName ident expr of
      Just e -> Tuple true e
      Nothing -> Tuple wasRec (tryEtaExpandTopLetRec expr)
  liftedExpr <- liftExpr unwrapped
  lifted <- takeLiftedGroups
  pure (lifted <> [ { recursive: nowRec, bindings: [ Tuple ident liftedExpr ] } ])

takeLiftedGroups :: State LiftState (Array (BackendBindingGroup Ident NeutralExpr))
takeLiftedGroups = do
  st <- get
  if A.null st.liftedGroups then pure []
  else do
    modify_ (_ { liftedGroups = [] })
    pure st.liftedGroups

peelOuterTyped :: NeutralExpr -> Tuple (Array ExprType) NeutralExpr
peelOuterTyped (NeutralExpr (Typed ty inner)) =
  let
    Tuple tys core = peelOuterTyped inner
  in
    Tuple (A.cons ty tys) core
peelOuterTyped e = Tuple [] e

rewrapOuterTyped :: Array ExprType -> NeutralExpr -> NeutralExpr
rewrapOuterTyped tys e = foldr (\ty acc -> NeutralExpr (Typed ty acc)) e tys

peel :: NeutralExpr -> BackendSyntax NeutralExpr
peel (NeutralExpr (Typed _ inner)) = peel inner
peel (NeutralExpr (Syn.TypeApp inner _)) = peel inner
peel (NeutralExpr s) = s

flattenAbs :: NeutralExpr -> Maybe { params :: Array Binder, body :: NeutralExpr }
flattenAbs expr = case peel expr of
  Abs ps body ->
    let
      headPs = NEA.toArray ps
    in
      case flattenAbs body of
        Just rest -> Just { params: headPs <> rest.params, body: rest.body }
        Nothing -> Just { params: headPs, body }
  _ -> Nothing

flattenWorker
  :: NeutralExpr -> Maybe { isUncurried :: Boolean, params :: Array Binder, body :: NeutralExpr }
flattenWorker expr = case peel expr of
  UncurriedAbs ps body | not (A.null ps) ->
    Just { isUncurried: true, params: ps, body }
  _ ->
    map (\f -> { isUncurried: false, params: f.params, body: f.body }) (flattenAbs expr)

-- | 1. Unwrap top-level `f = let rec go = \qs -> body in go` into a direct
-- |    recursive binding `f = \qs -> body[go := Mod.f]`.
tryUnwrapTopLetRec :: ModuleName -> Ident -> NeutralExpr -> Maybe NeutralExpr
tryUnwrapTopLetRec modName ident expr =
  let
    Tuple outerTys core = peelOuterTyped expr
  in
    case peel core of
      LetRec goLvl binds retExpr
        | [ Tuple _ goVal ] <- NEA.toArray binds
        , Local _ retLvl <- peel retExpr
        , retLvl == goLvl
        , Just _ <- flattenAbs goVal ->
            let
              selfVar = NeutralExpr (Var (Qualified (Just modName) ident))
              replaced = replaceLevelWithExpr goLvl selfVar goVal
            in
              Just (rewrapOuterTyped outerTys replaced)
      _ -> Nothing

-- | 2. Eta-expand top-level functions whose body introduces only cheap pure
-- |    bindings and pure `Abs`-only `LetRec` workers before returning either:
-- |    (a) a singleton `LetRec` worker `go` (e.g. `Data.Map.Internal.{lookup,insert}`), or
-- |    (b) a final lambda `\qs -> finalBody` (e.g. `Data.List.sortBy`).
tryEtaExpandTopLetRec :: NeutralExpr -> NeutralExpr
tryEtaExpandTopLetRec expr =
  let
    Tuple outerTys core = peelOuterTyped expr
  in
    case flattenAbs core of
      Just { params: ps, body: afterAbs } ->
        -- Case (a): cheap lets followed by `let rec go = \qs -> body in go`
        case tryEtaSingleton ps outerTys afterAbs of
          Just expanded -> expanded
          Nothing ->
            -- Case (b): cheap lets & pure `Abs`-only `LetRec`s followed by `\qs -> finalBody`
            case tryEtaPastPureFrames ps outerTys afterAbs of
              Just expanded -> expanded
              Nothing ->
                -- Case (c): pure-condition `Branch` where every branch returns an `Abs`
                -- (and/or `EffectDefer` after eta-lifting common parameters).
                case tryEtaLiftBranch ps outerTys afterAbs of
                  Just expanded -> expanded
                  Nothing ->
                    case tryFloatBranchEffectDefer afterAbs of
                      Just floated | Just nePs <- NEA.fromArray ps ->
                        rewrapOuterTyped outerTys (NeutralExpr (Abs nePs floated))
                      _ -> expr
      Nothing -> expr
  where
  tryEtaLiftBranch ps outerTys afterAbs =
    let
      Tuple outerFrames inner = extractCheapLetFrames afterAbs
    in
      case peel inner of
        Branch pairs def
          | all (\(Pair c _) -> isPureBranchCond c) pairs ->
              let
                pairArr = NEA.toArray pairs
                decompose br =
                  let
                    Tuple brFrames brInner = extractCheapLetFrames br
                  in
                    map (\fn -> { frames: brFrames, params: fn.params, body: fn.body })
                      (flattenAbs brInner)
              in
                case traverse (\(Pair c rhs) -> Tuple c <$> decompose rhs) pairArr, decompose def of
                  Just pairDecs, Just defDec ->
                    let
                      allCounts = A.snoc (map (\(Tuple _ d) -> A.length d.params) pairDecs)
                        (A.length defDec.params)
                      minK = foldl min (A.length defDec.params) allCounts
                    in
                      if minK <= 0 then Nothing
                      else
                        let
                          base = maxLevel expr + 1
                          qs' = A.mapWithIndex
                            (\i (Tuple mbId _) -> Tuple mbId (Level (base + i)))
                            (A.take minK defDec.params)
                          rewriteDec d =
                            let
                              peeled = A.take minK d.params
                              rem = A.drop minK d.params
                              renamedBody = foldl
                                ( \b (Tuple (Tuple _ oldL) (Tuple newId newL)) ->
                                    renameLevelWithIdent oldL newId newL b
                                )
                                d.body
                                (A.zip peeled qs')
                              innerExpr = case NEA.fromArray rem of
                                Just neRem -> NeutralExpr (Abs neRem renamedBody)
                                Nothing -> renamedBody
                            in
                              rewrapLetFrames d.frames innerExpr
                          newPairsArr = map (\(Tuple c d) -> Pair c (rewriteDec d)) pairDecs
                          newDef = rewriteDec defDec
                        in
                          case NEA.fromArray (ps <> qs'), NEA.fromArray newPairsArr of
                            Just allPs, Just nePairs ->
                              let
                                rebuilt = rewrapLetFrames outerFrames
                                  (NeutralExpr (Branch nePairs newDef))
                                finalBody = case tryFloatBranchEffectDefer rebuilt of
                                  Just floated -> floated
                                  Nothing -> rebuilt
                              in
                                Just (rewrapOuterTyped outerTys (NeutralExpr (Abs allPs finalBody)))
                            _, _ -> Nothing
                  _, _ -> Nothing
        _ -> Nothing

  tryFloatBranchEffectDefer body =
    let
      Tuple outerFrames inner = extractCheapLetFrames body
    in
      case peel inner of
        Branch pairs def
          | all (\(Pair c _) -> isPureBranchCond c) pairs ->
              let
                pairArr = NEA.toArray pairs
                decomposeEff br =
                  let
                    Tuple brFrames brInner = extractCheapLetFrames br
                  in
                    case peel brInner of
                      EffectDefer eff -> Just (rewrapLetFrames brFrames eff)
                      _ | isEffectBranchNode brInner -> Just (rewrapLetFrames brFrames brInner)
                      _ -> Nothing
                isEffectBranchNode e = case peel e of
                  EffectBind _ _ _ _ -> true
                  EffectPure _ -> true
                  PrimEffect _ -> true
                  UncurriedEffectApp _ _ -> true
                  Let _ _ _ b -> isEffectBranchNode b
                  _ -> false
              in
                case
                  traverse (\(Pair c rhs) -> Pair c <$> decomposeEff rhs) pairArr,
                  decomposeEff def
                  of
                  Just newPairsArr, Just newDef ->
                    case NEA.fromArray newPairsArr of
                      Just nePairs ->
                        Just
                          ( rewrapLetFrames outerFrames
                              (NeutralExpr (EffectDefer (NeutralExpr (Branch nePairs newDef))))
                          )
                      Nothing -> Nothing
                  _, _ -> Nothing
        _ -> Nothing

  isPureBranchCond e = case peel e of
    Lit _ -> true
    Local _ _ -> true
    Var _ -> true
    Accessor t (GetProp _) -> isPureBranchCond t
    Accessor t (GetCtorField _ _ _ _ _ _) -> isPureBranchCond t
    PrimOp (Op1 _ a) -> isPureBranchCond a
    PrimOp (Op2 _ a b) -> isPureBranchCond a && isPureBranchCond b
    _ -> false
  tryEtaSingleton ps outerTys afterAbs =
    let
      Tuple frames inner = extractCheapLetFrames afterAbs
    in
      case peel inner of
        LetRec goLvl binds retExpr
          | [ Tuple goIdent goVal ] <- NEA.toArray binds
          , Local _ retLvl <- peel retExpr
          , retLvl == goLvl
          , Just { params: qs, body: goBody } <- flattenAbs goVal
          , allCallsSaturated goLvl (A.length qs) goBody ->
              let
                base = maxLevel expr + 1
                qs' = A.mapWithIndex
                  (\i (Tuple mbId _) -> Tuple mbId (Level (base + i)))
                  qs
                callArgs = map (\(Tuple mbId l) -> NeutralExpr (Local mbId l)) qs'
              in
                case NEA.fromArray (ps <> qs'), NEA.fromArray callArgs of
                  Just allPs, Just neArgs ->
                    let
                      callGo = NeutralExpr
                        (App (NeutralExpr (Local (Just goIdent) goLvl)) neArgs)
                      newLetRec = NeutralExpr (LetRec goLvl binds callGo)
                      wrapped = rewrapLetFrames frames newLetRec
                    in
                      Just (rewrapOuterTyped outerTys (NeutralExpr (Abs allPs wrapped)))
                  _, _ -> Nothing
        _ -> Nothing

  tryEtaPastPureFrames ps outerTys afterAbs =
    let
      Tuple frames inner = extractPureFrames afterAbs
    in
      if A.null frames || not (any isLetRecFrame frames) then Nothing
      else case flattenAbs inner of
        Just { params: qs, body: finalBody } | not (A.null qs) ->
          let
            base = maxLevel expr + 1
            qs' = A.mapWithIndex
              (\i (Tuple mbId _) -> Tuple mbId (Level (base + i)))
              qs
            renamedBody = foldl
              ( \b (Tuple (Tuple _ oldL) (Tuple newId newL)) ->
                  renameLevelWithIdent oldL newId newL b
              )
              finalBody
              (A.zip qs qs')
          in
            case NEA.fromArray (ps <> qs') of
              Just allPs ->
                let
                  wrapped = rewrapPureFrames frames renamedBody
                in
                  Just (rewrapOuterTyped outerTys (NeutralExpr (Abs allPs wrapped)))
              Nothing -> Nothing
        _ -> Nothing

  isLetRecFrame = case _ of
    PureLetRec _ _ -> true
    PureLet _ -> false

extractPureFrames :: NeutralExpr -> Tuple (Array PureFrame) NeutralExpr
extractPureFrames expr = case peel expr of
  Let ident lvl val body | isCheapPure val ->
    let
      Tuple rest inner = extractPureFrames body
    in
      Tuple (A.cons (PureLet { ident, level: lvl, value: val }) rest) inner
  LetRec lvl binds body | all (\(Tuple _ v) -> isAbsExpr v) (NEA.toArray binds) ->
    let
      Tuple rest inner = extractPureFrames body
    in
      Tuple (A.cons (PureLetRec lvl binds) rest) inner
  _ -> Tuple [] expr

isAbsExpr :: NeutralExpr -> Boolean
isAbsExpr e = case peel e of
  Abs _ _ -> true
  UncurriedAbs _ _ -> true
  _ -> false

rewrapPureFrames :: Array PureFrame -> NeutralExpr -> NeutralExpr
rewrapPureFrames frames body = foldr wrap body frames
  where
  wrap (PureLet f) acc = NeutralExpr (Let f.ident f.level f.value acc)
  wrap (PureLetRec lvl binds) acc = NeutralExpr (LetRec lvl binds acc)

extractCheapLetFrames :: NeutralExpr -> Tuple (Array LetFrame) NeutralExpr
extractCheapLetFrames expr = case peel expr of
  Let ident lvl val body | isCheapPure val ->
    let
      Tuple rest inner = extractCheapLetFrames body
    in
      Tuple (A.cons { ident, level: lvl, value: val } rest) inner
  _ -> Tuple [] expr

rewrapLetFrames :: Array LetFrame -> NeutralExpr -> NeutralExpr
rewrapLetFrames frames body =
  foldr (\f acc -> NeutralExpr (Let f.ident f.level f.value acc)) body frames

isCheapPure :: NeutralExpr -> Boolean
isCheapPure expr = case peel expr of
  Lit (LitInt _) -> true
  Lit (LitNumber _) -> true
  Lit (LitString _) -> true
  Lit (LitChar _) -> true
  Lit (LitBoolean _) -> true
  Local _ _ -> true
  Var _ -> true
  Accessor target (GetProp _) -> case peel target of
    Local _ _ -> true
    Var _ -> true
    _ -> false
  _ -> false

-- | Top-down `LetRec` lifting so outer workers become top-level `Var`s before
-- | inner nested `LetRec`s are analyzed (e.g. `merge` lifts before `mergePairs`,
-- | so `mergePairs` no longer captures `merge` as a local closure variable).
liftExpr :: NeutralExpr -> State LiftState NeutralExpr
liftExpr (NeutralExpr syntax) = case syntax of
  LetRec goLvl binds recBody ->
    case NEA.toArray binds of
      [ Tuple goIdent goVal ] ->
        tryLiftSingleton goLvl goIdent goVal binds recBody
      bindsArr | A.length bindsArr >= 2 && A.length bindsArr <= 6 ->
        tryLiftMutual goLvl bindsArr binds recBody
      _ -> descendLetRec goLvl binds recBody
  other -> NeutralExpr <$> traverse liftExpr other

descendLetRec
  :: Level
  -> NEA.NonEmptyArray (Tuple Ident NeutralExpr)
  -> NeutralExpr
  -> State LiftState NeutralExpr
descendLetRec goLvl binds recBody = do
  binds' <- traverse (\(Tuple id v) -> Tuple id <$> liftExpr v) binds
  recBody' <- liftExpr recBody
  pure (NeutralExpr (LetRec goLvl binds' recBody'))

tryLiftSingleton
  :: Level
  -> Ident
  -> NeutralExpr
  -> NEA.NonEmptyArray (Tuple Ident NeutralExpr)
  -> NeutralExpr
  -> State LiftState NeutralExpr
tryLiftSingleton goLvl goIdent goVal binds recBody = case flattenWorker goVal of
  Nothing -> descendLetRec goLvl binds recBody
  Just { isUncurried, params: qs, body: goBody } ->
    let
      arity = A.length qs
      recUses = countLevel goLvl recBody
      selfUses = countLevel goLvl goBody
      checkSat = if isUncurried then allUncurriedCallsSaturated else allCallsSaturated
      rewriteCalls = if isUncurried then rewriteSaturatedUncurriedCalls else rewriteSaturatedCalls
    in
      if recUses == 0 then liftExpr recBody
      else if selfUses == 0 then descendLetRec goLvl binds recBody
      else if not (checkSat goLvl arity goBody && checkSat goLvl arity recBody) then
        descendLetRec goLvl binds recBody
      else do
        let
          uncondCall = isDirectWorkerCallTo isUncurried goLvl arity recBody
          Tuple propFrames goBodyProp =
            if uncondCall then hoistSinglePropFvs goLvl qs goBody recBody
            else Tuple [] goBody
        if not isUncurried && isImmediateSingleUseTco goLvl arity goBodyProp recBody then do
          goBody' <- liftExpr goBodyProp
          recBody' <- liftExpr recBody
          case NEA.fromArray qs of
            Just neQs ->
              let
                newVal = NeutralExpr (Abs neQs goBody')
                newLetRec = NeutralExpr
                  (LetRec goLvl (NEA.singleton (Tuple goIdent newVal)) recBody')
              in
                pure (rewrapLetFrames propFrames newLetRec)
            Nothing -> descendLetRec goLvl binds recBody
        else do
          let
            paramLvls = Set.fromFoldable (map (\(Tuple _ l) -> l) qs)
            rawFvs = collectFreeLocals (Set.insert goLvl paramLvls) goBodyProp
            fvLevels = map (\(Tuple _ l) -> l) rawFvs
            distinctFvLevels = A.length (A.nub fvLevels) == A.length fvLevels
            fvLevelSet = Set.fromFoldable fvLevels
          if
            not distinctFvLevels
              || A.length rawFvs > 6
              || A.length rawFvs + arity > 8
              || anyCallShadows goLvl fvLevelSet goBodyProp
              || anyCallShadows goLvl fvLevelSet recBody then
            descendLetRec goLvl binds recBody
          else do
            st <- get
            let workerIdx = st.nextWorker
            let safeGo = sanitizeIdent (unwrap goIdent)
            let workerIdent = Ident (st.prefix <> show workerIdx <> "_" <> safeGo)
            let workerVar = NeutralExpr (Var (Qualified (Just st.modName) workerIdent))
            let freshBase = max (maxLevel goBodyProp) (maxLevel recBody) + 1
            let
              fvMapping = A.mapWithIndex
                ( \i (Tuple oldMb oldLvl) ->
                    let
                      newId = Just (Ident ("_fv" <> show i))
                      newLvl = Level (freshBase + i)
                    in
                      { oldMb, oldLvl, newId, newLvl }
                )
                rawFvs
            let
              fvBinders = map (\m -> Tuple m.newId m.newLvl) fvMapping
              fvWorkerRefs = map (\m -> NeutralExpr (Local m.newId m.newLvl)) fvMapping
              fvCallSiteRefs = map (\m -> NeutralExpr (Local m.oldMb m.oldLvl)) fvMapping
              renamedBody = foldl
                (\b m -> renameLevelWithIdent m.oldLvl m.newId m.newLvl b)
                goBodyProp
                fvMapping
              workerBodyRaw = rewriteCalls goLvl arity workerVar fvWorkerRefs renamedBody
              newRecBodyRaw = rewriteCalls goLvl arity workerVar fvCallSiteRefs recBody
            case NEA.fromArray (fvBinders <> qs) of
              Just allParams -> do
                -- Reserve worker index & name BEFORE descending into workerBodyRaw / newRecBodyRaw
                modify_ \s ->
                  s
                    { nextWorker = workerIdx + 1
                    , privateNames = Set.insert workerIdent s.privateNames
                    }
                workerBody <- liftExpr workerBodyRaw
                let workerExpr = NeutralExpr (Abs allParams workerBody)
                let workerGroup = { recursive: true, bindings: [ Tuple workerIdent workerExpr ] }
                modify_ \s -> s { liftedGroups = A.snoc s.liftedGroups workerGroup }
                newRecBody <- liftExpr newRecBodyRaw
                pure (rewrapLetFrames propFrames newRecBody)
              Nothing -> descendLetRec goLvl binds recBody

type ParsedMutual =
  { ident :: Ident
  , isUncurried :: Boolean
  , params :: Array Binder
  , arity :: Int
  , body :: NeutralExpr
  }

-- | Lift a mutually recursive `LetRec` group of 2..6 `Abs` or `UncurriedAbs` bindings
-- | when every reference to any member across the group and `recBody` is a saturated call.
tryLiftMutual
  :: Level
  -> Array (Tuple Ident NeutralExpr)
  -> NEA.NonEmptyArray (Tuple Ident NeutralExpr)
  -> NeutralExpr
  -> State LiftState NeutralExpr
tryLiftMutual goLvl bindsArr binds recBody =
  case parseAll bindsArr of
    Nothing -> descendLetRec goLvl binds recBody
    Just parsed ->
      let
        arityMap = Map.fromFoldable
          (map (\p -> Tuple p.ident { arity: p.arity, isUncurried: p.isUncurried }) parsed)
        allSaturated =
          all (\p -> allMutualCallsSaturated goLvl arityMap p.body) parsed
            && allMutualCallsSaturated goLvl arityMap recBody
      in
        if not allSaturated then descendLetRec goLvl binds recBody
        else
          let
            rawFvs = dedupBinders
              ( A.concatMap
                  ( \p ->
                      let
                        pLvls = Set.fromFoldable (map (\(Tuple _ l) -> l) p.params)
                      in
                        collectFreeLocals (Set.insert goLvl pLvls) p.body
                  )
                  parsed
              )
            fvLevels = map (\(Tuple _ l) -> l) rawFvs
            distinctFvLevels = A.length (A.nub fvLevels) == A.length fvLevels
            fvLevelSet = Set.fromFoldable fvLevels
            maxArity = foldl (\m p -> max m p.arity) 0 parsed
            shadowed =
              any (\p -> anyCallShadows goLvl fvLevelSet p.body) parsed
                || anyCallShadows goLvl fvLevelSet recBody
          in
            if
              not distinctFvLevels
                || A.length rawFvs > 6
                || A.length rawFvs + maxArity > 8
                || shadowed then
              descendLetRec goLvl binds recBody
            else do
              st <- get
              let startIdx = st.nextWorker
              let
                freshBase =
                  max (foldl (\m p -> max m (maxLevel p.body)) 0 parsed) (maxLevel recBody) + 1
                fvMapping = A.mapWithIndex
                  ( \i (Tuple oldMb oldLvl) ->
                      let
                        newId = Just (Ident ("_fv" <> show i))
                        newLvl = Level (freshBase + i)
                      in
                        { oldMb, oldLvl, newId, newLvl }
                  )
                  rawFvs
                fvBinders = map (\m -> Tuple m.newId m.newLvl) fvMapping
                fvWorkerRefs = map (\m -> NeutralExpr (Local m.newId m.newLvl)) fvMapping
                fvCallSiteRefs = map (\m -> NeutralExpr (Local m.oldMb m.oldLvl)) fvMapping
                workerEntries = A.mapWithIndex
                  ( \i p ->
                      let
                        wId = Ident
                          ( st.prefix <> show (startIdx + i) <> "_" <> sanitizeIdent
                              (unwrap p.ident)
                          )
                        wVar = NeutralExpr (Var (Qualified (Just st.modName) wId))
                      in
                        { orig: p, workerIdent: wId, workerVar: wVar }
                  )
                  parsed
                workerMap = Map.fromFoldable
                  ( map
                      ( \w -> Tuple w.orig.ident
                          { var: w.workerVar
                          , arity: w.orig.arity
                          , isUncurried: w.orig.isUncurried
                          }
                      )
                      workerEntries
                  )
              modify_ \s ->
                s
                  { nextWorker = startIdx + A.length workerEntries
                  , privateNames = foldl (\ps w -> Set.insert w.workerIdent ps) s.privateNames
                      workerEntries
                  }
              liftedBindings <- traverse
                ( \w -> do
                    let
                      renamed = foldl
                        (\b m -> renameLevelWithIdent m.oldLvl m.newId m.newLvl b)
                        w.orig.body
                        fvMapping
                      rewritten = rewriteMutualCalls goLvl workerMap fvWorkerRefs renamed
                    liftedBody <- liftExpr rewritten
                    case NEA.fromArray (fvBinders <> w.orig.params) of
                      Just allParams -> pure
                        (Tuple w.workerIdent (NeutralExpr (Abs allParams liftedBody)))
                      Nothing -> pure (Tuple w.workerIdent liftedBody)
                )
                workerEntries
              let workerGroup = { recursive: true, bindings: liftedBindings }
              modify_ \s -> s { liftedGroups = A.snoc s.liftedGroups workerGroup }
              let newRecBodyRaw = rewriteMutualCalls goLvl workerMap fvCallSiteRefs recBody
              liftExpr newRecBodyRaw
  where
  parseAll arr = go arr []
    where
    go xs acc = case A.uncons xs of
      Nothing -> Just acc
      Just { head: Tuple id val, tail } -> case flattenWorker val of
        Just { isUncurried, params, body } | not (A.null params) ->
          go tail (A.snoc acc { ident: id, isUncurried, params, arity: A.length params, body })
        _ -> Nothing

dedupBinders :: Array Binder -> Array Binder
dedupBinders collected =
  ( foldl
      ( \acc b ->
          if Map.member b acc.seen then acc
          else { seen: Map.insert b unit acc.seen, list: A.snoc acc.list b }
      )
      { seen: Map.empty :: Map Binder Unit, list: [] }
      collected
  ).list

collectFlatApps :: NeutralExpr -> Tuple NeutralExpr (Array NeutralExpr)
collectFlatApps e = case peel e of
  App fn args ->
    let
      Tuple h earlier = collectFlatApps fn
    in
      Tuple h (earlier <> NEA.toArray args)
  _ -> Tuple e []

allMutualCallsSaturated
  :: Level -> Map Ident { arity :: Int, isUncurried :: Boolean } -> NeutralExpr -> Boolean
allMutualCallsSaturated target arityMap = go
  where
  go expr@(NeutralExpr syntax) = case syntax of
    Local _ l -> l /= target
    App _ _ ->
      let
        Tuple head allArgs = collectFlatApps expr
      in
        case peel head of
          Local (Just id) l | l == target ->
            case Map.lookup id arityMap of
              Just entry | not entry.isUncurried -> A.length allArgs == entry.arity && all go
                allArgs
              _ -> false
          _ -> go head && all go allArgs
    UncurriedApp fn args ->
      case peel fn of
        Local (Just id) l | l == target ->
          case Map.lookup id arityMap of
            Just entry | entry.isUncurried -> A.length args == entry.arity && all go args
            _ -> false
        _ -> go fn && all go args
    Let _ l val body -> go val && (l == target || go body)
    EffectBind _ l val body -> go val && (l == target || go body)
    Abs params body ->
      A.any (\(Tuple _ l) -> l == target) (NEA.toArray params) || go body
    UncurriedAbs params body ->
      A.any (\(Tuple _ l) -> l == target) params || go body
    UncurriedEffectAbs params body ->
      A.any (\(Tuple _ l) -> l == target) params || go body
    LetRec l binds body ->
      l == target || (all (\(Tuple _ v) -> go v) (NEA.toArray binds) && go body)
    other -> foldl (\acc child -> acc && go child) true other

rewriteMutualCalls
  :: Level
  -> Map Ident { var :: NeutralExpr, arity :: Int, isUncurried :: Boolean }
  -> Array NeutralExpr
  -> NeutralExpr
  -> NeutralExpr
rewriteMutualCalls target workerMap extraArgs = go
  where
  go expr@(NeutralExpr syntax) = case syntax of
    App _ _ ->
      let
        Tuple head allArgs = collectFlatApps expr
      in
        case peel head of
          Local (Just id) l
            | l == target
            , Just entry <- Map.lookup id workerMap
            , not entry.isUncurried
            , A.length allArgs == entry.arity ->
                let
                  args' = map go allArgs
                in
                  case NEA.fromArray (extraArgs <> args') of
                    Just neArgs -> NeutralExpr (App entry.var neArgs)
                    Nothing -> NeutralExpr (map go syntax)
          _ -> NeutralExpr (map go syntax)
    UncurriedApp fn args ->
      case peel fn of
        Local (Just id) l
          | l == target
          , Just entry <- Map.lookup id workerMap
          , entry.isUncurried
          , A.length args == entry.arity ->
              let
                args' = map go args
              in
                case NEA.fromArray (extraArgs <> args') of
                  Just neArgs -> NeutralExpr (App entry.var neArgs)
                  Nothing -> NeutralExpr (map go syntax)
        _ -> NeutralExpr (map go syntax)
    Let ident l val body ->
      NeutralExpr (Let ident l (go val) (if l == target then body else go body))
    EffectBind ident l val body ->
      NeutralExpr (EffectBind ident l (go val) (if l == target then body else go body))
    Abs params body ->
      NeutralExpr
        ( Abs params
            (if A.any (\(Tuple _ l) -> l == target) (NEA.toArray params) then body else go body)
        )
    UncurriedAbs params body ->
      NeutralExpr
        ( UncurriedAbs params
            (if A.any (\(Tuple _ l) -> l == target) params then body else go body)
        )
    UncurriedEffectAbs params body ->
      NeutralExpr
        ( UncurriedEffectAbs params
            (if A.any (\(Tuple _ l) -> l == target) params then body else go body)
        )
    LetRec l binds body ->
      if l == target then NeutralExpr (LetRec l binds body)
      else NeutralExpr (LetRec l (map (\(Tuple id v) -> Tuple id (go v)) binds) (go body))
    other -> NeutralExpr (map go other)

sanitizeIdent :: String -> String
sanitizeIdent s =
  String.replaceAll (Pattern "'") (Replacement "_prime_")
    (String.replaceAll (Pattern "$") (Replacement "_dollar_") s)

hoistSinglePropFvs
  :: Level
  -> Array Binder
  -> NeutralExpr
  -> NeutralExpr
  -> Tuple (Array LetFrame) NeutralExpr
hoistSinglePropFvs goLvl qs goBody recBody =
  let
    paramLvls = Set.fromFoldable (map (\(Tuple _ l) -> l) qs)
    rawFvs = collectFreeLocals (Set.insert goLvl paramLvls) goBody
    distinctFvLevels = A.length (A.nub (map (\(Tuple _ l) -> l) rawFvs)) == A.length rawFvs
  in
    if not distinctFvLevels then Tuple [] goBody
    else
      let
        base = max (maxLevel goBody) (maxLevel recBody) + 1
        step acc (Tuple mbId fvLvl) =
          case soleRecordProp fvLvl goBody of
            Just prop ->
              let
                newLvl = Level acc.next
                newId = Just (Ident ("__prop_" <> prop))
                frame =
                  { ident: newId
                  , level: newLvl
                  , value: NeutralExpr (Accessor (NeutralExpr (Local mbId fvLvl)) (GetProp prop))
                  }
                body' = replacePropAccess fvLvl prop (NeutralExpr (Local newId newLvl)) acc.body
              in
                { next: acc.next + 1, frames: A.snoc acc.frames frame, body: body' }
            Nothing -> acc
        res = foldl step { next: base, frames: [], body: goBody } rawFvs
      in
        Tuple res.frames res.body

data PropUsage = Unused | SingleProp String | NonProp

combinePropUsage :: PropUsage -> PropUsage -> PropUsage
combinePropUsage Unused u = u
combinePropUsage u Unused = u
combinePropUsage (SingleProp a) (SingleProp b) | a == b = SingleProp a
combinePropUsage _ _ = NonProp

soleRecordProp :: Level -> NeutralExpr -> Maybe String
soleRecordProp target expr = case go expr of
  SingleProp p -> Just p
  _ -> Nothing
  where
  go (NeutralExpr syntax) = case syntax of
    Accessor inner (GetProp prop)
      | Local _ l <- peel inner
      , l == target -> SingleProp prop
    Local _ l -> if l == target then NonProp else Unused
    Let _ l val body ->
      combinePropUsage (go val) (if l == target then Unused else go body)
    EffectBind _ l val body ->
      combinePropUsage (go val) (if l == target then Unused else go body)
    Abs params body ->
      if A.any (\(Tuple _ l) -> l == target) (NEA.toArray params) then Unused else go body
    UncurriedAbs params body ->
      if A.any (\(Tuple _ l) -> l == target) params then Unused else go body
    UncurriedEffectAbs params body ->
      if A.any (\(Tuple _ l) -> l == target) params then Unused else go body
    LetRec l binds body ->
      if l == target then Unused
      else
        combinePropUsage
          (foldl (\acc (Tuple _ v) -> combinePropUsage acc (go v)) Unused (NEA.toArray binds))
          (go body)
    other -> foldl (\acc child -> combinePropUsage acc (go child)) Unused other

replacePropAccess :: Level -> String -> NeutralExpr -> NeutralExpr -> NeutralExpr
replacePropAccess target prop replacement = go
  where
  go (NeutralExpr syntax) = case syntax of
    Accessor inner (GetProp p)
      | p == prop
      , Local _ l <- peel inner
      , l == target -> replacement
    Let ident l val body ->
      NeutralExpr (Let ident l (go val) (if l == target then body else go body))
    EffectBind ident l val body ->
      NeutralExpr (EffectBind ident l (go val) (if l == target then body else go body))
    Abs params body ->
      NeutralExpr
        ( Abs params
            (if A.any (\(Tuple _ l) -> l == target) (NEA.toArray params) then body else go body)
        )
    UncurriedAbs params body ->
      NeutralExpr
        ( UncurriedAbs params
            (if A.any (\(Tuple _ l) -> l == target) params then body else go body)
        )
    UncurriedEffectAbs params body ->
      NeutralExpr
        ( UncurriedEffectAbs params
            (if A.any (\(Tuple _ l) -> l == target) params then body else go body)
        )
    LetRec l binds body ->
      if l == target then NeutralExpr (LetRec l binds body)
      else NeutralExpr (LetRec l (map (\(Tuple id v) -> Tuple id (go v)) binds) (go body))
    other -> NeutralExpr (map go other)

isDirectWorkerCallTo :: Boolean -> Level -> Int -> NeutralExpr -> Boolean
isDirectWorkerCallTo false target arity expr = isDirectCallTo target arity expr
isDirectWorkerCallTo true target arity expr = case peel expr of
  UncurriedApp fn args -> case peel fn of
    Local _ l | l == target && A.length args == arity -> true
    _ -> false
  _ -> false

isDirectCallTo :: Level -> Int -> NeutralExpr -> Boolean
isDirectCallTo target arity expr =
  let
    Tuple head allArgs = collectFlatApps expr
  in
    case peel head of
      Local _ l | l == target && A.length allArgs == arity -> true
      _ -> false

isImmediateSingleUseTco :: Level -> Int -> NeutralExpr -> NeutralExpr -> Boolean
isImmediateSingleUseTco target arity goBody recBody =
  isDirectCallTo target arity recBody
    && countLevel target recBody == 1
    && allCallsInTailPos target arity goBody

allCallsInTailPos :: Level -> Int -> NeutralExpr -> Boolean
allCallsInTailPos target arity = go
  where
  go expr = case peel expr of
    App _ _ ->
      let
        Tuple head allArgs = collectFlatApps expr
      in
        case peel head of
          Local _ l
            | l == target
            , A.length allArgs == arity ->
                all (\a -> countLevel target a == 0) allArgs
          _ -> countLevel target expr == 0
    Let _ l val body ->
      countLevel target val == 0 && (l == target || go body)
    Branch pairs def ->
      all (\(Pair c b) -> countLevel target c == 0 && go b) (NEA.toArray pairs) && go def
    _ -> countLevel target expr == 0

allUncurriedCallsSaturated :: Level -> Int -> NeutralExpr -> Boolean
allUncurriedCallsSaturated target arity = go
  where
  go (NeutralExpr syntax) = case syntax of
    Local _ l -> l /= target
    UncurriedApp fn args ->
      case peel fn of
        Local _ l | l == target ->
          A.length args == arity && all go args
        _ -> go fn && all go args
    Let _ l val body -> go val && (l == target || go body)
    EffectBind _ l val body -> go val && (l == target || go body)
    Abs params body ->
      A.any (\(Tuple _ l) -> l == target) (NEA.toArray params) || go body
    UncurriedAbs params body ->
      A.any (\(Tuple _ l) -> l == target) params || go body
    UncurriedEffectAbs params body ->
      A.any (\(Tuple _ l) -> l == target) params || go body
    LetRec l binds body ->
      l == target || (all (\(Tuple _ v) -> go v) (NEA.toArray binds) && go body)
    other -> foldl (\acc child -> acc && go child) true other

allCallsSaturated :: Level -> Int -> NeutralExpr -> Boolean
allCallsSaturated target arity = go
  where
  go expr@(NeutralExpr syntax) = case syntax of
    Local _ l -> l /= target
    App _ _ ->
      let
        Tuple head allArgs = collectFlatApps expr
      in
        case peel head of
          Local _ l | l == target ->
            A.length allArgs == arity && all go allArgs
          _ -> go head && all go allArgs
    Let _ l val body -> go val && (l == target || go body)
    EffectBind _ l val body -> go val && (l == target || go body)
    Abs params body ->
      A.any (\(Tuple _ l) -> l == target) (NEA.toArray params) || go body
    UncurriedAbs params body ->
      A.any (\(Tuple _ l) -> l == target) params || go body
    UncurriedEffectAbs params body ->
      A.any (\(Tuple _ l) -> l == target) params || go body
    LetRec l binds body ->
      l == target || (all (\(Tuple _ v) -> go v) (NEA.toArray binds) && go body)
    other -> foldl (\acc child -> acc && go child) true other

anyCallShadows :: Level -> Set Level -> NeutralExpr -> Boolean
anyCallShadows target fvLevels = go false
  where
  go shadowed (NeutralExpr syntax) = case syntax of
    Local _ l -> shadowed && l == target
    Let _ l val body ->
      go shadowed val
        || (l /= target && go (shadowed || Set.member l fvLevels) body)
    EffectBind _ l val body ->
      go shadowed val
        || (l /= target && go (shadowed || Set.member l fvLevels) body)
    Abs params body ->
      let
        ps = NEA.toArray params
      in
        not (A.any (\(Tuple _ l) -> l == target) ps)
          && go (shadowed || A.any (\(Tuple _ l) -> Set.member l fvLevels) ps) body
    UncurriedAbs params body ->
      not (A.any (\(Tuple _ l) -> l == target) params)
        && go (shadowed || A.any (\(Tuple _ l) -> Set.member l fvLevels) params) body
    UncurriedEffectAbs params body ->
      not (A.any (\(Tuple _ l) -> l == target) params)
        && go (shadowed || A.any (\(Tuple _ l) -> Set.member l fvLevels) params) body
    LetRec l binds body ->
      if l == target then false
      else
        let
          sh' = shadowed || Set.member l fvLevels
        in
          any (\(Tuple _ v) -> go sh' v) (NEA.toArray binds) || go sh' body
    other -> foldl (\acc child -> acc || go shadowed child) false other

rewriteSaturatedUncurriedCalls
  :: Level
  -> Int
  -> NeutralExpr
  -> Array NeutralExpr
  -> NeutralExpr
  -> NeutralExpr
rewriteSaturatedUncurriedCalls target arity workerVar extraArgs = go
  where
  go (NeutralExpr syntax) = case syntax of
    UncurriedApp fn args ->
      case peel fn of
        Local _ l
          | l == target
          , A.length args == arity ->
              let
                args' = map go args
              in
                case NEA.fromArray (extraArgs <> args') of
                  Just neArgs -> NeutralExpr (App workerVar neArgs)
                  Nothing -> NeutralExpr (map go syntax)
        _ -> NeutralExpr (map go syntax)
    Let ident l val body ->
      NeutralExpr (Let ident l (go val) (if l == target then body else go body))
    EffectBind ident l val body ->
      NeutralExpr (EffectBind ident l (go val) (if l == target then body else go body))
    Abs params body ->
      NeutralExpr
        ( Abs params
            (if A.any (\(Tuple _ l) -> l == target) (NEA.toArray params) then body else go body)
        )
    UncurriedAbs params body ->
      NeutralExpr
        ( UncurriedAbs params
            (if A.any (\(Tuple _ l) -> l == target) params then body else go body)
        )
    UncurriedEffectAbs params body ->
      NeutralExpr
        ( UncurriedEffectAbs params
            (if A.any (\(Tuple _ l) -> l == target) params then body else go body)
        )
    LetRec l binds body ->
      if l == target then NeutralExpr (LetRec l binds body)
      else NeutralExpr (LetRec l (map (\(Tuple id v) -> Tuple id (go v)) binds) (go body))
    other -> NeutralExpr (map go other)

rewriteSaturatedCalls
  :: Level
  -> Int
  -> NeutralExpr
  -> Array NeutralExpr
  -> NeutralExpr
  -> NeutralExpr
rewriteSaturatedCalls target arity workerVar extraArgs = go
  where
  go expr@(NeutralExpr syntax) = case syntax of
    App _ _ ->
      let
        Tuple head allArgs = collectFlatApps expr
      in
        case peel head of
          Local _ l
            | l == target
            , A.length allArgs == arity ->
                let
                  args' = map go allArgs
                in
                  case NEA.fromArray (extraArgs <> args') of
                    Just neArgs -> NeutralExpr (App workerVar neArgs)
                    Nothing -> NeutralExpr (map go syntax)
          _ -> NeutralExpr (map go syntax)
    Let ident l val body ->
      NeutralExpr (Let ident l (go val) (if l == target then body else go body))
    EffectBind ident l val body ->
      NeutralExpr (EffectBind ident l (go val) (if l == target then body else go body))
    Abs params body ->
      NeutralExpr
        ( Abs params
            (if A.any (\(Tuple _ l) -> l == target) (NEA.toArray params) then body else go body)
        )
    UncurriedAbs params body ->
      NeutralExpr
        ( UncurriedAbs params
            (if A.any (\(Tuple _ l) -> l == target) params then body else go body)
        )
    UncurriedEffectAbs params body ->
      NeutralExpr
        ( UncurriedEffectAbs params
            (if A.any (\(Tuple _ l) -> l == target) params then body else go body)
        )
    LetRec l binds body ->
      if l == target then NeutralExpr (LetRec l binds body)
      else NeutralExpr (LetRec l (map (\(Tuple id v) -> Tuple id (go v)) binds) (go body))
    other -> NeutralExpr (map go other)

replaceLevelWithExpr :: Level -> NeutralExpr -> NeutralExpr -> NeutralExpr
replaceLevelWithExpr target replacement = go
  where
  go (NeutralExpr syntax) = case syntax of
    Local _ l | l == target -> replacement
    Let ident l val body ->
      NeutralExpr (Let ident l (go val) (if l == target then body else go body))
    EffectBind ident l val body ->
      NeutralExpr (EffectBind ident l (go val) (if l == target then body else go body))
    Abs params body ->
      NeutralExpr
        ( Abs params
            (if A.any (\(Tuple _ l) -> l == target) (NEA.toArray params) then body else go body)
        )
    UncurriedAbs params body ->
      NeutralExpr
        ( UncurriedAbs params
            (if A.any (\(Tuple _ l) -> l == target) params then body else go body)
        )
    UncurriedEffectAbs params body ->
      NeutralExpr
        ( UncurriedEffectAbs params
            (if A.any (\(Tuple _ l) -> l == target) params then body else go body)
        )
    LetRec l binds body ->
      if l == target then NeutralExpr (LetRec l binds body)
      else NeutralExpr (LetRec l (map (\(Tuple id v) -> Tuple id (go v)) binds) (go body))
    other -> NeutralExpr (map go other)

renameLevelWithIdent :: Level -> Maybe Ident -> Level -> NeutralExpr -> NeutralExpr
renameLevelWithIdent old newId newLvl = go
  where
  go (NeutralExpr syntax) = case syntax of
    Local _ l | l == old -> NeutralExpr (Local newId newLvl)
    Let ident l val body ->
      NeutralExpr (Let ident l (go val) (if l == old then body else go body))
    EffectBind ident l val body ->
      NeutralExpr (EffectBind ident l (go val) (if l == old then body else go body))
    Abs params body ->
      NeutralExpr
        ( Abs params
            (if A.any (\(Tuple _ l) -> l == old) (NEA.toArray params) then body else go body)
        )
    UncurriedAbs params body ->
      NeutralExpr
        ( UncurriedAbs params
            (if A.any (\(Tuple _ l) -> l == old) params then body else go body)
        )
    UncurriedEffectAbs params body ->
      NeutralExpr
        ( UncurriedEffectAbs params
            (if A.any (\(Tuple _ l) -> l == old) params then body else go body)
        )
    LetRec l binds body ->
      if l == old then NeutralExpr (LetRec l binds body)
      else NeutralExpr (LetRec l (map (\(Tuple id v) -> Tuple id (go v)) binds) (go body))
    other -> NeutralExpr (map go other)

collectFreeLocals :: Set Level -> NeutralExpr -> Array Binder
collectFreeLocals initBound expr = dedupBinders (go initBound expr)
  where
  go bound (NeutralExpr syntax) = case syntax of
    Local mbId l -> if Set.member l bound then [] else [ Tuple mbId l ]
    Let _ l val body -> go bound val <> go (Set.insert l bound) body
    EffectBind _ l val body -> go bound val <> go (Set.insert l bound) body
    Abs params body ->
      let
        bound' = foldl (\s (Tuple _ l) -> Set.insert l s) bound (NEA.toArray params)
      in
        go bound' body
    UncurriedAbs params body ->
      let
        bound' = foldl (\s (Tuple _ l) -> Set.insert l s) bound params
      in
        go bound' body
    UncurriedEffectAbs params body ->
      let
        bound' = foldl (\s (Tuple _ l) -> Set.insert l s) bound params
      in
        go bound' body
    LetRec l binds body ->
      let
        bound' = Set.insert l bound
      in
        A.concatMap (\(Tuple _ v) -> go bound' v) (NEA.toArray binds) <> go bound' body
    other -> foldl (\acc child -> acc <> go bound child) [] other

countLevel :: Level -> NeutralExpr -> Int
countLevel target (NeutralExpr syntax) = case syntax of
  Local _ l -> if l == target then 1 else 0
  Let _ l val body ->
    countLevel target val + (if l == target then 0 else countLevel target body)
  EffectBind _ l val body ->
    countLevel target val + (if l == target then 0 else countLevel target body)
  Abs params body ->
    if A.any (\(Tuple _ l) -> l == target) (NEA.toArray params) then 0 else countLevel target body
  UncurriedAbs params body ->
    if A.any (\(Tuple _ l) -> l == target) params then 0 else countLevel target body
  UncurriedEffectAbs params body ->
    if A.any (\(Tuple _ l) -> l == target) params then 0 else countLevel target body
  LetRec l binds body ->
    if l == target then 0
    else foldl (\acc (Tuple _ v) -> acc + countLevel target v) 0 (NEA.toArray binds)
      + countLevel target body
  other -> foldl (\acc child -> acc + countLevel target child) 0 other

maxLevel :: NeutralExpr -> Int
maxLevel (NeutralExpr syntax) = case syntax of
  Local _ l -> unwrap l
  Let _ l val body -> max (unwrap l) (max (maxLevel val) (maxLevel body))
  EffectBind _ l val body -> max (unwrap l) (max (maxLevel val) (maxLevel body))
  Abs params body ->
    max (foldl (\m (Tuple _ l) -> max m (unwrap l)) 0 (NEA.toArray params)) (maxLevel body)
  UncurriedAbs params body ->
    max (foldl (\m (Tuple _ l) -> max m (unwrap l)) 0 params) (maxLevel body)
  UncurriedEffectAbs params body ->
    max (foldl (\m (Tuple _ l) -> max m (unwrap l)) 0 params) (maxLevel body)
  LetRec l binds body ->
    max (unwrap l)
      (max (foldl (\m (Tuple _ v) -> max m (maxLevel v)) 0 (NEA.toArray binds)) (maxLevel body))
  other -> foldl (\m child -> max m (maxLevel child)) 0 other
