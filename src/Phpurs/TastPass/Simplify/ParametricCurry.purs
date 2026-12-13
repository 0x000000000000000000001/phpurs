-- | Parametric rank-2 handler-record currying using the typed IR (`ExprType`):
-- | when a function `\env run -> run { k1: \p -> e1(env, p), ..., km: \p -> em(env, p) }`
-- | invokes a universally quantified dispatcher `run :: forall r. { k_i :: a_i -> r } -> r`
-- | (where `r` appears strictly as the handler return type and final result type),
-- | Wadler's free theorem guarantees instantiating `r := Env -> Ret` is sound:
-- | `(run { k1: \p -> \env -> e1(env, p), ... }) env`.
-- | The handler record becomes closed so `HoistCafs` hoists it to a static CAF,
-- | cutting per-call heap allocations from `m + 1` objects down to 1 closure.
module Phpurs.TastPass.Simplify.ParametricCurry
  ( tryParametricHandlerCurry
  ) where

import Prelude

import Data.Array as A
import Data.Array.NonEmpty as NEA
import Data.Foldable (all, any, foldl)
import Data.Map (Map)
import Data.Map as Map
import Data.Maybe (Maybe(..))
import Data.Set (Set)
import Data.Set as Set
import Data.Traversable (traverse)
import Data.Tuple (Tuple(..))
import Phpurs.TastPass.Common.NeutralExpr (Binder, LetFrame, extractLetFrames, peel)
import Phpurs.TastPass.Common.Scope (countLevelCap, freeLevels, hasFreeLevel, maxLevel, renameLevel)
import PureScript.Backend.Optimizer.CoreFn (ExprType(..), Ident, Literal(..), Prop(..))
import PureScript.Backend.Optimizer.CoreFn as CoreFn
import PureScript.Backend.Optimizer.Semantics (NeutralExpr(..))
import PureScript.Backend.Optimizer.Syntax (BackendSyntax(..), Level(..))
import PureScript.Backend.Optimizer.Syntax as Syn

tryParametricHandlerCurry :: NeutralExpr -> Maybe NeutralExpr
tryParametricHandlerCurry expr = do
  let outerArgTys = extractOuterArgTys expr
  case peel expr of
    Abs params body | NEA.length params >= 2 ->
      rewriteAbs outerArgTys params body
    _ -> Nothing

extractOuterArgTys :: NeutralExpr -> Array ExprType
extractOuterArgTys = go
  where
  go (NeutralExpr (Typed ty inner)) = case unwrapFunc ty of
    Just args -> args
    Nothing -> go inner
  go (NeutralExpr (Syn.TypeApp inner _)) = go inner
  go _ = []
  unwrapFunc (ForAll _ t) = unwrapFunc t
  unwrapFunc (Func args (Func more ret)) = unwrapFunc (Func (args <> more) ret)
  unwrapFunc (Func args (ForAll _ ret)) = unwrapFunc (Func args ret)
  unwrapFunc (Func args _) = Just args
  unwrapFunc _ = Nothing

rewriteAbs :: Array ExprType -> NEA.NonEmptyArray Binder -> NeutralExpr -> Maybe NeutralExpr
rewriteAbs outerArgTys params body = do
  let paramArr = NEA.toArray params
  let paramLvls = Set.fromFoldable (map (\(Tuple _ l) -> l) paramArr)
  let Tuple frames inner = extractLetFrames body
  case peel inner of
    App fn args
      | [ arg ] <- NEA.toArray args, Lit (LitRecord props) <- peel arg, A.length props >= 2 -> do
          Tuple runId runLvl <- case peel fn of
            Local mbId l | Set.member l paramLvls -> Just (Tuple mbId l)
            _ -> Nothing
          runIdx <- A.findIndex (\(Tuple _ l) -> l == runLvl) paramArr
          let outerRunTy = A.index outerArgTys runIdx
          if not (hasParametricHandlerType fn outerRunTy) then Nothing
          else do
            -- Inline single-use pure `Let`-bound closures into the handler record.
            let frameMap = collectSingleUseClosureFrames frames inner
            if Map.size frameMap /= A.length frames then Nothing
            else do
              handlers <- traverse (resolveHandler frameMap) props
              let allFvs = Set.unions (map _.fvs handlers)
              if Set.member runLvl allFvs then Nothing
              else
                case A.fromFoldable (Set.intersection allFvs paramLvls) of
                  [ envLvl ] | Set.size allFvs == 1 -> do
                    Tuple envId _ <- A.find (\(Tuple _ l) -> l == envLvl) paramArr
                    let baseLvl = maxLevel body + 1
                    let
                      curriedProps = A.mapWithIndex
                        (\i h -> Prop h.key (curryHandler envId envLvl (Level (baseLvl + i)) h))
                        handlers
                    let newRec = NeutralExpr (Lit (LitRecord curriedProps))
                    let
                      innerCall = NeutralExpr
                        (App (NeutralExpr (Local runId runLvl)) (NEA.singleton newRec))
                    let
                      outerCall = NeutralExpr
                        (App innerCall (NEA.singleton (NeutralExpr (Local envId envLvl))))
                    Just (NeutralExpr (Abs params outerCall))
                  _ -> Nothing
    _ -> Nothing

