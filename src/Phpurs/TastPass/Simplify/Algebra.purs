-- | Application-level algebraic simplifications: beta reduction, `const`
-- | lowering, string length zero checks, fold callback eta-expansion, and
-- | known partial-application flattening.
module Phpurs.TastPass.Simplify.Algebra
  ( BetaReduced(..)
  , betaReduceApp
  , flattenKnownPartialApp
  , liftLetOutOfApp
  , simplifyStringLenZeroCmp
  , tryCopyPropLocal
  , tryEtaExpandFoldCallback
  , tryFoldIntPrimOp
  , tryFoldStringLen
  , tryLowerCoerce
  , tryLowerConst
  ) where

import Prelude

import Data.Array as A
import Data.Array.NonEmpty as NEA
import Data.Foldable (foldl)
import Data.Map as Map
import Data.Maybe (Maybe(..))
import Data.Set as Set
import Data.String.CodeUnits as SCU
import Data.Tuple (Tuple(..))
import Phpurs.TastPass.Common.NeutralExpr (Binder, LetFrame, collectFlatApps, peel, rewrapLetFrames)
import Phpurs.TastPass.Common.Scope
  ( allNonShadowedTracking
  , freeLevels
  , hasFreeLevel
  , maxLevel
  , renameLevel
  , renameLevelWithIdent
  )
import Phpurs.TastPass.Simplify.Support
  ( SimplifyCtx
  , isPureAllocOrAtom
  , isStrictAtomicPure
  )
import PureScript.Backend.Optimizer.CoreFn (Ident(..), Literal(..), ModuleName(..), Qualified(..))
import PureScript.Backend.Optimizer.Semantics (NeutralExpr(..))
import PureScript.Backend.Optimizer.Syntax
  ( BackendAccessor(..)
  , BackendOperator(..)
  , BackendOperator2(..)
  , BackendOperatorNum(..)
  , BackendOperatorOrd(..)
  , BackendSyntax(..)
  , Level(..)
  )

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

liftLetOutOfApp
  :: NeutralExpr
  -> NEA.NonEmptyArray NeutralExpr
  -> Maybe { ident :: Maybe Ident, level :: Level, value :: NeutralExpr, inner :: NeutralExpr }
liftLetOutOfApp fn args = case peel fn of
  Let ident lvl val inner ->
    if NEA.any (hasFreeLevel lvl) args then Nothing
    else Just { ident, level: lvl, value: val, inner }
  _ -> Nothing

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
              if isPureAllocOrAtom b then Just core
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

extractCheapConstLetFrames :: NeutralExpr -> Tuple (Array LetFrame) NeutralExpr
extractCheapConstLetFrames e = case peel e of
  Let ident lvl val body | isCheapConstVal val ->
    let
      Tuple rest inner = extractCheapConstLetFrames body
    in
      Tuple (A.cons { ident, level: lvl, value: val } rest) inner
  _ -> Tuple [] e

isCheapConstVal :: NeutralExpr -> Boolean
isCheapConstVal e = case peel e of
  Local _ _ -> true
  Lit _ -> true
  Var (Qualified (Just (ModuleName "Data.Unit")) (Ident "unit")) -> true
  Accessor t (GetCtorField _ _ _ _ _ _) -> case peel t of
    Local _ _ -> true
    _ -> false
  _ -> false

isImmediateConstArg :: NeutralExpr -> Boolean
isImmediateConstArg e = case peel e of
  Abs _ _ -> true
  UncurriedAbs _ _ -> true
  Local _ _ -> true
  Var _ -> true
  Lit _ -> true
  _ -> false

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

-- | Structured result of beta-reducing `App (Abs params body) args` so the
-- | driver can step only the newly created `Let`/`App` nodes without
-- | re-traversing the already-simplified `args` and `body`.
data BetaReduced
  = BetaExact (Array (Tuple Binder NeutralExpr)) NeutralExpr
  | BetaOver (Array (Tuple Binder NeutralExpr)) NeutralExpr (NEA.NonEmptyArray NeutralExpr)

betaReduceApp :: NeutralExpr -> NEA.NonEmptyArray NeutralExpr -> Maybe BetaReduced
betaReduceApp fn argsNea = case peel fn of
  Abs params body ->
    let
      ps = NEA.toArray params
      args = NEA.toArray argsNea
      pLen = A.length ps
      aLen = A.length args
      k = min pLen aLen
      supplied = A.take k ps
      argFvs = foldl (\acc a -> Set.union acc (freeLevels a)) Set.empty args
      needsFresh = A.any (\(Tuple _ l) -> Set.member l argFvs) supplied
      Tuple safeSupplied safeBody =
        if not needsFresh then Tuple supplied body
        else
          let
            start = max (maxLevel fn) (foldl (\m a -> max m (maxLevel a)) 0 args) + 1
            step acc (Tuple mbId oldLvl) =
              if Set.member oldLvl argFvs then
                let
                  fresh = Level acc.next
                in
                  { next: acc.next + 1
                  , bs: A.snoc acc.bs (Tuple mbId fresh)
                  , body: renameLevel oldLvl fresh acc.body
                  }
              else acc { bs = A.snoc acc.bs (Tuple mbId oldLvl) }
            res = foldl step { next: start, bs: [], body } supplied
          in
            Tuple res.bs res.body
    in
      if pLen == aLen then
        Just (BetaExact (A.zip safeSupplied args) safeBody)
      else if pLen > aLen then
        (\remParams -> BetaExact (A.zip safeSupplied args) (NeutralExpr (Abs remParams safeBody)))
          <$> NEA.fromArray (A.drop aLen ps)
      else
        (\remArgs -> BetaOver (A.zip safeSupplied (A.take pLen args)) safeBody remArgs)
          <$> NEA.fromArray (A.drop pLen args)
  _ -> Nothing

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

