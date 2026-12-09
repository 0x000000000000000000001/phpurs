-- | General typed-AST simplifications on `NeutralExpr`:
-- | 1. Immediate beta-reduction of `App (Abs ...) args` and `UncurriedApp (UncurriedAbs ...) args`.
-- | 2. Single-use `Branch` application commutation (`App (Branch ...) [arg]`), eliminating
-- |    monadic bind continuation closures (`Either`, `Maybe`, parsers, codecs).
-- | 3. Single-use `Let`-bound lambda inlining when the single occurrence is in direct call position.
-- | 4. Deforestation of primitive `Data.Ord.ord*Impl` comparisons tested only via `OpIsTag`.
-- | 5. Record literal projection & non-escaping record `Let` scalar replacement.
-- | 6. Effect monad normalizations and `Effect.Ref` / `ST.Internal.modifyImpl` lowering to `PrimEffect`.
module Phpurs.TastPass.Simplify (optimize) where

import Prelude

import Control.Monad.State (State, get, modify_, runState)
import Data.Array as A
import Data.Array.NonEmpty as NEA
import Data.Foldable (foldl, foldr)
import Data.Map (Map)
import Data.Map as Map
import Data.Maybe (Maybe(..))
import Data.Newtype (unwrap)
import Data.Set (Set)
import Data.Set as Set
import Data.String.CodeUnits as SCU
import Data.Traversable (traverse)
import Data.Tuple (Tuple(..))
import Phpurs.Budget as Budget
import PureScript.Backend.Optimizer.Convert (BackendModule)
import PureScript.Backend.Optimizer.CoreFn
  ( Ident(..)
  , Literal(..)
  , ModuleName(..)
  , Prop(..)
  , Qualified(..)
  )
import PureScript.Backend.Optimizer.Semantics (NeutralExpr(..))
import PureScript.Backend.Optimizer.Syntax
  ( BackendAccessor(..)
  , BackendEffect(..)
  , BackendOperator(..)
  , BackendOperator1(..)
  , BackendOperator2(..)
  , BackendOperatorOrd(..)
  , BackendSyntax(..)
  , Level(..)
  , Pair(..)
  )
import PureScript.Backend.Optimizer.Syntax as Syn

optimize :: BackendModule -> BackendModule
optimize mod = go 3 mod
  where
  go remaining curMod =
    let
      arities = collectLocalArities curMod
      ctx = { modName: curMod.name, localArities: arities }
      nextBindings = map
        ( \g -> g
            { bindings = map
                ( \(Tuple ident expr) -> Tuple ident
                    (flattenTopAbs (simplify ctx Budget.simplifyDepth expr))
                )
                g.bindings
            }
        )
        curMod.bindings
      nextMod = curMod { bindings = nextBindings }
      nextArities = collectLocalArities nextMod
    in
      if remaining <= 1 || nextArities == arities then nextMod
      else go (remaining - 1) nextMod

type SimplifyCtx =
  { modName :: ModuleName
  , localArities :: Map Ident Int
  }

collectLocalArities :: BackendModule -> Map Ident Int
collectLocalArities mod =
  foldl
    ( \acc g ->
        foldl
          ( \m (Tuple ident expr) -> case peel expr of
              Abs params _ -> Map.insert ident (A.length (NEA.toArray params)) m
              _ -> m
          )
          acc
          g.bindings
    )
    Map.empty
    mod.bindings

-- | Flatten nested `Abs` only at top-level binding boundaries (e.g. after
-- | `LetRecLift` lifts an intermediate `LetRec` out of `\x -> let rec ... in \y z -> ...`).
-- | Avoids merging inner callbacks whose declared arity is matched by `ArrayLoops`
-- | or `tryLowerCompose`, or whose partial-application call depth would double.
flattenTopAbs :: NeutralExpr -> NeutralExpr
flattenTopAbs (NeutralExpr syntax) = case syntax of
  Typed ty inner -> NeutralExpr (Typed ty (flattenTopAbs inner))
  Syn.TypeApp inner ty -> NeutralExpr (Syn.TypeApp (flattenTopAbs inner) ty)
  Abs ps body -> case peel body of
    Abs qs innerBody ->
      let
        psArr = NEA.toArray ps
        qsArr = NEA.toArray qs
        pLvls = Set.fromFoldable (map (\(Tuple _ l) -> l) psArr)
      in
        if A.all (\(Tuple _ l) -> not (Set.member l pLvls)) qsArr then
          case NEA.fromArray (psArr <> qsArr) of
            Just merged -> flattenTopAbs (NeutralExpr (Abs merged innerBody))
            Nothing -> NeutralExpr (Abs ps body)
        else NeutralExpr (Abs ps body)
    _ -> NeutralExpr (Abs ps body)
  other -> NeutralExpr other

type LetFrame = { ident :: Maybe Ident, level :: Level, value :: NeutralExpr }

data BranchTarget
  = BranchFail NeutralExpr
  | BranchLam (Array LetFrame) (Tuple (Maybe Ident) Level) (Array (Tuple (Maybe Ident) Level))
      NeutralExpr

simplify :: SimplifyCtx -> Int -> NeutralExpr -> NeutralExpr
simplify ctx fuel (NeutralExpr syntax) =
  let
    descended = NeutralExpr (map (simplify ctx fuel) syntax)
  in
    if fuel <= 0 then descended else step ctx fuel descended

step :: SimplifyCtx -> Int -> NeutralExpr -> NeutralExpr
step _ fuel expr | fuel <= 0 = expr
step ctx fuel expr@(NeutralExpr syntax) = case syntax of
  App fn args ->
    case tryLowerEffectRef expr of
      Just lowered -> simplify ctx (fuel - 1) lowered
      Nothing -> case tryLowerForceDefer expr of
        Just forced -> simplify ctx (fuel - 1) forced
        Nothing -> case tryLowerConst expr of
          Just reducedConst -> simplify ctx (fuel - 1) reducedConst
          Nothing -> case tryLowerCompose expr of
            Just composed -> simplify ctx (fuel - 1) composed
            Nothing -> case tryEtaExpandFoldCallback expr of
              Just etaExpanded -> simplify ctx (fuel - 1) etaExpanded
              Nothing -> case betaReduceApp fn (NEA.toArray args) of
                Just reduced -> simplify ctx (fuel - 1) reduced
                Nothing -> case flattenKnownPartialApp ctx fn args of
                  Just flattened -> simplify ctx (fuel - 1) flattened
                  Nothing -> case liftLetOutOfApp fn args of
                    Just lifted -> simplify ctx (fuel - 1) lifted
                    Nothing -> case commuteBranchApp fn (NEA.toArray args) of
                      Just commuted -> simplify ctx (fuel - 1) commuted
                      Nothing -> expr

  UncurriedApp fn args ->
    case tryLowerEffectRef expr of
      Just lowered -> simplify ctx (fuel - 1) lowered
      Nothing -> case peel fn of
        UncurriedAbs params body | A.length params == A.length args ->
          simplify ctx (fuel - 1) (wrapLets (A.zip params args) body)
        _ -> expr

  Accessor target (GetProp prop) ->
    case tryProjectLitRecord target prop of
      Just projected -> simplify ctx (fuel - 1) projected
      Nothing -> expr

  Accessor target (GetCtorField _ _ _ _ _ idx) ->
    case tryProjectCtorField target idx of
      Just projected -> simplify ctx (fuel - 1) projected
      Nothing -> expr

  CtorSaturated (Qualified (Just (ModuleName "Data.Tuple")) (Ident "Tuple")) _ _ _
    [ Tuple _ f0, Tuple _ f1 ]
    | Accessor s0 (GetCtorField _ _ _ _ _ 0) <- peel f0
    , Accessor s1 (GetCtorField _ _ _ _ _ 1) <- peel f1
    , samePurePath s0 s1 -> s0

  Let ident lvl val body ->
    if isLocalLevel lvl body then
      simplify ctx (fuel - 1) val
    else if countLevel lvl body == 0 && isCheapPure val then
      simplify ctx (fuel - 1) body
    else case peel val of
      Let id2 l2 v1 v2 | l2 == lvl || not (Set.member l2 (freeLevels body)) ->
        let
          Tuple l2' v2' =
            if l2 == lvl then
              let
                fresh = Level (max (maxLevel val) (maxLevel body) + 1)
              in
                Tuple fresh (renameLevel l2 fresh v2)
            else Tuple l2 v2
        in
          simplify ctx (fuel - 1)
            (NeutralExpr (Let id2 l2' v1 (NeutralExpr (Let ident lvl v2' body))))
      _ -> case peel body of
        EffectBind id2 l2 target innerBody
          | isLocalLevel lvl target && countLevel lvl innerBody == 0 ->
              simplify ctx (fuel - 1) (NeutralExpr (EffectBind id2 l2 val innerBody))
        EffectDefer deferred
          | isNeutralEffectNode val
          , EffectBind id2 l2 target innerBody <- peel deferred
          , isLocalLevel lvl target && countLevel lvl innerBody == 0 ->
              simplify ctx (fuel - 1)
                (NeutralExpr (EffectDefer (NeutralExpr (EffectBind id2 l2 val innerBody))))
        _ -> case tryElimRecordLet lvl val body of
          Just elim -> simplify ctx (fuel - 1) elim
          Nothing -> case tryElimCtorLet lvl val body of
            Just elimCtor -> simplify ctx (fuel - 1) elimCtor
            Nothing -> case tryDeforestOrdLet lvl val body of
              Just deforested -> simplify ctx (fuel - 1) deforested
              Nothing -> case tryInlineConstLet lvl val body of
                Just inlinedConst -> simplify ctx (fuel - 1) inlinedConst
                Nothing -> case tryInlinePgFailLet lvl val body of
                  Just inlinedPg -> simplify ctx (fuel - 1) inlinedPg
                  Nothing -> case tryInlinePartialLocalApp ctx lvl val body of
                    Just inlinedPartial -> simplify ctx (fuel - 1) inlinedPartial
                    Nothing -> case tryFuseLazyLet lvl val body of
                      Just fusedLazy -> simplify ctx (fuel - 1) fusedLazy
                      Nothing -> case tryInlineSingleCallLet lvl val body of
                        Just inlined -> simplify ctx (fuel - 1) inlined
                        Nothing -> case tryCommuteLetBranch ident lvl val body of
                          Just commuted -> simplify ctx (fuel - 1) commuted
                          Nothing -> NeutralExpr (Let ident lvl val body)

  LetRec goLvl binds recBody ->
    case tryUncurrySaturatedLetRec goLvl binds recBody of
      Just uncurried -> simplify ctx (fuel - 1) uncurried
      Nothing -> expr

  EffectBind ident lvl val body ->
    case peel val of
      EffectBind id2 l2 m k | l2 == lvl || not (Set.member l2 (freeLevels body)) ->
        let
          Tuple l2' k' =
            if l2 == lvl then
              let
                fresh = Level (max (maxLevel val) (maxLevel body) + 1)
              in
                Tuple fresh (renameLevel l2 fresh k)
            else Tuple l2 k
        in
          simplify ctx (fuel - 1)
            (NeutralExpr (EffectBind id2 l2' m (NeutralExpr (EffectBind ident lvl k' body))))
      Let id2 l2 v m
        | isNeutralEffectNode m && (l2 == lvl || not (Set.member l2 (freeLevels body))) ->
            let
              Tuple l2' m' =
                if l2 == lvl then
                  let
                    fresh = Level (max (maxLevel val) (maxLevel body) + 1)
                  in
                    Tuple fresh (renameLevel l2 fresh m)
                else Tuple l2 m
            in
              simplify ctx (fuel - 1)
                (NeutralExpr (Let id2 l2' v (NeutralExpr (EffectBind ident lvl m' body))))
      EffectPure v | isNeutralEffectNode body ->
        simplify ctx (fuel - 1) (NeutralExpr (Let ident lvl v body))
      _ -> expr

  Branch pairs def ->
    case NEA.toArray pairs of
      [ Pair cond thenExpr ]
        | PrimOp (Op1 (OpIsTag tag) subj) <- peel cond
        , Local _ l1 <- peel subj
        , Local _ l2 <- peel def
        , l1 == l2
        , CtorSaturated ctorMod _ _ ctorName [] <- peel thenExpr
        , ctorMod == tag || unwrap ctorName == unwrap (extractQualIdent tag) ->
            def
      pairsArr ->
        case simplifyIdentityBranchRewraps pairsArr of
          Just pairsArr' -> case NEA.fromArray pairsArr' of
            Just nePairs -> simplify ctx (fuel - 1) (NeutralExpr (Branch nePairs def))
            Nothing -> expr
          Nothing -> expr

  PrimOp (Op1 (OpIsTag tag) arg) ->
    case ordTagOf tag, matchOrdImpl arg of
      Just cmpOp, Just { op, left, right } ->
        NeutralExpr (PrimOp (Op2 (op cmpOp) left right))
      _, _ -> expr

  PrimOp (Op2 (OpIntOrd cmpOp) left right) ->
    case simplifyStringLenZeroCmp cmpOp left right of
      Just simplified -> simplified
      Nothing -> expr

  Abs params body
    | [ Tuple _ pLvl ] <- NEA.toArray params
    , App fn args <- peel body
    , [ arg ] <- NEA.toArray args
    , Local _ aLvl <- peel arg
    , aLvl == pLvl
    , Local _ fLvl <- peel fn
    , fLvl /= pLvl -> fn

  _ -> expr