type ResolvedHandler =
  { key :: String
  , param :: Binder
  , hBody :: NeutralExpr
  , fvs :: Set Level
  }

collectSingleUseClosureFrames :: Array LetFrame -> NeutralExpr -> Map Level NeutralExpr
collectSingleUseClosureFrames frames inner =
  foldl addFrame Map.empty (A.mapWithIndex Tuple frames)
  where
  addFrame acc (Tuple idx f) = case peel f.value of
    Abs ps _ | NEA.length ps == 1 ->
      let
        laterUses = A.any (\g -> hasFreeLevel f.level g.value) (A.drop (idx + 1) frames)
        innerUses = countLevelCap 2 f.level inner
      in
        if not laterUses && innerUses == 1 then Map.insert f.level f.value acc
        else acc
    _ -> acc

resolveHandler :: Map Level NeutralExpr -> Prop NeutralExpr -> Maybe ResolvedHandler
resolveHandler frameMap (Prop key val) =
  let
    resolved = case peel val of
      Local _ l | Just lam <- Map.lookup l frameMap -> lam
      _ -> val
  in
    case peel resolved of
      Abs ps hBody | [ p@(Tuple _ pLvl) ] <- NEA.toArray ps ->
        Just { key, param: p, hBody, fvs: Set.delete pLvl (freeLevels hBody) }
      _ -> Nothing

curryHandler :: Maybe Ident -> Level -> Level -> ResolvedHandler -> NeutralExpr
curryHandler envId envLvl freshEnv h =
  let
    renamed = renameLevel envLvl freshEnv h.hBody
    innerLam = NeutralExpr (Abs (NEA.singleton (Tuple envId freshEnv)) renamed)
  in
    NeutralExpr (Abs (NEA.singleton h.param) innerLam)

-- | Verify `fn` (or the enclosing parameter type) carries `forall r. { k_i :: a_i -> r } -> r`
-- | with `r` appearing strictly as the return type of every handler and of `fn`.
hasParametricHandlerType :: NeutralExpr -> Maybe ExprType -> Boolean
hasParametricHandlerType fn outerTy =
  hasTypeOnExpr fn || case outerTy of
    Just t -> isRank2HandlerType t
    Nothing -> false
  where
  hasTypeOnExpr = case _ of
    NeutralExpr (Typed ty inner) -> isRank2HandlerType ty || hasTypeOnExpr inner
    NeutralExpr (Syn.TypeApp inner _) -> hasTypeOnExpr inner
    _ -> false

isRank2HandlerType :: ExprType -> Boolean
isRank2HandlerType = go Set.empty
  where
  go quantified = case _ of
    ForAll vars inner -> go (Set.union quantified (Set.fromFoldable vars)) inner
    Func [ Record (Row fields Nothing) ] (TypeVar r)
      | Set.member r quantified
      , A.length fields >= 2 ->
          all (\(Tuple _ fty) -> isHandlerFieldType r fty) fields
    _ -> false

isHandlerFieldType :: String -> ExprType -> Boolean
isHandlerFieldType r = case _ of
  Func argTys (TypeVar r') -> r == r' && not (any (mentionsTypeVar r) argTys)
  _ -> false

mentionsTypeVar :: String -> ExprType -> Boolean
mentionsTypeVar r = go
  where
  go = case _ of
    TypeVar v -> v == r
    ForAll vars t -> not (A.elem r vars) && go t
    Func args ret -> any go args || go ret
    Array t -> go t
    Record inner -> go inner
    Row fs mbTail -> any (\(Tuple _ t) -> go t) fs || case mbTail of
      Just t -> go t
      Nothing -> false
    CoreFn.TypeApp f args -> go f || any go args
    ADT _ _ args -> any go args
    _ -> false
