-- | Shared types, dictionary-tree parsing, representation zipping, and
-- | dictionary hoisting for generic deforestation.
module Phpurs.TastPass.GenericDeforest.Support
  ( ArgsTree(..)
  , CtorRep
  , DeforestEntry
  , Env
  , FieldAccess
  , FieldOp
  , GenericShape(..)
  , HoistedDicts
  , PathStep(..)
  , RepVal(..)
  , SumTree(..)
  , applyArgs
  , collectEntries
  , findProp
  , hoistFieldDicts
  , maxDictLevel
  , parseArgsTree
  , parseSumTree
  , readField
  , resolveAlias
  ) where

import Prelude

import Data.Array as A
import Data.Array.NonEmpty as NEA
import Data.Foldable (foldl)
import Data.Map (Map)
import Data.Map as Map
import Data.Maybe (Maybe(..))
import Data.Traversable (traverse)
import Data.Tuple (Tuple(..))
import Phpurs.TastPass.Common.NeutralExpr (LetFrame, collectFlatApps, peel)
import Phpurs.TastPass.Common.Scope (maxLevel)
import PureScript.Backend.Optimizer.CoreFn
  ( ConstructorType
  , Ident(..)
  , ModuleName(..)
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

data PathStep
  = GoInl
  | GoInr

derive instance Eq PathStep
derive instance Ord PathStep

type FieldAccess =
  { ctorQual :: Qualified Ident
  , ctorType :: ConstructorType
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

type HoistedDicts =
  { nextLvl :: Int
  , frames :: Array LetFrame
  , items :: Array DeforestEntry
  }

-- | Sum-of-constructors generic dictionary tree. Uninhabited (`NoConstructors`)
-- | dictionaries are rejected during parsing because no value can inhabit them.
data SumTree a
  = SumBranch (SumTree a) (SumTree a)
  | SumCtor a

data ArgsTree
  = ArgsProduct ArgsTree ArgsTree
  | ArgsField NeutralExpr
  | ArgsEmpty

findProp :: String -> Array (Prop NeutralExpr) -> Maybe NeutralExpr
findProp name = A.findMap (\(Prop k v) -> if k == name then Just v else Nothing)

resolveAlias :: Env -> NeutralExpr -> Maybe NeutralExpr
resolveAlias env e = case peel e of
  Var (Qualified (Just m) ident) | m == env.modName ->
    Map.lookup ident env.topBindings
  Local _ lvl ->
    Map.lookup lvl env.locals
  _ -> Nothing

parseSumTree
  :: forall a
   . String
  -> String
  -> String
  -> (Int -> Env -> Array NeutralExpr -> Maybe a)
  -> Int
  -> Env
  -> NeutralExpr
  -> Maybe (SumTree a)
parseSumTree modStr sumName ctorName parseLeaf = go
  where
  go fuel env e
    | fuel <= 0 = Nothing
    | otherwise =
        let
          Tuple head args = collectFlatApps e
        in
          case peel head, args of
            Var (Qualified (Just (ModuleName m)) (Ident i)), [ l, r ]
              | m == modStr && i == sumName ->
                  SumBranch <$> go (fuel - 1) env l <*> go (fuel - 1) env r
            Var (Qualified (Just (ModuleName m)) (Ident i)), leafArgs
              | m == modStr && i == ctorName ->
                  SumCtor <$> parseLeaf (fuel - 1) env leafArgs
            _, [] -> resolveAlias env e >>= go (fuel - 1) env
            _, _ -> Nothing

parseArgsTree :: String -> String -> Int -> Env -> NeutralExpr -> Maybe ArgsTree
parseArgsTree modStr prefix = go
  where
  prodName = prefix <> "Product"
  argName = prefix <> "Argument"
  noArgsName = prefix <> "NoArguments"
  go fuel env e
    | fuel <= 0 = Nothing
    | otherwise =
        let
          Tuple head args = collectFlatApps e
        in
          case peel head, args of
            Var (Qualified (Just (ModuleName m)) (Ident i)), [ l, r ]
              | m == modStr && i == prodName ->
                  ArgsProduct <$> go (fuel - 1) env l <*> go (fuel - 1) env r
            Var (Qualified (Just (ModuleName m)) (Ident i)), [ dict ]
              | m == modStr && i == argName ->
                  Just (ArgsField dict)
            Var (Qualified (Just (ModuleName m)) (Ident i)), []
              | m == modStr && i == noArgsName ->
                  Just ArgsEmpty
            _, [] -> resolveAlias env e >>= go (fuel - 1) env
            _, _ -> Nothing

walkSum :: forall a. Array PathStep -> SumTree a -> Maybe a
walkSum path tree = case A.uncons path, tree of
  Nothing, SumCtor leaf -> Just leaf
  Just { head: GoInl, tail }, SumBranch l _ -> walkSum tail l
  Just { head: GoInr, tail }, SumBranch _ r -> walkSum tail r
  _, _ -> Nothing

zipRep :: RepVal -> ArgsTree -> Maybe (Array FieldOp)
zipRep rep tree = case rep, tree of
  RepNoArgs, ArgsEmpty -> Just []
  RepField f, ArgsField d -> Just [ { field: f, dict: d } ]
  RepProduct rl rr, ArgsProduct tl tr -> (<>) <$> zipRep rl tl <*> zipRep rr tr
  _, _ -> Nothing

collectEntries
  :: forall a
   . (a -> { ctorName :: String, args :: ArgsTree })
  -> GenericShape
  -> SumTree a
  -> Maybe (Array DeforestEntry)
collectEntries unpack shape tree = case shape of
  SingleCtor rep -> case tree of
    SumCtor leaf -> do
      let { ctorName, args } = unpack leaf
      ops <- zipRep rep args
      Just [ { ctorQual: Nothing, ctorName, ops } ]
    _ -> Nothing
  MultiCtor ctors ->
    traverse
      ( \c -> do
          leaf <- walkSum c.sumPath tree
          let { ctorName, args } = unpack leaf
          ops <- zipRep c.repVal args
          Just { ctorQual: Just c.ctorQual, ctorName, ops }
      )
      ctors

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
  (Accessor obj (GetCtorField f.ctorQual f.ctorType f.tyName f.ctorIdent f.prop f.idx))

applyArgs :: NeutralExpr -> Array NeutralExpr -> NeutralExpr
applyArgs fn args = case NEA.fromArray args of
  Just neArgs -> NeutralExpr (App fn neArgs)
  Nothing -> fn

maxDictLevel :: Array FieldOp -> Int
maxDictLevel = foldl (\m op -> max m (maxLevel op.dict)) 0