peel :: NeutralExpr -> BackendSyntax NeutralExpr
peel (NeutralExpr (Typed _ inner)) = peel inner
peel (NeutralExpr (Syn.TypeApp inner _)) = peel inner
peel (NeutralExpr s) = s

wrapLets :: Array (Tuple (Tuple (Maybe Ident) Level) NeutralExpr) -> NeutralExpr -> NeutralExpr
wrapLets bindings body =
  foldr (\(Tuple (Tuple mbId lvl) arg) acc -> NeutralExpr (Let mbId lvl arg acc)) body bindings

rewrapLetFrames :: Array LetFrame -> NeutralExpr -> NeutralExpr
rewrapLetFrames frames body =
  foldr (\f acc -> NeutralExpr (Let f.ident f.level f.value acc)) body frames

simplifyStringLenZeroCmp :: BackendOperatorOrd -> NeutralExpr -> NeutralExpr -> Maybe NeutralExpr
simplifyStringLenZeroCmp cmpOp left right =
  case matchStringLen left, isZeroLit right of
    Just s, true -> case cmpOp of
      OpEq -> Just (strCmp OpEq s)
      OpLte -> Just (strCmp OpEq s)
      OpNotEq -> Just (strCmp OpNotEq s)
      OpGt -> Just (strCmp OpNotEq s)
      _ -> Nothing
    _, _ -> case isZeroLit left, matchStringLen right of
      true, Just s -> case cmpOp of
        OpEq -> Just (strCmp OpEq s)
        OpGte -> Just (strCmp OpEq s)
        OpNotEq -> Just (strCmp OpNotEq s)
        OpLt -> Just (strCmp OpNotEq s)
        _ -> Nothing
      _, _ -> Nothing
  where
  strCmp op s = NeutralExpr (PrimOp (Op2 (OpStringOrd op) s (NeutralExpr (Lit (LitString "")))))
  isZeroLit e = case peel e of
    Lit (LitInt 0) -> true
    _ -> false
  matchStringLen e = case peel e of
    App fn args
      | [ s ] <- NEA.toArray args -> case peel fn of
          Var (Qualified (Just (ModuleName m)) (Ident "length"))
            | m == "Data.String.CodeUnits" || m == "Data.String.CodePoints" -> Just s
          _ -> Nothing
    _ -> Nothing

tryLowerForceDefer :: NeutralExpr -> Maybe NeutralExpr
tryLowerForceDefer expr =
  let
    Tuple head allArgs = collectFlatApps expr
  in
    case peel head, A.uncons allArgs of
      Var (Qualified (Just (ModuleName "Data.Lazy")) (Ident "force")),
      Just { head: lzArg, tail: restArgs } ->
        let
          Tuple frames innerLz = extractLetFrames lzArg
          Tuple lzHead lzArgs = collectFlatApps innerLz
        in
          case peel lzHead, lzArgs of
            Var (Qualified (Just (ModuleName "Data.Lazy")) (Ident "defer")), [ thunk ] ->
              case peel thunk of
                Abs params body | [ Tuple mbId pLvl ] <- NEA.toArray params ->
                  let
                    forced =
                      if countLevel pLvl body == 0 then body
                      else NeutralExpr
                        ( Let mbId pLvl
                            ( NeutralExpr
                                (Var (Qualified (Just (ModuleName "Data.Unit")) (Ident "unit")))
                            )
                            body
                        )
                    restFvs = foldl (\s a -> Set.union s (freeLevels a)) Set.empty restArgs
                    frameSafe = A.all (\f -> not (Set.member f.level restFvs)) frames
                  in
                    if not frameSafe then Nothing
                    else
                      let
                        applied = case NEA.fromArray restArgs of
                          Just neRest -> NeutralExpr (App forced neRest)
                          Nothing -> forced
                      in
                        Just (rewrapLetFrames frames applied)
                _ -> Nothing
            _, _ -> Nothing
      _, _ -> Nothing
  where
  extractLetFrames e = case peel e of
    Let ident lvl val body ->
      let
        Tuple rest inner = extractLetFrames body
      in
        Tuple (A.cons { ident, level: lvl, value: val } rest) inner
    _ -> Tuple [] e

liftLetOutOfApp :: NeutralExpr -> NEA.NonEmptyArray NeutralExpr -> Maybe NeutralExpr
liftLetOutOfApp fn args = case peel fn of
  Let ident lvl val inner ->
    let
      argsFvs = foldl (\s a -> Set.union s (freeLevels a)) Set.empty (NEA.toArray args)
    in
      if Set.member lvl argsFvs then Nothing
      else Just (NeutralExpr (Let ident lvl val (NeutralExpr (App inner args))))
  _ -> Nothing

extractQualIdent :: Qualified Ident -> Ident
extractQualIdent (Qualified _ i) = i

tryLowerConst :: NeutralExpr -> Maybe NeutralExpr
tryLowerConst expr =
  let
    Tuple head allArgs = collectFlatApps expr
  in
    case peel head of
      Var (Qualified (Just (ModuleName "Data.Function")) (Ident "const")) ->
        case A.index allArgs 0, A.index allArgs 1 of
          Just a, Just b ->
            let
              core = case NEA.fromArray (A.drop 2 allArgs) of
                Just rest -> NeutralExpr (App a rest)
                Nothing -> a
            in
              if isCheapPure b then Just core
              else Just (NeutralExpr (Let Nothing (Level (maxLevel expr + 1)) b core))
          Just a, Nothing ->
            let
              Tuple frames inner = extractCheapConstLetFrames a
            in
              if isImmediateConstArg inner then
                let
                  uLvl = Level (maxLevel expr + 1)
                in
                  Just
                    ( rewrapLetFrames frames
                        ( NeutralExpr
                            (Abs (NEA.singleton (Tuple (Just (Ident "__const_u")) uLvl)) inner)
                        )
                    )
              else Nothing
          _, _ -> Nothing
      _ -> Nothing
  where
  extractCheapConstLetFrames e = case peel e of
    Let ident lvl val body | isCheapConstVal val ->
      let
        Tuple rest inner = extractCheapConstLetFrames body
      in
        Tuple (A.cons { ident, level: lvl, value: val } rest) inner
    _ -> Tuple [] e

  isCheapConstVal e = case peel e of
    Local _ _ -> true
    Lit _ -> true
    Var (Qualified (Just (ModuleName "Data.Unit")) (Ident "unit")) -> true
    Accessor t (GetCtorField _ _ _ _ _ _) -> case peel t of
      Local _ _ -> true
      _ -> false
    _ -> false

  isImmediateConstArg e = case peel e of
    Abs _ _ -> true
    Local _ _ -> true
    Var _ -> true
    Lit _ -> true
    _ -> false

tryLowerCompose :: NeutralExpr -> Maybe NeutralExpr
tryLowerCompose expr =
  let
    Tuple head allArgs = collectFlatApps expr
  in
    case peel head of
      Var (Qualified (Just (ModuleName "Control.Semigroupoid")) (Ident "composeImpl")) ->
        case A.length allArgs of
          n | n >= 3, [ f, g, x ] <- A.take 3 allArgs ->
            let
              inner = NeutralExpr (App g (NEA.singleton x))
              applied = NeutralExpr (App f (NEA.singleton inner))
            in
              case NEA.fromArray (A.drop 3 allArgs) of
                Just rest -> Just (NeutralExpr (App applied rest))
                Nothing -> Just applied
          2 | [ f, g ] <- allArgs ->
            if isIdentityAbs f then Just g
            else if isIdentityAbs g then Just f
            else case peel f of
              Abs params fBody | [ Tuple mbP pLvl ] <- NEA.toArray params ->
                let
                  xLvl = Level (max (maxLevel f) (maxLevel g) + 1)
                  xBinder = Tuple (Just (Ident "__cmp_x")) xLvl
                  xRef = NeutralExpr (Local (Just (Ident "__cmp_x")) xLvl)
                in
                  if isImmediateValue g then
                    Just
                      ( NeutralExpr
                          ( Abs (NEA.singleton xBinder)
                              ( NeutralExpr
                                  (Let mbP pLvl (NeutralExpr (App g (NEA.singleton xRef))) fBody)
                              )
                          )
                      )
                  else
                    let
                      gLvl = Level (unwrap xLvl + 1)
                      gRef = NeutralExpr (Local (Just (Ident "__cmp_g")) gLvl)
                    in
                      Just
                        ( NeutralExpr
                            ( Let (Just (Ident "__cmp_g")) gLvl g
                                ( NeutralExpr
                                    ( Abs (NEA.singleton xBinder)
                                        ( NeutralExpr
                                            ( Let mbP pLvl
                                                (NeutralExpr (App gRef (NEA.singleton xRef)))
                                                fBody
                                            )
                                        )
                                    )
                                )
                            )
                        )
              _ | isSimpleCallee f && isSimpleCallee g ->
                let
                  xLvl = Level (max (maxLevel f) (maxLevel g) + 1)
                  xBinder = Tuple (Just (Ident "__cmp_x")) xLvl
                  xRef = NeutralExpr (Local (Just (Ident "__cmp_x")) xLvl)
                in
                  Just
                    ( NeutralExpr
                        ( Abs (NEA.singleton xBinder)
                            ( NeutralExpr
                                (App f (NEA.singleton (NeutralExpr (App g (NEA.singleton xRef)))))
                            )
                        )
                    )
              _ ->
                let
                  Tuple fHead fArgs = collectFlatApps f
                in
                  if not (A.null fArgs) && A.length fArgs <= 4 && isPureCtorHead fHead fArgs then
                    let
                      base0 = max (maxLevel f) (maxLevel g) + 1
                      bindArg acc arg =
                        if isSimpleCallee arg || isCheapLit arg then
                          { next: acc.next, frames: acc.frames, refs: A.snoc acc.refs arg }
                        else
                          let
                            lvl = Level acc.next
                            id = Just (Ident ("__cmp_a" <> show (A.length acc.frames)))
                          in
                            { next: acc.next + 1
                            , frames: A.snoc acc.frames { ident: id, level: lvl, value: arg }
                            , refs: A.snoc acc.refs (NeutralExpr (Local id lvl))
                            }
                      boundArgs = foldl bindArg { next: base0, frames: [], refs: [] } fArgs
                      gBound =
                        if isSimpleCallee g then
                          { next: boundArgs.next, frames: boundArgs.frames, ref: g }
                        else
                          let
                            gLvl = Level boundArgs.next
                            gId = Just (Ident "__cmp_g")
                          in
                            { next: boundArgs.next + 1
                            , frames: A.snoc boundArgs.frames { ident: gId, level: gLvl, value: g }
                            , ref: NeutralExpr (Local gId gLvl)
                            }
                      xLvl = Level gBound.next
                      xBinder = Tuple (Just (Ident "__cmp_x")) xLvl
                      xRef = NeutralExpr (Local (Just (Ident "__cmp_x")) xLvl)
                      innerCall = NeutralExpr (App gBound.ref (NEA.singleton xRef))
                    in
                      case NEA.fromArray (A.snoc boundArgs.refs innerCall) of
                        Just fullArgs ->
                          let
                            lam = NeutralExpr
                              (Abs (NEA.singleton xBinder) (NeutralExpr (App fHead fullArgs)))
                          in
                            Just (rewrapLetFrames gBound.frames lam)
                        Nothing -> Nothing
                  else Nothing
          _ -> Nothing
      _ -> Nothing
  where
  isIdentityAbs e = case peel e of
    Abs params body
      | [ Tuple _ pLvl ] <- NEA.toArray params
      , Local _ bLvl <- peel body
      , bLvl == pLvl -> true
    _ -> false

  isSimpleCallee e = case peel e of
    Local _ _ -> true
    Var _ -> true
    Abs params _ | A.length (NEA.toArray params) == 1 -> true
    _ -> false

  isCheapLit e = case peel e of
    Lit (LitInt _) -> true
    Lit (LitNumber _) -> true
    Lit (LitString _) -> true
    Lit (LitChar _) -> true
    Lit (LitBoolean _) -> true
    _ -> false

  isPureCtorHead h args = case peel h of
    CtorDef _ _ _ fields -> A.length fields > A.length args
    Var (Qualified (Just _) (Ident name)) -> case SCU.charAt 0 name of
      Just c -> c >= 'A' && c <= 'Z'
      Nothing -> false
    _ -> false

  isImmediateValue e = case peel e of
    Local _ _ -> true
    Var _ -> true
    Abs _ _ -> true
    UncurriedAbs _ _ -> true
    CtorDef _ _ _ _ -> true
    _ -> false

