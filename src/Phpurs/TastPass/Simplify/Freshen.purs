-- | Monotonic binder alpha-renaming (`State Int`) for `Phpurs.TastPass.Simplify`.
-- | Ensures multiple inlined copies of an expression never share lexical levels.
module Phpurs.TastPass.Simplify.Freshen
  ( freshLevel
  , freshenAbsM
  , freshenBindersM
  ) where

import Prelude

import Control.Monad.State (State, get, modify_)
import Data.Array as A
import Data.Array.NonEmpty as NEA
import Data.Foldable (foldM)
import Data.List (List(..))
import Data.List as List
import Data.Map (Map)
import Data.Map as Map
import Data.Maybe (Maybe(..))
import Data.Traversable (traverse)
import Data.Tuple (Tuple(..))
import Phpurs.TastPass.Common.NeutralExpr (Binder)
import PureScript.Backend.Optimizer.Semantics (NeutralExpr(..))
import PureScript.Backend.Optimizer.Syntax (BackendSyntax(..), Level(..))

freshLevel :: State Int Level
freshLevel = do
  n <- get
  modify_ (_ + 1)
  pure (Level n)

freshenPair :: Map Binder Level -> Binder -> State Int (Tuple (Map Binder Level) Binder)
freshenPair env b@(Tuple mbId _) = do
  l' <- freshLevel
  pure (Tuple (Map.insert b l' env) (Tuple mbId l'))

freshenBindersArr
  :: Map Binder Level -> Array Binder -> State Int (Tuple (Map Binder Level) (Array Binder))
freshenBindersArr env0 bs = do
  Tuple env' rev <- foldM step (Tuple env0 Nil) bs
  pure (Tuple env' (A.fromFoldable (List.reverse rev)))
  where
  step (Tuple env acc) b = do
    Tuple env' b' <- freshenPair env b
    pure (Tuple env' (Cons b' acc))

freshenBindersNea
  :: Map Binder Level
  -> NEA.NonEmptyArray Binder
  -> State Int (Tuple (Map Binder Level) (NEA.NonEmptyArray Binder))
freshenBindersNea env0 ps = case A.uncons (NEA.toArray ps) of
  Nothing -> pure (Tuple env0 ps)
  Just { head, tail } -> do
    Tuple env1 h' <- freshenPair env0 head
    Tuple env2 t' <- freshenBindersArr env1 tail
    pure (Tuple env2 (NEA.cons' h' t'))

-- | Alpha-rename all binders introduced inside an expression to fresh levels
-- | using a monotonic `State Int` counter so multiple inlined copies never collide.
freshenBindersM :: NeutralExpr -> State Int NeutralExpr
freshenBindersM = freshenWithEnv Map.empty

-- | Alpha-rename an `Abs` directly into `(freshParams, freshBody)` without
-- | wrapping/unwrapping an intermediate `NeutralExpr`.
freshenAbsM
  :: NEA.NonEmptyArray Binder
  -> NeutralExpr
  -> State Int (Tuple (NEA.NonEmptyArray Binder) NeutralExpr)
freshenAbsM params body = do
  Tuple env' ps' <- freshenBindersNea Map.empty params
  body' <- freshenWithEnv env' body
  pure (Tuple ps' body')

freshenWithEnv :: Map Binder Level -> NeutralExpr -> State Int NeutralExpr
freshenWithEnv env (NeutralExpr syntax) = case syntax of
  Local mbId l ->
    case Map.lookup (Tuple mbId l) env of
      Just l' -> pure (NeutralExpr (Local mbId l'))
      Nothing -> pure (NeutralExpr (Local mbId l))
  Let ident l v b -> do
    v' <- freshenWithEnv env v
    l' <- freshLevel
    b' <- freshenWithEnv (Map.insert (Tuple ident l) l' env) b
    pure (NeutralExpr (Let ident l' v' b'))
  EffectBind ident l v b -> do
    v' <- freshenWithEnv env v
    l' <- freshLevel
    b' <- freshenWithEnv (Map.insert (Tuple ident l) l' env) b
    pure (NeutralExpr (EffectBind ident l' v' b'))
  Abs params b -> do
    Tuple env' ps' <- freshenBindersNea env params
    b' <- freshenWithEnv env' b
    pure (NeutralExpr (Abs ps' b'))
  UncurriedAbs params b -> do
    Tuple env' ps' <- freshenBindersArr env params
    b' <- freshenWithEnv env' b
    pure (NeutralExpr (UncurriedAbs ps' b'))
  UncurriedEffectAbs params b -> do
    Tuple env' ps' <- freshenBindersArr env params
    b' <- freshenWithEnv env' b
    pure (NeutralExpr (UncurriedEffectAbs ps' b'))
  LetRec l binds b -> do
    l' <- freshLevel
    let
      env' = A.foldl (\acc (Tuple id _) -> Map.insert (Tuple (Just id) l) l' acc) env
        (NEA.toArray binds)
    binds' <- traverse (\(Tuple id v) -> Tuple id <$> freshenWithEnv env' v) binds
    b' <- freshenWithEnv env' b
    pure (NeutralExpr (LetRec l' binds' b'))
  other -> NeutralExpr <$> traverse (freshenWithEnv env) other