-- | Capture-avoiding local-to-local copy propagation: `let y = x in body` ->
-- | `body[y := x]` whenever no free occurrence of `y` in `body` falls under a
-- | shadowing rebinding of `x`.
tryCopyPropLocal :: Level -> NeutralExpr -> NeutralExpr -> Maybe NeutralExpr
tryCopyPropLocal lvl val body = case peel val of
  Local srcId srcLvl
    | srcLvl == lvl || isUnshadowed lvl srcLvl body ->
        Just (renameLevelWithIdent lvl srcId srcLvl body)
  _ -> Nothing
  where
  isUnshadowed target src = go false
    where
    tracked = Set.singleton src
    go shadowed (NeutralExpr syntax) = case syntax of
      Local _ l | l == target -> not shadowed
      other -> allNonShadowedTracking target tracked shadowed go other

-- | Lower `Safe.Coerce.coerce` and `Unsafe.Coerce.unsafeCoerce` (zero-cost
-- | runtime identities) so downstream composition and beta-reduction fuse.
tryLowerCoerce :: ModuleName -> NeutralExpr -> Maybe NeutralExpr
tryLowerCoerce modName expr
  | modName == ModuleName "Safe.Coerce" || modName == ModuleName "Unsafe.Coerce" = Nothing
  | otherwise =
      let
        Tuple head allArgs = collectFlatApps expr
      in
        case peel head of
          Var (Qualified (Just (ModuleName "Safe.Coerce")) (Ident "coerce")) ->
            case A.index allArgs 0, A.index allArgs 1 of
              Just dict, Just x ->
                let
                  core = case NEA.fromArray (A.drop 2 allArgs) of
                    Just rest -> NeutralExpr (App x rest)
                    Nothing -> x
                in
                  if isPureAllocOrAtom dict then Just core
                  else Just (NeutralExpr (Let Nothing (Level (maxLevel expr + 1)) dict core))
              Just dict, Nothing ->
                let
                  base = maxLevel expr + 1
                  xLvl = Level base
                  idFn = NeutralExpr
                    ( Abs (NEA.singleton (Tuple (Just (Ident "__coerce_x")) xLvl))
                        (NeutralExpr (Local (Just (Ident "__coerce_x")) xLvl))
                    )
                in
                  if isPureAllocOrAtom dict then Just idFn
                  else Just (NeutralExpr (Let Nothing (Level (base + 1)) dict idFn))
              _, _ -> Nothing
          Var (Qualified (Just (ModuleName "Unsafe.Coerce")) (Ident "unsafeCoerce")) ->
            case A.index allArgs 0 of
              Just x ->
                Just case NEA.fromArray (A.drop 1 allArgs) of
                  Just rest -> NeutralExpr (App x rest)
                  Nothing -> x
              Nothing -> Nothing
          _ -> Nothing

-- | Constant-fold `Data.String.CodeUnits.length` on string literals using exact
-- | UTF-16 code-unit length.
tryFoldStringLen :: ModuleName -> NeutralExpr -> Maybe NeutralExpr
tryFoldStringLen modName expr
  | modName == ModuleName "Data.String.CodeUnits" = Nothing
  | otherwise = case peel expr of
      App fn args
        | [ sArg ] <- NEA.toArray args
        , Var (Qualified (Just (ModuleName "Data.String.CodeUnits")) (Ident "length")) <- peel fn
        , Lit (LitString s) <- peel sArg ->
            Just (NeutralExpr (Lit (LitInt (SCU.length s))))
      _ -> Nothing

-- | Constant-fold 32-bit `Int` arithmetic primitive operators on literal ints.
tryFoldIntPrimOp :: BackendOperator2 -> NeutralExpr -> NeutralExpr -> Maybe NeutralExpr
tryFoldIntPrimOp op left right = case peel left, peel right of
  Lit (LitInt a), Lit (LitInt b) -> case op of
    OpIntNum OpAdd -> Just (NeutralExpr (Lit (LitInt (a + b))))
    OpIntNum OpSubtract -> Just (NeutralExpr (Lit (LitInt (a - b))))
    OpIntNum OpMultiply -> Just (NeutralExpr (Lit (LitInt (a * b))))
    _ -> Nothing
  _, _ -> Nothing