collectFlatApps :: NeutralExpr -> Tuple NeutralExpr (Array NeutralExpr)
collectFlatApps e = case peel e of
  App fn args ->
    let
      Tuple h earlier = collectFlatApps fn
    in
      Tuple h (earlier <> NEA.toArray args)
  _ -> Tuple e []

-- | Eta-expand a 1-arg partial-application or `composeImpl` callback passed to
-- | `Data.Foldable.foldlArray`/`foldrArray` so beta-reduction exposes a direct
-- | 2-arg lambda and unlocks `ArrayLoops` fusion.
tryEtaExpandFoldCallback :: NeutralExpr -> Maybe NeutralExpr
tryEtaExpandFoldCallback expr =
  let
    Tuple head allArgs = collectFlatApps expr
  in
    case peel head, allArgs of
      Var (Qualified (Just (ModuleName "Data.Foldable")) (Ident name)), [ cb, initVal, arr ]
        | name == "foldlArray" || name == "foldrArray"
        , isExpandableBinaryCallback cb ->
            let
              base = maxLevel expr + 1
              l1 = Level base
              l2 = Level (base + 1)
              b1 = Tuple (Just (Ident "__cb_a")) l1
              b2 = Tuple (Just (Ident "__cb_b")) l2
              r1 = NeutralExpr (Local (Just (Ident "__cb_a")) l1)
              r2 = NeutralExpr (Local (Just (Ident "__cb_b")) l2)
              expanded = NeutralExpr
                ( Abs (NEA.cons' b1 [ b2 ])
                    (NeutralExpr (App cb (NEA.cons' r1 [ r2 ])))
                )
            in
              Just (NeutralExpr (App head (NEA.cons' expanded [ initVal, arr ])))
      _, _ -> Nothing
  where
  isExpandableBinaryCallback cb = case peel cb of
    App fn args -> case peel fn of
      Var (Qualified (Just (ModuleName "Control.Semigroupoid")) (Ident "composeImpl")) ->
        A.length (NEA.toArray args) == 2
      _ -> false
    Abs params body
      | [ _ ] <- NEA.toArray params -> case peel body of
          App fn _ -> case peel fn of
            Var _ -> true
            CtorDef _ _ _ _ -> true
            _ -> false
          _ -> false
    _ -> false

-- | Inline `let x = Data.Function.const val in body` when every use of `x` is
-- | a saturated call `x arg [rest...]` and either `x` is used once or `val` is cheap/pure.
tryInlineConstLet :: Level -> NeutralExpr -> NeutralExpr -> Maybe NeutralExpr
tryInlineConstLet lvl val body =
  let
    Tuple head args = collectFlatApps val
  in
    case peel head, args of
      Var (Qualified (Just (ModuleName "Data.Function")) (Ident "const")), [ a ] ->
        let
          uses = countLevel lvl body
          aFvs = freeLevels a
        in
          if uses == 0 then Nothing
          else if uses > 1 && not (isCheapPure a) then Nothing
          else if not (allUsesAreSaturatedCalls lvl 1 aFvs body) then Nothing
          else Just (replaceConstCalls lvl a (max (maxLevel val) (maxLevel body) + 1) body)
      _, _ -> Nothing
  where
  replaceConstCalls target aVal nextBase = go
    where
    go (NeutralExpr syntax) = case syntax of
      App fn callArgs
        | Local _ l <- peel fn
        , l == target
        , Just { head: firstArg, tail: restArgs } <- A.uncons (NEA.toArray callArgs) ->
            let
              firstArg' = go firstArg
              restArgs' = map go restArgs
              core = case NEA.fromArray restArgs' of
                Just neRest -> NeutralExpr (App aVal neRest)
                Nothing -> aVal
            in
              if isCheapPure firstArg' then core
              else NeutralExpr (Let Nothing (Level nextBase) firstArg' core)
      Let ident l v b ->
        NeutralExpr (Let ident l (go v) (if l == target then b else go b))
      EffectBind ident l v b ->
        NeutralExpr (EffectBind ident l (go v) (if l == target then b else go b))
      Abs params b ->
        NeutralExpr
          ( Abs params
              (if A.any (\(Tuple _ l) -> l == target) (NEA.toArray params) then b else go b)
          )
      UncurriedAbs params b ->
        NeutralExpr
          (UncurriedAbs params (if A.any (\(Tuple _ l) -> l == target) params then b else go b))
      UncurriedEffectAbs params b ->
        NeutralExpr
          ( UncurriedEffectAbs params
              (if A.any (\(Tuple _ l) -> l == target) params then b else go b)
          )
      LetRec l binds b ->
        if l == target then NeutralExpr (LetRec l binds b)
        else NeutralExpr (LetRec l (map (\(Tuple id v) -> Tuple id (go v)) binds) (go b))
      other -> NeutralExpr (map go other)

-- | Elide pattern-guard failure thunks `let $pgfail = \_ -> failBody in body`
-- | when `$pgfail` ignores its argument, every use is a saturated call with a
-- | cheap pure argument, and `failBody` is small (or used once). Eliminates
-- | per-iteration closure allocation and unlocks TCO in guard fallback branches.
tryInlinePgFailLet :: Level -> NeutralExpr -> NeutralExpr -> Maybe NeutralExpr
tryInlinePgFailLet lvl val body = case peel val of
  Abs params failBody
    | [ Tuple _ paramLvl ] <- NEA.toArray params
    , countLevel paramLvl failBody == 0 ->
        let
          uses = countLevel lvl body
          failFvs = freeLevels failBody
        in
          if uses == 0 then Nothing
          else if uses > 1 && (uses > 3 || exprSize failBody > 45) then Nothing
          else if not (allUsesAreCheapUnaryCalls lvl failFvs body) then Nothing
          else Just (inlineCalls lvl failBody (max (maxLevel val) (maxLevel body) + 1) body)
  _ -> Nothing
  where
  allUsesAreCheapUnaryCalls target repFvs = go false
    where
    go shadowed (NeutralExpr syntax) = case syntax of
      Local _ l -> l /= target
      App fn callArgs
        | Local _ l <- peel fn
        , l == target ->
            case NEA.toArray callArgs of
              [ arg ] -> not shadowed && isCheapPure arg && go shadowed arg
              _ -> false
      Let _ l v b ->
        go shadowed v && (l == target || go (shadowed || Set.member l repFvs) b)
      EffectBind _ l v b ->
        go shadowed v && (l == target || go (shadowed || Set.member l repFvs) b)
      Abs params b ->
        let
          ps = NEA.toArray params
        in
          A.any (\(Tuple _ l) -> l == target) ps
            || go (shadowed || A.any (\(Tuple _ l) -> Set.member l repFvs) ps) b
      UncurriedAbs params b ->
        A.any (\(Tuple _ l) -> l == target) params
          || go (shadowed || A.any (\(Tuple _ l) -> Set.member l repFvs) params) b
      UncurriedEffectAbs params b ->
        A.any (\(Tuple _ l) -> l == target) params
          || go (shadowed || A.any (\(Tuple _ l) -> Set.member l repFvs) params) b
      LetRec l binds b ->
        if l == target then true
        else
          let
            sh' = shadowed || Set.member l repFvs
          in
            A.all (\(Tuple _ v) -> go sh' v) (NEA.toArray binds) && go sh' b
      other -> foldl (\acc child -> acc && go shadowed child) true other

  inlineCalls target failBody startBase e =
    case runState (go e) startBase of
      Tuple res _ -> res
    where
    go :: NeutralExpr -> State Int NeutralExpr
    go (NeutralExpr syntax) = case syntax of
      App fn callArgs
        | Local _ l <- peel fn
        , l == target
        , [ _ ] <- NEA.toArray callArgs -> freshenBindersM failBody
      Let ident l v b -> do
        v' <- go v
        b' <- if l == target then pure b else go b
        pure (NeutralExpr (Let ident l v' b'))
      EffectBind ident l v b -> do
        v' <- go v
        b' <- if l == target then pure b else go b
        pure (NeutralExpr (EffectBind ident l v' b'))
      Abs params b ->
        if A.any (\(Tuple _ l) -> l == target) (NEA.toArray params) then
          pure (NeutralExpr (Abs params b))
        else do
          b' <- go b
          pure (NeutralExpr (Abs params b'))
      UncurriedAbs params b ->
        if A.any (\(Tuple _ l) -> l == target) params then
          pure (NeutralExpr (UncurriedAbs params b))
        else do
          b' <- go b
          pure (NeutralExpr (UncurriedAbs params b'))
      UncurriedEffectAbs params b ->
        if A.any (\(Tuple _ l) -> l == target) params then
          pure (NeutralExpr (UncurriedEffectAbs params b))
        else do
          b' <- go b
          pure (NeutralExpr (UncurriedEffectAbs params b'))
      LetRec l binds b ->
        if l == target then pure (NeutralExpr (LetRec l binds b))
        else do
          binds' <- traverse (\(Tuple id v) -> Tuple id <$> go v) binds
          b' <- go b
          pure (NeutralExpr (LetRec l binds' b'))
      other -> NeutralExpr <$> traverse go other

-- | Uncurry a singleton `LetRec` whose RHS is `\ps -> <Let frames> \qs -> inner`
-- | when every reference to the recursive binding is a direct saturated `App`
-- | with at least `|ps| + |qs|` arguments. Freshens `qs` so moving them outside
-- | the `Let` frames is capture-free while preserving exact evaluation order.
tryUncurrySaturatedLetRec
  :: Level
  -> NEA.NonEmptyArray (Tuple Ident NeutralExpr)
  -> NeutralExpr
  -> Maybe NeutralExpr
tryUncurrySaturatedLetRec goLvl binds recBody = case NEA.toArray binds of
  [ Tuple goIdent goVal ] -> case peel goVal of
    Abs ps body1 ->
      let
        Tuple frames inner = extractLets body1
      in
        case peel inner of
          Abs qs innerBody ->
            let
              psArr = NEA.toArray ps
              qsArr = NEA.toArray qs
              totalArity = A.length psArr + A.length qsArr
            in
              if
                not (A.null frames)
                  && allUsesAreSaturatedCalls goLvl totalArity Set.empty goVal
                  && allUsesAreSaturatedCalls goLvl totalArity Set.empty recBody then
                let
                  base0 = max (maxLevel goVal) (maxLevel recBody) + 1
                  freshened = foldl
                    ( \acc (Tuple mbId oldLvl) ->
                        let
                          newLvl = Level acc.next
                        in
                          { next: acc.next + 1
                          , params: A.snoc acc.params (Tuple mbId newLvl)
                          , body: renameLevel oldLvl newLvl acc.body
                          }
                    )
                    { next: base0, params: [], body: innerBody }
                    qsArr
                in
                  case NEA.fromArray (psArr <> freshened.params) of
                    Just mergedParams ->
                      let
                        newGoVal = NeutralExpr
                          (Abs mergedParams (rewrapLetFrames frames freshened.body))
                      in
                        Just
                          ( NeutralExpr
                              (LetRec goLvl (NEA.singleton (Tuple goIdent newGoVal)) recBody)
                          )
                    Nothing -> Nothing
              else Nothing
          _ -> Nothing
    _ -> Nothing
  _ -> Nothing
  where
  extractLets e = case peel e of
    Let id l v b ->
      let
        Tuple rest inn = extractLets b
      in
        Tuple (A.cons { ident: id, level: l, value: v } rest) inn
    _ -> Tuple [] e

-- | Flatten `(localFn a1..ak) b1..bm` when `localFn` is a known module-local
-- | multi-arg `Abs` with arity > k and `a1..ak` are strictly atomic and pure
-- | (so the partial application cannot diverge, throw, or allocate).
flattenKnownPartialApp
  :: SimplifyCtx -> NeutralExpr -> NEA.NonEmptyArray NeutralExpr -> Maybe NeutralExpr
flattenKnownPartialApp ctx fn args = case peel fn of
  App _ _ ->
    let
      Tuple head earlier = collectFlatApps fn
    in
      case peel head of
        Var (Qualified (Just m) ident)
          | m == ctx.modName
          , Just arity <- Map.lookup ident ctx.localArities
          , A.length earlier > 0
          , A.length earlier < arity
          , A.all isStrictAtomicPure earlier ->
              case NEA.fromArray (earlier <> NEA.toArray args) of
                Just flatArgs -> Just (NeutralExpr (App head flatArgs))
                Nothing -> Nothing
        _ -> Nothing
  _ -> Nothing

-- | Inline `let v = localFn a1..ak in body` when `localFn` is a known
-- | module-local `Abs` with arity > k, `a1..ak` are strictly atomic & pure,
-- | and every reference to `v` in `body` is a call supplying at least the
-- | remaining `arity - k` arguments (so every site becomes a saturated static
-- | call with zero closure allocation and zero duplicated work).
tryInlinePartialLocalApp
  :: SimplifyCtx -> Level -> NeutralExpr -> NeutralExpr -> Maybe NeutralExpr
tryInlinePartialLocalApp ctx lvl val body =
  let
    Tuple head partialArgs = collectFlatApps val
    k = A.length partialArgs
  in
    case peel head of
      Var (Qualified (Just m) ident)
        | m == ctx.modName
        , Just arity <- Map.lookup ident ctx.localArities
        , k >= 1
        , k < arity
        , A.all isStrictAtomicPure partialArgs ->
            let
              partialFvs = foldl (\s a -> Set.union s (freeLevels a)) Set.empty partialArgs
              minExtra = arity - k
            in
              if countLevel lvl body == 0 then Just body
              else if allUsesAreSaturatedCalls lvl minExtra partialFvs body then
                Just (replacePartialCalls lvl head partialArgs body)
              else Nothing
      _ -> Nothing
  where
  replacePartialCalls target head partialArgs = go
    where
    go (NeutralExpr syntax) = case syntax of
      App fn callArgs
        | Local _ l <- peel fn
        , l == target ->
            let
              callArgs' = map go (NEA.toArray callArgs)
            in
              case NEA.fromArray (partialArgs <> callArgs') of
                Just fullArgs -> NeutralExpr (App head fullArgs)
                Nothing -> NeutralExpr (App fn (map go callArgs))
      Let ident l v b ->
        NeutralExpr (Let ident l (go v) (if l == target then b else go b))
      EffectBind ident l v b ->
        NeutralExpr (EffectBind ident l (go v) (if l == target then b else go b))
      Abs params b ->
        NeutralExpr
          ( Abs params
              (if A.any (\(Tuple _ l) -> l == target) (NEA.toArray params) then b else go b)
          )
      UncurriedAbs params b ->
        NeutralExpr
          (UncurriedAbs params (if A.any (\(Tuple _ l) -> l == target) params then b else go b))
      UncurriedEffectAbs params b ->
        NeutralExpr
          ( UncurriedEffectAbs params
              (if A.any (\(Tuple _ l) -> l == target) params then b else go b)
          )
      LetRec l binds b ->
        if l == target then NeutralExpr (LetRec l binds b)
        else NeutralExpr (LetRec l (map (\(Tuple id v) -> Tuple id (go v)) binds) (go b))
      other -> NeutralExpr (map go other)

-- | In a `Branch` arm guarded by `OpIsTag tag x`, replace an identity
-- | constructor re-wrap `Ctor(x.0, x.1, ...)` of the exact same `tag` with `x`.
simplifyIdentityBranchRewraps :: Array (Pair NeutralExpr) -> Maybe (Array (Pair NeutralExpr))
simplifyIdentityBranchRewraps pairs =
  let
    stepPair acc (Pair cond thenExpr) = case peel cond, peel thenExpr of
      PrimOp (Op1 (OpIsTag tag) subj), CtorSaturated ctorQual _ _ _ fields
        | Local mbId l <- peel subj
        , ctorQual == tag
        , A.all (\(Tuple i (Tuple _ f)) -> isFieldOf l i f) (A.mapWithIndex Tuple fields) ->
            { changed: true, out: A.snoc acc.out (Pair cond (NeutralExpr (Local mbId l))) }
      _, _ -> { changed: acc.changed, out: A.snoc acc.out (Pair cond thenExpr) }
    res = foldl stepPair { changed: false, out: [] } pairs
  in
    if res.changed then Just res.out else Nothing
  where
  isFieldOf target i f = case peel f of
    Accessor s (GetCtorField _ _ _ _ _ idx) -> idx == i && isLocalLevel target s
    _ -> false

-- | Bounded, zero-duplication case-of-case on `let x = Branch ... in Branch ...`:
-- | when `body` scrutinizes `x` solely by constructor tag (`OpIsTag`) and at
-- | least one leaf of `val` produces a known `CtorSaturated` (or `Fail`), push
-- | each leaf's matching arm into `val` provided no arm with `exprSize > 18` is
-- | duplicated and at most one unknown-tag leaf retains the full `body`.
tryCommuteLetBranch :: Maybe Ident -> Level -> NeutralExpr -> NeutralExpr -> Maybe NeutralExpr
tryCommuteLetBranch ident lvl val body = case peel val, peel body of
  Branch _ _, Branch bodyPairs bodyDef | countLevel lvl body > 0 ->
    let
      bodyPairsArr = NEA.toArray bodyPairs
    in
      case extractBodyTagArms lvl bodyPairsArr of
        Nothing -> Nothing
        Just tagArms ->
          let
            defIdx = A.length tagArms
            allArms = A.snoc (map _.arm tagArms) bodyDef
            armSizes = map exprSize allArms
            bodyFvs = freeLevels body
            matchArmIdx qual =
              case A.findIndex (\a -> a.tag == qual) tagArms of
                Just idx -> idx
                Nothing -> defIdx
            mergeStats a b =
              { knownLeaves: a.knownLeaves + b.knownLeaves
              , unknownLeaves: a.unknownLeaves + b.unknownLeaves
              , totalLeaves: a.totalLeaves + b.totalLeaves
              , armCounts: Map.unionWith (+) a.armCounts b.armCounts
              }
            analyzeVal depth knownTags e = case peel e of
              Branch ps d | depth > 0 ->
                let
                  pairStats = map
                    ( \(Pair c b) ->
                        let
                          kt' = case peel c of
                            PrimOp (Op1 (OpIsTag tag) subj)
                              | Local _ l <- peel subj -> Map.insert l tag knownTags
                            _ -> knownTags
                        in
                          analyzeVal (depth - 1) kt' b
                    )
                    (NEA.toArray ps)
                  defStat = analyzeVal (depth - 1) knownTags d
                in
                  foldl mergeStats defStat pairStats
              Let _ l _ b
                | depth > 0
                , l /= lvl
                , not (Set.member l bodyFvs) ->
                    analyzeVal (depth - 1) (Map.delete l knownTags) b
              Fail _ ->
                { knownLeaves: 0, unknownLeaves: 0, totalLeaves: 1, armCounts: Map.empty }
              CtorSaturated qual _ _ _ _ ->
                let
                  idx = matchArmIdx qual
                in
                  { knownLeaves: 1
                  , unknownLeaves: 0
                  , totalLeaves: 1
                  , armCounts: Map.insert idx 1 Map.empty
                  }
              Local _ l
                | Just qual <- Map.lookup l knownTags ->
                    let
                      idx = matchArmIdx qual
                    in
                      { knownLeaves: 1
                      , unknownLeaves: 0
                      , totalLeaves: 1
                      , armCounts: Map.insert idx 1 Map.empty
                      }
              _ ->
                { knownLeaves: 0, unknownLeaves: 1, totalLeaves: 1, armCounts: Map.empty }

            freshLvlM :: State Int Level
            freshLvlM = do
              n <- get
              modify_ (_ + 1)
              pure (Level n)

            bindLeafM :: NeutralExpr -> NeutralExpr -> State Int NeutralExpr
            bindLeafM leaf targetExpr = do
              lvl' <- freshLvlM
              target' <- freshenBindersM (renameLevel lvl lvl' targetExpr)
              pure (NeutralExpr (Let ident lvl' leaf target'))

            rewriteVal :: Int -> Map Level (Qualified Ident) -> NeutralExpr -> State Int NeutralExpr
            rewriteVal depth knownTags e = case peel e of
              Branch ps d | depth > 0 -> do
                ps' <- traverse
                  ( \(Pair c b) ->
                      let
                        kt' = case peel c of
                          PrimOp (Op1 (OpIsTag tag) subj)
                            | Local _ l <- peel subj -> Map.insert l tag knownTags
                          _ -> knownTags
                      in
                        Pair c <$> rewriteVal (depth - 1) kt' b
                  )
                  ps
                d' <- rewriteVal (depth - 1) knownTags d
                pure (NeutralExpr (Branch ps' d'))
              Let id2 l2 v2 b2
                | depth > 0
                , l2 /= lvl
                , not (Set.member l2 bodyFvs) -> do
                    b2' <- rewriteVal (depth - 1) (Map.delete l2 knownTags) b2
                    pure (NeutralExpr (Let id2 l2 v2 b2'))
              Fail _ -> pure e
              CtorSaturated qual _ _ _ _ ->
                let
                  idx = matchArmIdx qual
                  chosenArm = case A.index allArms idx of
                    Just arm -> arm
                    Nothing -> bodyDef
                in
                  bindLeafM e chosenArm
              Local _ l
                | Just qual <- Map.lookup l knownTags ->
                    let
                      idx = matchArmIdx qual
                      chosenArm = case A.index allArms idx of
                        Just arm -> arm
                        Nothing -> bodyDef
                    in
                      bindLeafM e chosenArm
              _ -> bindLeafM e body
            stats = analyzeVal 3 Map.empty val
            noBlowup = A.all
              ( \(Tuple idx sz) ->
                  let
                    uses =
                      ( case Map.lookup idx stats.armCounts of
                          Just n -> n
                          Nothing -> 0
                      ) + stats.unknownLeaves
                  in
                    uses <= 1 || sz <= 18
              )
              (A.mapWithIndex Tuple armSizes)
          in
            if
              stats.knownLeaves >= 1
                && stats.unknownLeaves <= 1
                && stats.totalLeaves <= 8
                && noBlowup then
              let
                startBase = max (maxLevel val) (maxLevel body) + 1
                Tuple rewritten _ = runState (rewriteVal 3 Map.empty val) startBase
              in
                Just rewritten
            else Nothing
  _, _ -> Nothing
  where
  extractBodyTagArms target pairs = go pairs []
    where
    go xs acc = case A.uncons xs of
      Nothing -> Just acc
      Just { head: Pair cond arm, tail } -> case peel cond of
        PrimOp (Op1 (OpIsTag tag) subj) | isLocalLevel target subj ->
          go tail (A.snoc acc { tag, arm })
        _ -> Nothing

samePurePath :: NeutralExpr -> NeutralExpr -> Boolean
samePurePath a b = case peel a, peel b of
  Local _ l1, Local _ l2 -> l1 == l2
  Accessor s1 (GetCtorField _ _ _ _ _ i1), Accessor s2 (GetCtorField _ _ _ _ _ i2) ->
    i1 == i2 && samePurePath s1 s2
  Accessor s1 (GetProp p1), Accessor s2 (GetProp p2) ->
    p1 == p2 && samePurePath s1 s2
  _, _ -> false

-- | Strictly zero-allocation, zero-effect, zero-exception atomic expressions
-- | that may safely be duplicated across call sites.
isStrictAtomicPure :: NeutralExpr -> Boolean
isStrictAtomicPure e = case peel e of
  Local _ _ -> true
  Lit (LitInt _) -> true
  Lit (LitNumber _) -> true
  Lit (LitString _) -> true
  Lit (LitChar _) -> true
  Lit (LitBoolean _) -> true
  Var (Qualified (Just (ModuleName "Data.Unit")) (Ident "unit")) -> true
  Var (Qualified (Just (ModuleName "Data.Ordering")) (Ident n))
    | n == "LT" || n == "EQ" || n == "GT" -> true
  Var (Qualified (Just (ModuleName "Data.Maybe")) (Ident "Nothing")) -> true
  Var (Qualified (Just (ModuleName "Data.List.Types")) (Ident "Nil")) -> true
  Var (Qualified (Just (ModuleName "Data.Map.Internal")) (Ident "Leaf")) -> true
  PrimUndefined -> true
  _ -> false

allUsesAreSaturatedCalls :: Level -> Int -> Set Level -> NeutralExpr -> Boolean
allUsesAreSaturatedCalls target minArity repFvs = go false
  where
  go shadowed (NeutralExpr syntax) = case syntax of
    Local _ l -> l /= target
    App fn callArgs
      | Local _ l <- peel fn
      , l == target ->
          not shadowed
            && A.length (NEA.toArray callArgs) >= minArity
            && A.all (go shadowed) (NEA.toArray callArgs)
    Let _ l v b ->
      go shadowed v && (l == target || go (shadowed || Set.member l repFvs) b)
    EffectBind _ l v b ->
      go shadowed v && (l == target || go (shadowed || Set.member l repFvs) b)
    Abs params b ->
      let
        ps = NEA.toArray params
      in
        A.any (\(Tuple _ l) -> l == target) ps
          || go (shadowed || A.any (\(Tuple _ l) -> Set.member l repFvs) ps) b
    UncurriedAbs params b ->
      A.any (\(Tuple _ l) -> l == target) params
        || go (shadowed || A.any (\(Tuple _ l) -> Set.member l repFvs) params) b
    UncurriedEffectAbs params b ->
      A.any (\(Tuple _ l) -> l == target) params
        || go (shadowed || A.any (\(Tuple _ l) -> Set.member l repFvs) params) b
    LetRec l binds b ->
      if l == target then true
      else
        let
          sh' = shadowed || Set.member l repFvs
        in
          A.all (\(Tuple _ v) -> go sh' v) (NEA.toArray binds) && go sh' b
    other -> foldl (\acc child -> acc && go shadowed child) true other

exprSize :: NeutralExpr -> Int
exprSize (NeutralExpr syntax) = 1 + foldl (\acc child -> acc + exprSize child) 0 syntax

-- | Alpha-rename all binders introduced inside an expression to fresh levels
-- | using a monotonic `State Int` counter so multiple inlined copies never collide.
freshenBindersM :: NeutralExpr -> State Int NeutralExpr
freshenBindersM = go Map.empty
  where
  freshLevel :: State Int Level
  freshLevel = do
    n <- get
    modify_ (_ + 1)
    pure (Level n)

  freshenPair
    :: Map Level Level
    -> Tuple (Maybe Ident) Level
    -> State Int (Tuple (Map Level Level) (Tuple (Maybe Ident) Level))
  freshenPair env (Tuple mbId l) = do
    l' <- freshLevel
    pure (Tuple (Map.insert l l' env) (Tuple mbId l'))

  freshenBindersArr
    :: Map Level Level
    -> Array (Tuple (Maybe Ident) Level)
    -> State Int (Tuple (Map Level Level) (Array (Tuple (Maybe Ident) Level)))
  freshenBindersArr env arr = foldl goPair (pure (Tuple env [])) arr
    where
    goPair accM b = do
      Tuple e acc <- accM
      Tuple e' b' <- freshenPair e b
      pure (Tuple e' (A.snoc acc b'))

  go :: Map Level Level -> NeutralExpr -> State Int NeutralExpr
  go env (NeutralExpr syntax) = case syntax of
    Local mbId l ->
      case Map.lookup l env of
        Just l' -> pure (NeutralExpr (Local mbId l'))
        Nothing -> pure (NeutralExpr (Local mbId l))
    Let ident l v b -> do
      v' <- go env v
      l' <- freshLevel
      b' <- go (Map.insert l l' env) b
      pure (NeutralExpr (Let ident l' v' b'))
    EffectBind ident l v b -> do
      v' <- go env v
      l' <- freshLevel
      b' <- go (Map.insert l l' env) b
      pure (NeutralExpr (EffectBind ident l' v' b'))
    Abs params b -> do
      Tuple env' ps' <- freshenBindersArr env (NEA.toArray params)
      b' <- go env' b
      case NEA.fromArray ps' of
        Just nePs -> pure (NeutralExpr (Abs nePs b'))
        Nothing -> pure (NeutralExpr (Abs params b'))
    UncurriedAbs params b -> do
      Tuple env' ps' <- freshenBindersArr env params
      b' <- go env' b
      pure (NeutralExpr (UncurriedAbs ps' b'))
    UncurriedEffectAbs params b -> do
      Tuple env' ps' <- freshenBindersArr env params
      b' <- go env' b
      pure (NeutralExpr (UncurriedEffectAbs ps' b'))
    LetRec l binds b -> do
      l' <- freshLevel
      let env' = Map.insert l l' env
      binds' <- traverse (\(Tuple id v) -> Tuple id <$> go env' v) binds
      b' <- go env' b
      pure (NeutralExpr (LetRec l' binds' b'))
    other -> NeutralExpr <$> traverse (go env) other

betaReduceApp :: NeutralExpr -> Array NeutralExpr -> Maybe NeutralExpr
betaReduceApp fn args = case peel fn of
  Abs params body ->
    let
      ps = NEA.toArray params
      pLen = A.length ps
      aLen = A.length args
    in
      if aLen == 0 then Nothing
      else if pLen == aLen then
        Just (wrapLets (A.zip ps args) body)
      else if pLen > aLen then
        case NEA.fromArray (A.drop aLen ps) of
          Just remParams ->
            Just (wrapLets (A.zip (A.take aLen ps) args) (NeutralExpr (Abs remParams body)))
          Nothing -> Nothing
      else
        case NEA.fromArray (A.drop pLen args) of
          Just remArgs ->
            Just (wrapLets (A.zip ps (A.take pLen args)) (NeutralExpr (App body remArgs)))
          Nothing -> Nothing
  _ -> Nothing

-- | Push a single-argument application into a `Branch` when every branch is
-- | either `Fail` or a lambda (possibly wrapped in `Let` bindings) and at most
-- | one branch actually uses the applied argument. This avoids code duplication
-- | while eliminating continuation closures in monadic `Either`/`Maybe` binds.
commuteBranchApp :: NeutralExpr -> Array NeutralExpr -> Maybe NeutralExpr
commuteBranchApp fn args = case args of
  [ arg ] -> case peel fn of
    Branch pairs def -> do
      parsedPairs <- traversePair (NEA.toArray pairs)
      parsedDef <- classifyBranch def
      let allTargets = A.snoc (map _.target parsedPairs) parsedDef
      let usedCount = A.length (A.filter targetUsesParam allTargets)
      if usedCount > 1 then Nothing
      else
        let
          argFvs = freeLevels arg
          captureSafe = A.all (targetCaptureSafe argFvs) allTargets
        in
          if not captureSafe then Nothing
          else do
            newPairsArr <- pure (map (\p -> Pair p.cond (applyTarget arg p.target)) parsedPairs)
            newPairs <- NEA.fromArray newPairsArr
            pure (NeutralExpr (Branch newPairs (applyTarget arg parsedDef)))
    _ -> Nothing
  _ -> Nothing
  where
  traversePair arr = go arr []
    where
    go xs acc = case A.uncons xs of
      Nothing -> Just acc
      Just { head: Pair cond body, tail } -> case classifyBranch body of
        Just target -> go tail (A.snoc acc { cond, target })
        Nothing -> Nothing

  classifyBranch expr = go [] expr
    where
    go frames e = case peel e of
      Fail _ -> Just (BranchFail (rewrapLetFrames frames e))
      Let ident lvl val inner -> go (A.snoc frames { ident, level: lvl, value: val }) inner
      Abs params body -> case A.uncons (NEA.toArray params) of
        Just { head, tail } -> Just (BranchLam frames head tail body)
        Nothing -> Nothing
      _ -> Nothing

  targetUsesParam = case _ of
    BranchFail _ -> false
    BranchLam _ (Tuple _ lvl) _ body -> countLevel lvl body > 0

  targetCaptureSafe argFvs = case _ of
    BranchFail _ -> true
    BranchLam frames (Tuple _ lvl) _ body ->
      countLevel lvl body == 0
        || Set.isEmpty (Set.intersection argFvs (Set.fromFoldable (map _.level frames)))

  applyTarget arg = case _ of
    BranchFail e -> e
    BranchLam frames (Tuple mbId lvl) restParams body ->
      let
        body' = case NEA.fromArray restParams of
          Just rem -> NeutralExpr (Abs rem body)
          Nothing -> body
      in
        if countLevel lvl body == 0 then
          rewrapLetFrames frames body'
        else
          rewrapLetFrames frames (NeutralExpr (Let mbId lvl arg body'))

-- | Fuse `let l = Data.Lazy.defer (\_ -> thunkBody) in body` when `l` is
-- | referenced exactly once in `body` as `Data.Lazy.force l` without crossing
-- | any non-defer lambda, `LetRec`, `EffectDefer`, or `EffectBind` (so
-- | `thunkBody` still executes at most once and at the exact same point in time).
tryFuseLazyLet :: Level -> NeutralExpr -> NeutralExpr -> Maybe NeutralExpr
tryFuseLazyLet lvl val body = case matchLazyDefer val of
  Nothing -> Nothing
  Just thunkBody ->
    if countLevel lvl body /= 1 then Nothing
    else replaceSingleForce lvl thunkBody (freeLevels thunkBody) body
  where
  matchLazyDefer e =
    let
      Tuple head args = collectFlatApps e
    in
      case peel head, args of
        Var (Qualified (Just (ModuleName "Data.Lazy")) (Ident "defer")), [ thunk ] ->
          case peel thunk of
            Abs params inner
              | [ Tuple _ pLvl ] <- NEA.toArray params
              , countLevel pLvl inner == 0 -> Just inner
            _ -> Nothing
        _, _ -> Nothing

  replaceSingleForce :: Level -> NeutralExpr -> Set Level -> NeutralExpr -> Maybe NeutralExpr
  replaceSingleForce target rep repFvs expr@(NeutralExpr syntax) =
    if countLevel target expr == 0 then Nothing
    else case syntax of
      App fn args ->
        let
          Tuple h allArgs = collectFlatApps expr
        in
          case peel h, A.uncons allArgs of
            Var (Qualified (Just (ModuleName "Data.Lazy")) (Ident "force")),
            Just { head: firstArg, tail: restArgs }
              | isLocalLevel target firstArg
              , A.all (\a -> countLevel target a == 0) restArgs ->
                  case NEA.fromArray restArgs of
                    Just neRest -> Just (NeutralExpr (App rep neRest))
                    Nothing -> Just rep
            Var (Qualified (Just (ModuleName "Data.Lazy")) (Ident "defer")),
            Just { head: thunkArg, tail: [] } ->
              case peel thunkArg of
                Abs params inner
                  | [ Tuple _ pLvl ] <- NEA.toArray params
                  , pLvl /= target
                  , not (Set.member pLvl repFvs) ->
                      replaceSingleForce target rep repFvs inner <#> \inner' ->
                        NeutralExpr (App h (NEA.singleton (NeutralExpr (Abs params inner'))))
                _ -> Nothing
            _, _ ->
              if
                countLevel target fn == 1 && A.all (\a -> countLevel target a == 0)
                  (NEA.toArray args) then
                map (\fn' -> NeutralExpr (App fn' args)) (replaceSingleForce target rep repFvs fn)
              else if countLevel target fn == 0 then
                replaceInArr (NEA.toArray args) >>= NEA.fromArray <#> \args' ->
                  NeutralExpr (App fn args')
              else Nothing

      UncurriedApp fn args ->
        if countLevel target fn == 1 && A.all (\a -> countLevel target a == 0) args then
          map (\fn' -> NeutralExpr (UncurriedApp fn' args))
            (replaceSingleForce target rep repFvs fn)
        else if countLevel target fn == 0 then
          replaceInArr args <#> \args' -> NeutralExpr (UncurriedApp fn args')
        else Nothing

      Let ident bLvl v b ->
        if countLevel target v == 1 && countLevel target b == 0 then
          map (\v' -> NeutralExpr (Let ident bLvl v' b)) (replaceSingleForce target rep repFvs v)
        else if countLevel target v == 0 && bLvl /= target && not (Set.member bLvl repFvs) then
          map (\b' -> NeutralExpr (Let ident bLvl v b')) (replaceSingleForce target rep repFvs b)
        else Nothing

      Typed ty e -> map (\e' -> NeutralExpr (Typed ty e')) (replaceSingleForce target rep repFvs e)

      Syn.TypeApp e ty ->
        map (\e' -> NeutralExpr (Syn.TypeApp e' ty)) (replaceSingleForce target rep repFvs e)

      Accessor e acc ->
        map (\e' -> NeutralExpr (Accessor e' acc)) (replaceSingleForce target rep repFvs e)

      PrimOp (Op1 op1 e) ->
        map (\e' -> NeutralExpr (PrimOp (Op1 op1 e'))) (replaceSingleForce target rep repFvs e)

      PrimOp (Op2 op2 e1 e2) ->
        if countLevel target e1 == 1 && countLevel target e2 == 0 then
          map (\e1' -> NeutralExpr (PrimOp (Op2 op2 e1' e2)))
            (replaceSingleForce target rep repFvs e1)
        else if countLevel target e1 == 0 && countLevel target e2 == 1 then
          map (\e2' -> NeutralExpr (PrimOp (Op2 op2 e1 e2')))
            (replaceSingleForce target rep repFvs e2)
        else Nothing

      CtorSaturated qual ct tyName tag fields ->
        replaceInCtorFields fields <#> \fs -> NeutralExpr (CtorSaturated qual ct tyName tag fs)

      Branch pairs def ->
        let
          pairsArr = NEA.toArray pairs
          inDef = countLevel target def == 1
          noneInPairs = A.all (\(Pair c b) -> countLevel target c == 0 && countLevel target b == 0)
            pairsArr
        in
          if inDef && noneInPairs then
            map (\d -> NeutralExpr (Branch pairs d)) (replaceSingleForce target rep repFvs def)
          else if not inDef then
            replaceInPairs pairsArr >>= NEA.fromArray <#> \nePs -> NeutralExpr (Branch nePs def)
          else Nothing

      _ -> Nothing
    where
    replaceInArr arr = go 0
      where
      go i
        | i >= A.length arr = Nothing
        | otherwise = case A.index arr i of
            Just el | countLevel target el == 1 ->
              replaceSingleForce target rep repFvs el >>= \el' -> A.updateAt i el' arr
            _ -> go (i + 1)

    replaceInCtorFields arr = go 0
      where
      go i
        | i >= A.length arr = Nothing
        | otherwise = case A.index arr i of
            Just (Tuple fName el) | countLevel target el == 1 ->
              replaceSingleForce target rep repFvs el >>= \el' ->
                A.updateAt i (Tuple fName el') arr
            _ -> go (i + 1)

    replaceInPairs arr = go 0
      where
      go i
        | i >= A.length arr = Nothing
        | otherwise = case A.index arr i of
            Just (Pair c b) | countLevel target c == 1 && countLevel target b == 0 ->
              replaceSingleForce target rep repFvs c >>= \c' -> A.updateAt i (Pair c' b) arr
            Just (Pair c b) | countLevel target c == 0 && countLevel target b == 1 ->
              replaceSingleForce target rep repFvs b >>= \b' -> A.updateAt i (Pair c b') arr
            _ -> go (i + 1)

-- | Inline a `Let`-bound lambda (`Abs` or `UncurriedAbs`) or pure partial
-- | data constructor application when it is referenced exactly once in direct
-- | call position outside any nested lambda/LetRec and free of variable capture.
tryInlineSingleCallLet :: Level -> NeutralExpr -> NeutralExpr -> Maybe NeutralExpr
tryInlineSingleCallLet lvl val body = case peel val of
  Abs _ _ -> inlineIfSafe
  UncurriedAbs _ _ -> inlineIfSafe
  App _ _ | isPurePartialCtor val -> inlineIfSafe
  _ -> Nothing
  where
  inlineIfSafe =
    if countLevel lvl body /= 1 then Nothing
    else
      let
        valFvs = freeLevels val
      in
        replaceSingleCall lvl val valFvs body

  isPurePartialCtor e =
    let
      Tuple head args = collectFlatApps e
    in
      case peel head of
        Var (Qualified _ (Ident name)) | startsWithAsciiUpper name ->
          A.all isPureCtorArg args
        _ -> false

  startsWithAsciiUpper s = case SCU.charAt 0 s of
    Just c -> c >= 'A' && c <= 'Z'
    Nothing -> false

  isPureCtorArg e = case peel e of
    Local _ _ -> true
    Lit (LitInt _) -> true
    Lit (LitNumber _) -> true
    Lit (LitString _) -> true
    Lit (LitChar _) -> true
    Lit (LitBoolean _) -> true
    Accessor t (GetCtorField _ _ _ _ _ _) -> case peel t of
      Local _ _ -> true
      _ -> false
    Accessor t (GetProp _) -> case peel t of
      Local _ _ -> true
      _ -> false
    _ -> false

replaceSingleCall :: Level -> NeutralExpr -> Set Level -> NeutralExpr -> Maybe NeutralExpr
replaceSingleCall target replacement repFvs expr@(NeutralExpr syntax) =
  if countLevel target expr == 0 then Nothing
  else case syntax of
    App fn args ->
      if isTarget fn && A.all (\a -> countLevel target a == 0) (NEA.toArray args) then
        Just (NeutralExpr (App replacement args))
      else if countLevel target fn == 1 && A.all (\a -> countLevel target a == 0) (NEA.toArray args) then
        map (\fn' -> NeutralExpr (App fn' args)) (replaceSingleCall target replacement repFvs fn)
      else if countLevel target fn == 0 then
        map (\args' -> NeutralExpr (App fn args')) (replaceInNonEmpty args)
      else Nothing

    UncurriedApp fn args ->
      if isTarget fn && A.all (\a -> countLevel target a == 0) args then
        Just (NeutralExpr (UncurriedApp replacement args))
      else if countLevel target fn == 1 && A.all (\a -> countLevel target a == 0) args then
        map (\fn' -> NeutralExpr (UncurriedApp fn' args))
          (replaceSingleCall target replacement repFvs fn)
      else if countLevel target fn == 0 then
        map (\args' -> NeutralExpr (UncurriedApp fn args')) (replaceInArray args)
      else Nothing

    Let ident bLvl val' body' ->
      if countLevel target val' == 1 && countLevel target body' == 0 then
        map (\v -> NeutralExpr (Let ident bLvl v body'))
          (replaceSingleCall target replacement repFvs val')
      else if countLevel target val' == 0 && bLvl /= target && not (Set.member bLvl repFvs) then
        map (\b -> NeutralExpr (Let ident bLvl val' b))
          (replaceSingleCall target replacement repFvs body')
      else Nothing

    EffectBind ident bLvl val' body' ->
      if countLevel target val' == 1 && countLevel target body' == 0 then
        map (\v -> NeutralExpr (EffectBind ident bLvl v body'))
          (replaceSingleCall target replacement repFvs val')
      else if countLevel target val' == 0 && bLvl /= target && not (Set.member bLvl repFvs) then
        map (\b -> NeutralExpr (EffectBind ident bLvl val' b))
          (replaceSingleCall target replacement repFvs body')
      else Nothing

    EffectPure e ->
      map (\e' -> NeutralExpr (EffectPure e')) (replaceSingleCall target replacement repFvs e)

    Typed ty e ->
      map (\e' -> NeutralExpr (Typed ty e')) (replaceSingleCall target replacement repFvs e)

    Syn.TypeApp e ty ->
      map (\e' -> NeutralExpr (Syn.TypeApp e' ty)) (replaceSingleCall target replacement repFvs e)

    CtorSaturated qual ct tyName tag fields ->
      replaceInCtorFields fields <#> \fs ->
        NeutralExpr (CtorSaturated qual ct tyName tag fs)

    Branch pairs def ->
      let
        pairsArr = NEA.toArray pairs
        inDef = countLevel target def == 1
        inPairs = A.all (\(Pair c b) -> countLevel target c == 0 && countLevel target b == 0)
          pairsArr
      in
        if inDef && inPairs then
          map (\d -> NeutralExpr (Branch pairs d)) (replaceSingleCall target replacement repFvs def)
        else if not inDef then
          replaceInPairs pairsArr >>= \ps ->
            NEA.fromArray ps <#> \nePs -> NeutralExpr (Branch nePs def)
        else Nothing

    _ -> Nothing
  where
  isTarget e = case peel e of
    Local _ l -> l == target
    _ -> false

  replaceInArray arr = go 0
    where
    go i
      | i >= A.length arr = Nothing
      | otherwise = case A.index arr i of
          Just el | countLevel target el == 1 ->
            replaceSingleCall target replacement repFvs el >>= \el' -> A.updateAt i el' arr
          _ -> go (i + 1)

  replaceInNonEmpty nea = replaceInArray (NEA.toArray nea) >>= NEA.fromArray

  replaceInCtorFields arr = go 0
    where
    go i
      | i >= A.length arr = Nothing
      | otherwise = case A.index arr i of
          Just (Tuple fName el) | countLevel target el == 1 ->
            replaceSingleCall target replacement repFvs el >>= \el' ->
              A.updateAt i (Tuple fName el') arr
          _ -> go (i + 1)

  replaceInPairs arr = go 0
    where
    go i
      | i >= A.length arr = Nothing
      | otherwise = case A.index arr i of
          Just (Pair c b) | countLevel target c == 1 && countLevel target b == 0 ->
            replaceSingleCall target replacement repFvs c >>= \c' ->
              A.updateAt i (Pair c' b) arr
          Just (Pair c b) | countLevel target c == 0 && countLevel target b == 1 ->
            replaceSingleCall target replacement repFvs b >>= \b' ->
              A.updateAt i (Pair c b') arr
          _ -> go (i + 1)

-- | Deforest `let c = ord<T>Impl LT EQ GT a b in ...` when `c` is only inspected
-- | via `OpIsTag Data.Ordering.{LT,EQ,GT}`.
tryDeforestOrdLet :: Level -> NeutralExpr -> NeutralExpr -> Maybe NeutralExpr
tryDeforestOrdLet lvl val body = do
  { op, left, right } <- matchOrdImpl val
  if countLevel lvl body == 0 || not (allUsesAreOrdTag lvl body) then Nothing
  else
    let
      nextLvl = maxLevel body + 1
      leftAtomic = isAtomicSafe left body
      rightAtomic = isAtomicSafe right body
      lLvl = Level nextLvl
      rLvl = Level (nextLvl + 1)
      aExpr = if leftAtomic then left else NeutralExpr (Local Nothing lLvl)
      bExpr = if rightAtomic then right else NeutralExpr (Local Nothing rLvl)
      rewritten = replaceOrdTags lvl op aExpr bExpr body
      withRight =
        if rightAtomic then rewritten else NeutralExpr (Let Nothing rLvl right rewritten)
      withLeft =
        if leftAtomic then withRight else NeutralExpr (Let Nothing lLvl left withRight)
    in
      Just withLeft

matchOrdImpl
  :: NeutralExpr
  -> Maybe
       { op :: BackendOperatorOrd -> BackendOperator2, left :: NeutralExpr, right :: NeutralExpr }
matchOrdImpl expr =
  let
    Tuple head args = flattenNeutralCall expr
  in
    case peel head, args of
      Var (Qualified (Just (ModuleName "Data.Ord")) (Ident name)), [ lt, eq, gt, left, right ]
        | isOrdering "LT" lt && isOrdering "EQ" eq && isOrdering "GT" gt ->
            map (\op -> { op, left, right }) (ordImplOpFor name)
      Accessor dict (GetProp "compare"), [ left, right ] ->
        map (\op -> { op, left, right }) (ordDictOpFor dict)
      Var (Qualified (Just (ModuleName "Data.Ord")) (Ident "compare")), [ dict, left, right ] ->
        map (\op -> { op, left, right }) (ordDictOpFor dict)
      _, _ -> Nothing
  where
  ordImplOpFor = case _ of
    "ordIntImpl" -> Just OpIntOrd
    "ordNumberImpl" -> Just OpNumberOrd
    "ordStringImpl" -> Just OpStringOrd
    "ordCharImpl" -> Just OpCharOrd
    "ordBooleanImpl" -> Just OpBooleanOrd
    _ -> Nothing

  ordDictOpFor d = case peel d of
    Var (Qualified (Just (ModuleName "Data.Ord")) (Ident name)) -> case name of
      "ordInt" -> Just OpIntOrd
      "ordNumber" -> Just OpNumberOrd
      "ordString" -> Just OpStringOrd
      "ordChar" -> Just OpCharOrd
      "ordBoolean" -> Just OpBooleanOrd
      _ -> Nothing
    _ -> Nothing

  isOrdering tag e = case peel e of
    CtorSaturated (Qualified (Just (ModuleName "Data.Ordering")) (Ident name)) _ _ _ [] ->
      name == tag
    Var (Qualified (Just (ModuleName "Data.Ordering")) (Ident name)) ->
      name == tag
    _ -> false

flattenNeutralCall :: NeutralExpr -> Tuple NeutralExpr (Array NeutralExpr)
flattenNeutralCall e = case peel e of
  App fn as ->
    let
      Tuple innerFn innerArgs = flattenNeutralCall fn
    in
      Tuple innerFn (innerArgs <> NEA.toArray as)
  UncurriedApp fn as ->
    let
      Tuple innerFn innerArgs = flattenNeutralCall fn
    in
      Tuple innerFn (innerArgs <> as)
  _ -> Tuple e []

renameLevel :: Level -> Level -> NeutralExpr -> NeutralExpr
renameLevel oldLvl newLvl = go
  where
  go (NeutralExpr syntax) = case syntax of
    Local id l -> NeutralExpr (Local id (if l == oldLvl then newLvl else l))
    Let id l val body ->
      NeutralExpr (Let id l (go val) (if l == oldLvl then body else go body))
    EffectBind id l val body ->
      NeutralExpr (EffectBind id l (go val) (if l == oldLvl then body else go body))
    Abs params body ->
      NeutralExpr
        ( Abs params
            (if A.any (\(Tuple _ l) -> l == oldLvl) (NEA.toArray params) then body else go body)
        )
    UncurriedAbs params body ->
      NeutralExpr
        ( UncurriedAbs params
            (if A.any (\(Tuple _ l) -> l == oldLvl) params then body else go body)
        )
    UncurriedEffectAbs params body ->
      NeutralExpr
        ( UncurriedEffectAbs params
            (if A.any (\(Tuple _ l) -> l == oldLvl) params then body else go body)
        )
    LetRec l binds body ->
      if l == oldLvl then NeutralExpr (LetRec l binds body)
      else NeutralExpr (LetRec l (map (\(Tuple id v) -> Tuple id (go v)) binds) (go body))
    other -> NeutralExpr (map go other)

isLocalLevel :: Level -> NeutralExpr -> Boolean
isLocalLevel target e = case peel e of
  Local _ l -> l == target
  _ -> false

isNeutralEffectNode :: NeutralExpr -> Boolean
isNeutralEffectNode e = case peel e of
  EffectBind _ _ _ _ -> true
  EffectPure _ -> true
  PrimEffect _ -> true
  UncurriedEffectApp _ _ -> true
  Let _ _ _ body -> isNeutralEffectNode body
  LetRec _ _ body -> isNeutralEffectNode body
  _ -> false

isCheapPure :: NeutralExpr -> Boolean
isCheapPure e = case peel e of
  Lit (LitInt _) -> true
  Lit (LitNumber _) -> true
  Lit (LitString _) -> true
  Lit (LitChar _) -> true
  Lit (LitBoolean _) -> true
  Lit (LitArray xs) -> A.all isCheapPure xs
  Lit (LitRecord props) -> A.all (\(Prop _ v) -> isCheapPure v) props
  Local _ _ -> true
  Var (Qualified (Just (ModuleName "Data.Unit")) (Ident "unit")) -> true
  Var (Qualified (Just (ModuleName "Data.Ordering")) (Ident n))
    | n == "LT" || n == "EQ" || n == "GT" -> true
  Var (Qualified (Just (ModuleName "Data.Maybe")) (Ident "Nothing")) -> true
  Var (Qualified (Just (ModuleName "Data.List.Types")) (Ident "Nil")) -> true
  Var (Qualified (Just (ModuleName "Data.Map.Internal")) (Ident "Leaf")) -> true
  PrimUndefined -> true
  Abs _ _ -> true
  UncurriedAbs _ _ -> true
  UncurriedEffectAbs _ _ -> true
  CtorDef _ _ _ _ -> true
  CtorSaturated _ _ _ _ args -> A.all (\(Tuple _ v) -> isCheapPure v) args
  _ -> false

-- | Direct field projection on a saturated constructor (or saturated `Data.Tuple.Tuple` call)
-- | when all dropped fields are cheap & pure.
tryProjectCtorField :: NeutralExpr -> Int -> Maybe NeutralExpr
tryProjectCtorField target idx = case peel target of
  CtorSaturated _ _ _ _ fields ->
    case A.index fields idx of
      Just (Tuple _ v)
        | A.all (\(Tuple i (Tuple _ e)) -> i == idx || isCheapPure e)
            (A.mapWithIndex Tuple fields) -> Just v
      _ -> Nothing
  App _ _ ->
    let
      Tuple head args = collectFlatApps target
    in
      case peel head, args of
        Var (Qualified (Just (ModuleName "Data.Tuple")) (Ident "Tuple")), [ a, b ] ->
          case idx of
            0 | isCheapPure b -> Just a
            1 | isCheapPure a -> Just b
            _ -> Nothing
        _, _ -> Nothing
  _ -> Nothing

-- | Scalar-replace a `Let`-bound saturated constructor when every use in `body`
-- | is a direct `GetCtorField` projection or `OpIsTag` check, preserving exact
-- | evaluation order for any non-cheap unused fields.
tryElimCtorLet :: Level -> NeutralExpr -> NeutralExpr -> Maybe NeutralExpr
tryElimCtorLet lvl val body = case peel val of
  CtorSaturated qual _ _ _ fields
    | not (A.null fields)
    , countLevel lvl body > 0
    , allUsesAreCtorProj lvl body ->
        let
          usedIdxs = collectCtorFieldIdxs lvl body
          inBounds = A.all (\i -> i >= 0 && i < A.length fields) (A.fromFoldable usedIdxs)
        in
          if not inBounds then Nothing
          else
            let
              startLvl = max (maxLevel val) (maxLevel body) + 1
              built = foldl
                ( \acc (Tuple i (Tuple _ v)) ->
                    if Set.member i usedIdxs then
                      if isAtomicSafe v body then
                        acc { fieldExprs = Map.insert i v acc.fieldExprs }
                      else
                        let
                          fLvl = Level acc.nextLvl
                        in
                          { nextLvl: acc.nextLvl + 1
                          , frames: A.snoc acc.frames { ident: Nothing, level: fLvl, value: v }
                          , fieldExprs: Map.insert i (NeutralExpr (Local Nothing fLvl))
                              acc.fieldExprs
                          }
                    else if isCheapPure v then acc
                    else
                      let
                        fLvl = Level acc.nextLvl
                      in
                        acc
                          { nextLvl = acc.nextLvl + 1
                          , frames = A.snoc acc.frames { ident: Nothing, level: fLvl, value: v }
                          }
                )
                { nextLvl: startLvl, frames: [], fieldExprs: Map.empty }
                (A.mapWithIndex Tuple fields)
              rewritten = replaceCtorProjs lvl qual built.fieldExprs body
            in
              Just (rewrapLetFrames built.frames rewritten)
  _ -> Nothing

allUsesAreCtorProj :: Level -> NeutralExpr -> Boolean
allUsesAreCtorProj target (NeutralExpr syntax) = case syntax of
  Local _ l -> l /= target
  Accessor arg (GetCtorField _ _ _ _ _ _) | isLocalLevel target arg -> true
  PrimOp (Op1 (OpIsTag _) arg) | isLocalLevel target arg -> true
  Let _ l val body ->
    allUsesAreCtorProj target val && (l == target || allUsesAreCtorProj target body)
  EffectBind _ l val body ->
    allUsesAreCtorProj target val && (l == target || allUsesAreCtorProj target body)
  Abs params body ->
    A.any (\(Tuple _ l) -> l == target) (NEA.toArray params) || allUsesAreCtorProj target body
  UncurriedAbs params body ->
    A.any (\(Tuple _ l) -> l == target) params || allUsesAreCtorProj target body
  UncurriedEffectAbs params body ->
    A.any (\(Tuple _ l) -> l == target) params || allUsesAreCtorProj target body
  LetRec l binds body ->
    l == target ||
      ( A.all (\(Tuple _ v) -> allUsesAreCtorProj target v) (NEA.toArray binds) &&
          allUsesAreCtorProj target body
      )
  other ->
    foldl (\acc child -> acc && allUsesAreCtorProj target child) true other

collectCtorFieldIdxs :: Level -> NeutralExpr -> Set Int
collectCtorFieldIdxs target (NeutralExpr syntax) = case syntax of
  Accessor arg (GetCtorField _ _ _ _ _ idx) | isLocalLevel target arg -> Set.singleton idx
  Let _ l val body ->
    Set.union (collectCtorFieldIdxs target val)
      (if l == target then Set.empty else collectCtorFieldIdxs target body)
  EffectBind _ l val body ->
    Set.union (collectCtorFieldIdxs target val)
      (if l == target then Set.empty else collectCtorFieldIdxs target body)
  Abs params body ->
    if A.any (\(Tuple _ l) -> l == target) (NEA.toArray params) then Set.empty
    else collectCtorFieldIdxs target body
  UncurriedAbs params body ->
    if A.any (\(Tuple _ l) -> l == target) params then Set.empty
    else collectCtorFieldIdxs target body
  UncurriedEffectAbs params body ->
    if A.any (\(Tuple _ l) -> l == target) params then Set.empty
    else collectCtorFieldIdxs target body
  LetRec l binds body ->
    if l == target then Set.empty
    else Set.union
      ( foldl (\s (Tuple _ v) -> Set.union s (collectCtorFieldIdxs target v)) Set.empty
          (NEA.toArray binds)
      )
      (collectCtorFieldIdxs target body)
  other ->
    foldl (\s child -> Set.union s (collectCtorFieldIdxs target child)) Set.empty other

replaceCtorProjs :: Level -> Qualified Ident -> Map Int NeutralExpr -> NeutralExpr -> NeutralExpr
replaceCtorProjs target qual fieldExprs = go
  where
  go (NeutralExpr syntax) = case syntax of
    Accessor arg (GetCtorField _ _ _ _ _ idx)
      | isLocalLevel target arg
      , Just rep <- Map.lookup idx fieldExprs -> rep
    PrimOp (Op1 (OpIsTag tag) arg)
      | isLocalLevel target arg ->
          NeutralExpr (Lit (LitBoolean (tag == qual)))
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

-- | Direct field projection on a record literal when all dropped fields are cheap & pure.
tryProjectLitRecord :: NeutralExpr -> String -> Maybe NeutralExpr
tryProjectLitRecord target prop = case peel target of
  Lit (LitRecord props) ->
    let
      found = A.find (\(Prop k _) -> k == prop) props
      othersPure = A.all (\(Prop k v) -> k == prop || isCheapPure v) props
    in
      case found of
        Just (Prop _ v) | othersPure -> Just v
        _ -> Nothing
  _ -> Nothing

-- | Scalar-replace a `Let`-bound record literal when every use in `body` is a
-- | direct `GetProp` field projection and unused fields are cheap & pure.
tryElimRecordLet :: Level -> NeutralExpr -> NeutralExpr -> Maybe NeutralExpr
tryElimRecordLet lvl val body = case peel val of
  Lit (LitRecord props) | countLevel lvl body > 0 && allUsesAreRecordGetProp lvl body ->
    let
      usedKeys = collectRecordGetProps lvl body
      propMap = Map.fromFoldable (map (\(Prop k v) -> Tuple k v) props)
      allUsedPresent = A.all (\k -> Map.member k propMap) (A.fromFoldable usedKeys)
      unusedPure = A.all (\(Prop k v) -> Set.member k usedKeys || isCheapPure v) props
    in
      if not (allUsedPresent && unusedPure) then Nothing
      else
        let
          startLvl = max (maxLevel val) (maxLevel body) + 1
          built = foldl
            ( \acc (Prop k v) ->
                if not (Set.member k usedKeys) then acc
                else if isAtomicSafe v body then
                  acc { fieldExprs = Map.insert k v acc.fieldExprs }
                else
                  let
                    fLvl = Level acc.nextLvl
                  in
                    { nextLvl: acc.nextLvl + 1
                    , frames: A.snoc acc.frames { ident: Nothing, level: fLvl, value: v }
                    , fieldExprs: Map.insert k (NeutralExpr (Local Nothing fLvl)) acc.fieldExprs
                    }
            )
            { nextLvl: startLvl, frames: [], fieldExprs: Map.empty }
            props
          rewritten = replaceRecordGetProps lvl built.fieldExprs body
        in
          Just (rewrapLetFrames built.frames rewritten)
  _ -> Nothing

allUsesAreRecordGetProp :: Level -> NeutralExpr -> Boolean
allUsesAreRecordGetProp target (NeutralExpr syntax) = case syntax of
  Local _ l -> l /= target
  Accessor arg (GetProp _) | isLocalLevel target arg -> true
  Let _ l val body ->
    allUsesAreRecordGetProp target val && (l == target || allUsesAreRecordGetProp target body)
  EffectBind _ l val body ->
    allUsesAreRecordGetProp target val && (l == target || allUsesAreRecordGetProp target body)
  Abs params body ->
    A.any (\(Tuple _ l) -> l == target) (NEA.toArray params) || allUsesAreRecordGetProp target body
  UncurriedAbs params body ->
    A.any (\(Tuple _ l) -> l == target) params || allUsesAreRecordGetProp target body
  UncurriedEffectAbs params body ->
    A.any (\(Tuple _ l) -> l == target) params || allUsesAreRecordGetProp target body
  LetRec l binds body ->
    l == target ||
      ( A.all (\(Tuple _ v) -> allUsesAreRecordGetProp target v) (NEA.toArray binds) &&
          allUsesAreRecordGetProp target body
      )
  other ->
    foldl (\acc child -> acc && allUsesAreRecordGetProp target child) true other

collectRecordGetProps :: Level -> NeutralExpr -> Set String
collectRecordGetProps target (NeutralExpr syntax) = case syntax of
  Accessor arg (GetProp k) | isLocalLevel target arg -> Set.singleton k
  Let _ l val body ->
    Set.union (collectRecordGetProps target val)
      (if l == target then Set.empty else collectRecordGetProps target body)
  EffectBind _ l val body ->
    Set.union (collectRecordGetProps target val)
      (if l == target then Set.empty else collectRecordGetProps target body)
  Abs params body ->
    if A.any (\(Tuple _ l) -> l == target) (NEA.toArray params) then Set.empty
    else collectRecordGetProps target body
  UncurriedAbs params body ->
    if A.any (\(Tuple _ l) -> l == target) params then Set.empty
    else collectRecordGetProps target body
  UncurriedEffectAbs params body ->
    if A.any (\(Tuple _ l) -> l == target) params then Set.empty
    else collectRecordGetProps target body
  LetRec l binds body ->
    if l == target then Set.empty
    else Set.union
      ( foldl (\s (Tuple _ v) -> Set.union s (collectRecordGetProps target v)) Set.empty
          (NEA.toArray binds)
      )
      (collectRecordGetProps target body)
  other ->
    foldl (\s child -> Set.union s (collectRecordGetProps target child)) Set.empty other

replaceRecordGetProps :: Level -> Map String NeutralExpr -> NeutralExpr -> NeutralExpr
replaceRecordGetProps target fieldExprs = go
  where
  go (NeutralExpr syntax) = case syntax of
    Accessor arg (GetProp k)
      | isLocalLevel target arg
      , Just rep <- Map.lookup k fieldExprs -> rep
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

-- | Lower saturated `Effect.Ref` and `ST.Internal.modifyImpl`/`modify'` calls
-- | directly to `PrimEffect`, eliminating FFI wrappers, closures and `{state, value}` boxes.
tryLowerEffectRef :: NeutralExpr -> Maybe NeutralExpr
tryLowerEffectRef expr =
  let
    Tuple head args = flattenNeutralCall expr
    nextL = maxLevel expr + 1
    isLocal e = case peel e of
      Local _ _ -> true
      _ -> false
    isLocalOrAbs e = case peel e of
      Local _ _ -> true
      Abs _ _ -> true
      UncurriedAbs _ _ -> true
      _ -> false
    bindIf cond lvl e body =
      if cond then body else NeutralExpr (Let Nothing lvl e body)
  in
    case peel head, args of
      Var (Qualified (Just (ModuleName "Effect.Ref")) (Ident name)), [ val ]
        | name == "_new" || name == "new" ->
            Just (NeutralExpr (PrimEffect (EffectRefNew val)))

      Var (Qualified (Just (ModuleName "Effect.Ref")) (Ident "read")), [ ref ] ->
        Just (NeutralExpr (PrimEffect (EffectRefRead ref)))

      Var (Qualified (Just (ModuleName "Effect.Ref")) (Ident "write")), [ val, ref ] ->
        let
          lVal = Level nextL
          lRef = Level (nextL + 1)
          lW = Level (nextL + 2)
          refLocal = isLocal ref
          valExpr = if refLocal then val else NeutralExpr (Local Nothing lVal)
          refExpr = if refLocal then ref else NeutralExpr (Local Nothing lRef)
          core =
            NeutralExpr
              ( EffectBind Nothing lW
                  (NeutralExpr (PrimEffect (EffectRefWrite refExpr valExpr)))
                  (NeutralExpr (EffectPure (NeutralExpr PrimUndefined)))
              )
        in
          Just (bindIf refLocal lVal val (bindIf refLocal lRef ref core))

      Var (Qualified (Just (ModuleName "Effect.Ref")) (Ident "modify_")), [ f, ref ] ->
        let
          lF = Level nextL
          lRef = Level (nextL + 1)
          lCur = Level (nextL + 2)
          lW = Level (nextL + 3)
          fDirect = isLocalOrAbs f
          refLocal = isLocal ref
          fExpr = if fDirect then f else NeutralExpr (Local Nothing lF)
          refExpr = if refLocal then ref else NeutralExpr (Local Nothing lRef)
          core =
            NeutralExpr
              ( EffectBind Nothing lCur (NeutralExpr (PrimEffect (EffectRefRead refExpr)))
                  ( NeutralExpr
                      ( EffectBind Nothing lW
                          ( NeutralExpr
                              ( PrimEffect
                                  ( EffectRefWrite refExpr
                                      ( NeutralExpr
                                          ( App fExpr
                                              (NEA.singleton (NeutralExpr (Local Nothing lCur)))
                                          )
                                      )
                                  )
                              )
                          )
                          (NeutralExpr (EffectPure (NeutralExpr PrimUndefined)))
                      )
                  )
              )
        in
          Just (bindIf fDirect lF f (bindIf refLocal lRef ref core))

      Var (Qualified (Just (ModuleName "Effect.Ref")) (Ident "modify")), [ f, ref ] ->
        let
          lF = Level nextL
          lRef = Level (nextL + 1)
          lCur = Level (nextL + 2)
          lNext = Level (nextL + 3)
          lW = Level (nextL + 4)
          fDirect = isLocalOrAbs f
          refLocal = isLocal ref
          fExpr = if fDirect then f else NeutralExpr (Local Nothing lF)
          refExpr = if refLocal then ref else NeutralExpr (Local Nothing lRef)
          core =
            NeutralExpr
              ( EffectBind Nothing lCur (NeutralExpr (PrimEffect (EffectRefRead refExpr)))
                  ( NeutralExpr
                      ( Let Nothing lNext
                          ( NeutralExpr
                              (App fExpr (NEA.singleton (NeutralExpr (Local Nothing lCur))))
                          )
                          ( NeutralExpr
                              ( EffectBind Nothing lW
                                  ( NeutralExpr
                                      ( PrimEffect
                                          ( EffectRefWrite refExpr
                                              (NeutralExpr (Local Nothing lNext))
                                          )
                                      )
                                  )
                                  (NeutralExpr (EffectPure (NeutralExpr (Local Nothing lNext))))
                              )
                          )
                      )
                  )
              )
        in
          Just (bindIf fDirect lF f (bindIf refLocal lRef ref core))

      Var (Qualified (Just (ModuleName modName)) (Ident name)), [ f, ref ]
        | (modName == "Effect.Ref" || modName == "Control.Monad.ST.Internal")
        , (name == "modifyImpl" || name == "modify'") ->
            let
              lF = Level nextL
              lRef = Level (nextL + 1)
              lCur = Level (nextL + 2)
              lRes = Level (nextL + 3)
              lW = Level (nextL + 4)
              fDirect = isLocalOrAbs f
              refLocal = isLocal ref
              fExpr = if fDirect then f else NeutralExpr (Local Nothing lF)
              refExpr = if refLocal then ref else NeutralExpr (Local Nothing lRef)
              resLocal = NeutralExpr (Local Nothing lRes)
              core =
                NeutralExpr
                  ( EffectBind Nothing lCur (NeutralExpr (PrimEffect (EffectRefRead refExpr)))
                      ( NeutralExpr
                          ( Let Nothing lRes
                              ( NeutralExpr
                                  (App fExpr (NEA.singleton (NeutralExpr (Local Nothing lCur))))
                              )
                              ( NeutralExpr
                                  ( EffectBind Nothing lW
                                      ( NeutralExpr
                                          ( PrimEffect
                                              ( EffectRefWrite refExpr
                                                  ( NeutralExpr
                                                      (Accessor resLocal (GetProp "state"))
                                                  )
                                              )
                                          )
                                      )
                                      ( NeutralExpr
                                          ( EffectPure
                                              (NeutralExpr (Accessor resLocal (GetProp "value")))
                                          )
                                      )
                                  )
                              )
                          )
                      )
                  )
            in
              Just (bindIf fDirect lF f (bindIf refLocal lRef ref core))

      _, _ -> Nothing

ordTagOf :: Qualified Ident -> Maybe BackendOperatorOrd
ordTagOf = case _ of
  Qualified (Just (ModuleName "Data.Ordering")) (Ident "LT") -> Just OpLt
  Qualified (Just (ModuleName "Data.Ordering")) (Ident "GT") -> Just OpGt
  Qualified (Just (ModuleName "Data.Ordering")) (Ident "EQ") -> Just OpEq
  _ -> Nothing

allUsesAreOrdTag :: Level -> NeutralExpr -> Boolean
allUsesAreOrdTag target (NeutralExpr syntax) = case syntax of
  Local _ l -> l /= target
  PrimOp (Op1 (OpIsTag tag) arg)
    | Just _ <- ordTagOf tag
    , Local _ l <- peel arg
    , l == target -> true
  Let _ l val body ->
    allUsesAreOrdTag target val && (l == target || allUsesAreOrdTag target body)
  EffectBind _ l val body ->
    allUsesAreOrdTag target val && (l == target || allUsesAreOrdTag target body)
  Abs params body ->
    A.any (\(Tuple _ l) -> l == target) (NEA.toArray params) || allUsesAreOrdTag target body
  UncurriedAbs params body ->
    A.any (\(Tuple _ l) -> l == target) params || allUsesAreOrdTag target body
  UncurriedEffectAbs params body ->
    A.any (\(Tuple _ l) -> l == target) params || allUsesAreOrdTag target body
  LetRec l binds body ->
    l == target ||
      ( A.all (\(Tuple _ v) -> allUsesAreOrdTag target v) (NEA.toArray binds) && allUsesAreOrdTag
          target
          body
      )
  other ->
    foldl (\acc child -> acc && allUsesAreOrdTag target child) true other

replaceOrdTags
  :: Level
  -> (BackendOperatorOrd -> BackendOperator2)
  -> NeutralExpr
  -> NeutralExpr
  -> NeutralExpr
  -> NeutralExpr
replaceOrdTags target op left right = go
  where
  go (NeutralExpr syntax) = case syntax of
    PrimOp (Op1 (OpIsTag tag) arg)
      | Just cmpOp <- ordTagOf tag
      , Local _ l <- peel arg
      , l == target ->
          NeutralExpr (PrimOp (Op2 (op cmpOp) left right))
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

isAtomicSafe :: NeutralExpr -> NeutralExpr -> Boolean
isAtomicSafe e body = case peel e of
  Lit (LitInt _) -> true
  Lit (LitNumber _) -> true
  Lit (LitBoolean _) -> true
  Lit (LitChar _) -> true
  Lit (LitString _) -> true
  Local _ l -> not (bindsLevel l body)
  _ -> false

bindsLevel :: Level -> NeutralExpr -> Boolean
bindsLevel target (NeutralExpr syntax) = case syntax of
  Let _ l val body -> l == target || bindsLevel target val || bindsLevel target body
  EffectBind _ l val body -> l == target || bindsLevel target val || bindsLevel target body
  Abs params body -> A.any (\(Tuple _ l) -> l == target) (NEA.toArray params) || bindsLevel target
    body
  UncurriedAbs params body -> A.any (\(Tuple _ l) -> l == target) params || bindsLevel target body
  UncurriedEffectAbs params body -> A.any (\(Tuple _ l) -> l == target) params || bindsLevel target
    body
  LetRec l binds body ->
    l == target || A.any (\(Tuple _ v) -> bindsLevel target v) (NEA.toArray binds) || bindsLevel
      target
      body
  other -> foldl (\acc child -> acc || bindsLevel target child) false other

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

freeLevels :: NeutralExpr -> Set Level
freeLevels = go Set.empty
  where
  go bound (NeutralExpr syntax) = case syntax of
    Local _ l -> if Set.member l bound then Set.empty else Set.singleton l
    Let _ l val body -> Set.union (go bound val) (go (Set.insert l bound) body)
    EffectBind _ l val body -> Set.union (go bound val) (go (Set.insert l bound) body)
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
        Set.union
          (foldl (\s (Tuple _ v) -> Set.union s (go bound' v)) Set.empty (NEA.toArray binds))
          (go bound' body)
    other -> foldl (\s child -> Set.union s (go bound child)) Set.empty other
