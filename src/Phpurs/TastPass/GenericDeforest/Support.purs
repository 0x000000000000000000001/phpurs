-- | Shared types, syntax helpers and dictionary hoisting for generic
-- | deforestation.
module Phpurs.TastPass.GenericDeforest.Support
  ( CtorRep
  , DeforestEntry
  , Env
  , FieldAccess
  , FieldOp
  , GenericShape(..)
  , HoistedDicts
  , LetFrame
  , PathStep(..)
  , RepVal(..)
  , applyArgs
  , collectFlatApps
  , findProp
  , hoistFieldDicts
  , maxDictLevel
  , maxLevel
  , peel
  , readField
  , resolveAlias
  , rewrapLetFrames
  ) where

import Prelude

import Data.Array as A
import Data.Array.NonEmpty as NEA
import Data.Foldable (foldl, foldr)
import Data.Map (Map)
import Data.Map as Map
import Data.Maybe (Maybe(..))
import Data.Newtype (unwrap)
import Data.Tuple (Tuple(..))
import PureScript.Backend.Optimizer.CoreFn
  ( ConstructorType(..)
  , Ident(..)
  , ModuleName
  , Prop(..)
  , ProperName
  , Qualified(..)
  )
import PureScript.Backend.Optimizer.Semantics (NeutralExpr(..))
import PureScript.Backend.Optimizer.Syntax
  ( BackendAccessor(..)
  , BackendSyntax(..)
  , Level(..)
  )
import PureScript.Backend.Optimizer.Syntax as Syn

data PathStep
  = GoInl
  | GoInr

derive instance Eq PathStep
derive instance Ord PathStep

type FieldAccess =
  { ctorQual :: Qualified Ident
  , tyName :: ProperName
  , ctorIdent :: Ident
  , prop :: String
  , idx :: Int
  }

data RepVal
  = RepNoArgs
  | RepField FieldAccess
  | RepProduct RepVal RepVal

type CtorRep =
  { ctorQual :: Qualified Ident
  , sumPath :: Array PathStep
  , repVal :: RepVal
  }

data GenericShape
  = MultiCtor (Array CtorRep)
  | SingleCtor RepVal

type Env =
  { modName :: ModuleName
  , topBindings :: Map Ident NeutralExpr
  , genericMap :: Map Ident GenericShape
  , locals :: Map Level NeutralExpr
  }

type FieldOp =
  { field :: FieldAccess
  , dict :: NeutralExpr
  }

type DeforestEntry =
  { ctorQual :: Maybe (Qualified Ident)
  , ctorName :: String
  , ops :: Array FieldOp
  }

type LetFrame =
  { ident :: Maybe Ident
  , level :: Level
  , value :: NeutralExpr
  }

type HoistedDicts =
  { nextLvl :: Int
  , frames :: Array LetFrame
  , items :: Array DeforestEntry
  }

peel :: NeutralExpr -> BackendSyntax NeutralExpr
peel (NeutralExpr (Typed _ inner)) = peel inner
peel (NeutralExpr (Syn.TypeApp inner _)) = peel inner
peel (NeutralExpr s) = s

collectFlatApps :: NeutralExpr -> Tuple NeutralExpr (Array NeutralExpr)
collectFlatApps e = case peel e of
  App fn args ->
    let
      Tuple h earlier = collectFlatApps fn
    in
      Tuple h (earlier <> NEA.toArray args)
  _ -> Tuple e []

findProp :: String -> Array (Prop NeutralExpr) -> Maybe NeutralExpr
findProp name = A.findMap (\(Prop k v) -> if k == name then Just v else Nothing)

resolveAlias :: Int -> Env -> NeutralExpr -> Maybe NeutralExpr
resolveAlias fuel env e
  | fuel <= 0 = Nothing
  | otherwise = case peel e of
      Var (Qualified (Just m) ident) | m == env.modName ->
        Map.lookup ident env.topBindings
      Local _ lvl ->
        Map.lookup lvl env.locals
      _ -> Nothing

-- | Hoist non-trivial field dictionaries outside any returned closure so
-- | dictionary expressions are evaluated eagerly and at most once.
hoistFieldDicts :: Int -> Array DeforestEntry -> HoistedDicts
hoistFieldDicts startLvl entries =
  foldl stepEntry { nextLvl: startLvl, frames: [], items: [] } entries
  where
  stepEntry acc entry =
    let
      resOps = foldl stepOp { nextLvl: acc.nextLvl, frames: acc.frames, ops: [] } entry.ops
    in
      { nextLvl: resOps.nextLvl
      , frames: resOps.frames
      , items: A.snoc acc.items (entry { ops = resOps.ops })
      }
  stepOp acc op =
    if isSimpleDict op.dict then
      acc { ops = A.snoc acc.ops op }
    else
      let
        lvl = Level acc.nextLvl
        id = Just (Ident ("__gd_dict_" <> show (A.length acc.frames)))
        frame = { ident: id, level: lvl, value: op.dict }
      in
        { nextLvl: acc.nextLvl + 1
        , frames: A.snoc acc.frames frame
        , ops: A.snoc acc.ops (op { dict = NeutralExpr (Local id lvl) })
        }

isSimpleDict :: NeutralExpr -> Boolean
isSimpleDict e = case peel e of
  Var _ -> true
  Local _ _ -> true
  _ -> false

readField :: NeutralExpr -> FieldAccess -> NeutralExpr
readField obj f = NeutralExpr
  (Accessor obj (GetCtorField f.ctorQual SumType f.tyName f.ctorIdent f.prop f.idx))

applyArgs :: NeutralExpr -> Array NeutralExpr -> NeutralExpr
applyArgs fn args = case NEA.fromArray args of
  Just neArgs -> NeutralExpr (App fn neArgs)
  Nothing -> fn

rewrapLetFrames :: Array LetFrame -> NeutralExpr -> NeutralExpr
rewrapLetFrames frames body =
  foldr (\f acc -> NeutralExpr (Let f.ident f.level f.value acc)) body frames

maxDictLevel :: Array FieldOp -> Int
maxDictLevel = foldl (\m op -> max m (maxLevel op.dict)) 0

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
