-- | General deforestation of `Data.Generic.Rep` typeclass derivations
-- | (`Data.Eq.Generic.genericEq`, `Data.Ord.Generic.genericCompare`,
-- | `Data.Show.Generic.genericShow`).
-- |
-- | When applied to a statically known `Generic` dictionary `{ to, from }`
-- | (where `from` maps ADT constructors via `OpIsTag` / direct field projections
-- | into `Inl` / `Inr` / `Product` / `NoArguments` trees) and a finite static
-- | `generic{Eq,Ord,Show}{Sum,Constructor,Product,Argument,NoArguments}`
-- | dictionary tree, this pass compiles the operation directly into native
-- | `OpIsTag` branch dispatch and direct field comparisons/formatting with zero
-- | intermediate `Inl`/`Inr`/`Product` heap allocations and zero sum-tree
-- | closure dispatch.
module Phpurs.TastPass.GenericDeforest (optimize) where

import Prelude

import Data.Array as A
import Data.Array.NonEmpty as NEA
import Data.Foldable (foldl, foldr)
import Data.Map (Map)
import Data.Map as Map
import Data.Maybe (Maybe(..))
import Data.Newtype (unwrap)
import Data.Traversable (traverse)
import Data.Tuple (Tuple(..))
import PureScript.Backend.Optimizer.Convert (BackendModule)
import PureScript.Backend.Optimizer.CoreFn
  ( ConstructorType(..)
  , ExprType(..)
  , Ident(..)
  , Literal(..)
  , ModuleName(..)
  , Prop(..)
  , ProperName(..)
  , Qualified(..)
  )
import PureScript.Backend.Optimizer.Semantics (NeutralExpr(..))
import PureScript.Backend.Optimizer.Syntax
  ( BackendAccessor(..)
  , BackendOperator(..)
  , BackendOperator1(..)
  , BackendOperator2(..)
  , BackendOperatorOrd(..)
  , BackendSyntax(..)
  , Level(..)
  , Pair(..)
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

data EqTree
  = EqSum EqTree EqTree
  | EqCtor EqTree
  | EqProduct EqTree EqTree
  | EqArg NeutralExpr
  | EqNoArgs
  | EqNoCtors

data OrdTree
  = OrdSum OrdTree OrdTree
  | OrdCtor OrdTree
  | OrdProduct OrdTree OrdTree
  | OrdArg NeutralExpr
  | OrdNoArgs
  | OrdNoCtors

data ShowTree
  = ShowSum ShowTree ShowTree
  | ShowCtor String ShowArgsTree
  | ShowNoCtors

data ShowArgsTree
  = ShowArgsProduct ShowArgsTree ShowArgsTree
  | ShowArgsArg NeutralExpr
  | ShowArgsNoArgs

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

type LetFrame =
  { ident :: Maybe Ident
  , level :: Level
  , value :: NeutralExpr
  }

optimize :: BackendModule -> BackendModule
optimize mod =
  let
    allBindings = A.concatMap _.bindings mod.bindings
    topBindings = Map.fromFoldable allBindings
    genericMap = Map.fromFoldable
      ( A.mapMaybe
          (\(Tuple ident expr) -> map (\g -> Tuple ident g) (parseGenericDict expr))
          allBindings
      )
  in
    if Map.isEmpty genericMap then mod
    else
      let
        env0 :: Env
        env0 = { modName: mod.name, topBindings, genericMap, locals: Map.empty }
      in
        mod
          { bindings = map
              ( \g -> g
                  { bindings = map
                      (\(Tuple ident expr) -> Tuple ident (rewriteExpr env0 expr))
                      g.bindings
                  }
              )
              mod.bindings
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

-- | Parse a `Generic` dictionary `{ to: ..., from: \x -> ... }` into its
-- | constructor-to-representation mapping.
parseGenericDict :: NeutralExpr -> Maybe GenericShape
parseGenericDict expr = case peel expr of
  Lit (LitRecord props) -> do
    fromExpr <- findProp "from" props
    parseFromLambda fromExpr
  _ -> Nothing

findProp :: String -> Array (Prop NeutralExpr) -> Maybe NeutralExpr
findProp name = A.findMap (\(Prop k v) -> if k == name then Just v else Nothing)

parseFromLambda :: NeutralExpr -> Maybe GenericShape
parseFromLambda expr = case peel expr of
  Abs params body
    | [ Tuple _ xLvl ] <- NEA.toArray params ->
        case peel body of
          Branch pairs def
            | Fail _ <- peel def -> do
                ctors <- traverse (parseCtorBranch xLvl) (NEA.toArray pairs)
                let quals = map _.ctorQual ctors
                let paths = map _.sumPath ctors
                if
                  A.null ctors
                    || A.length (A.nub quals) /= A.length quals
                    || A.length (A.nub paths) /= A.length paths then Nothing
                else Just (MultiCtor (A.sortWith _.sumPath ctors))
          _ -> do
            Tuple sumPath repVal <- parseSumAndRep xLvl body
            if A.null sumPath then Just (SingleCtor repVal)
            else Nothing
  _ -> Nothing

parseCtorBranch :: Level -> Pair NeutralExpr -> Maybe CtorRep
parseCtorBranch xLvl (Pair cond rhs) = case peel cond of
  PrimOp (Op1 (OpIsTag ctorQual) subj)
    | Local _ l <- peel subj
    , l == xLvl -> do
        Tuple sumPath repVal <- parseSumAndRep xLvl rhs
        Just { ctorQual, sumPath, repVal }
  _ -> Nothing

parseSumAndRep :: Level -> NeutralExpr -> Maybe (Tuple (Array PathStep) RepVal)
parseSumAndRep xLvl = go []
  where
  go path e = case peel e of
    CtorSaturated (Qualified (Just (ModuleName "Data.Generic.Rep")) (Ident "Inl")) _ _ _
      [ Tuple _ inner ] -> go (A.snoc path GoInl) inner
    CtorSaturated (Qualified (Just (ModuleName "Data.Generic.Rep")) (Ident "Inr")) _ _ _
      [ Tuple _ inner ] -> go (A.snoc path GoInr) inner
    _ -> do
      repVal <- parseRepVal xLvl e
      Just (Tuple path repVal)

parseRepVal :: Level -> NeutralExpr -> Maybe RepVal
parseRepVal xLvl = go
  where
  go e = case peel e of
    CtorSaturated (Qualified (Just (ModuleName "Data.Generic.Rep")) (Ident "NoArguments")) _ _ _ [] ->
      Just RepNoArgs
    Var (Qualified (Just (ModuleName "Data.Generic.Rep")) (Ident "NoArguments")) ->
      Just RepNoArgs
    CtorSaturated (Qualified (Just (ModuleName "Data.Generic.Rep")) (Ident "Product")) _ _ _
      [ Tuple _ l, Tuple _ r ] ->
      RepProduct <$> go l <*> go r
    Accessor subj (GetCtorField ctorQual _ tyName ctorIdent prop idx)
      | Local _ l <- peel subj
      , l == xLvl ->
          Just (RepField { ctorQual, tyName, ctorIdent, prop, idx })
    _ -> Nothing

-- | Rewrite all `genericEq` / `genericCompare` / `genericShow` applications in
-- | scope while tracking local `Let` bindings so CSE'd dict trees are resolved.
rewriteExpr :: Env -> NeutralExpr -> NeutralExpr
rewriteExpr env expr@(NeutralExpr syntax) = case syntax of
  Let mbId lvl val body ->
    let
      val' = rewriteExpr env val
      env' = env { locals = Map.insert lvl val' env.locals }
    in
      NeutralExpr (Let mbId lvl val' (rewriteExpr env' body))
  EffectBind mbId lvl val body ->
    let
      val' = rewriteExpr env val
      env' = env { locals = Map.delete lvl env.locals }
    in
      NeutralExpr (EffectBind mbId lvl val' (rewriteExpr env' body))
  Abs params body ->
    let
      env' = env
        { locals = foldl (\m (Tuple _ l) -> Map.delete l m) env.locals (NEA.toArray params) }
    in
      NeutralExpr (Abs params (rewriteExpr env' body))
  UncurriedAbs params body ->
    let
      env' = env { locals = foldl (\m (Tuple _ l) -> Map.delete l m) env.locals params }
    in
      NeutralExpr (UncurriedAbs params (rewriteExpr env' body))
  UncurriedEffectAbs params body ->
    let
      env' = env { locals = foldl (\m (Tuple _ l) -> Map.delete l m) env.locals params }
    in
      NeutralExpr (UncurriedEffectAbs params (rewriteExpr env' body))
  LetRec lvl binds body ->
    let
      env' = env { locals = Map.delete lvl env.locals }
    in
      NeutralExpr
        ( LetRec lvl
            (map (\(Tuple id v) -> Tuple id (rewriteExpr env' v)) binds)
            (rewriteExpr env' body)
        )
  App _ _ ->
    case tryDeforestGeneric env expr of
      Just deforested -> rewriteExpr env deforested
      Nothing -> NeutralExpr (map (rewriteExpr env) syntax)
  _ -> NeutralExpr (map (rewriteExpr env) syntax)

tryDeforestGeneric :: Env -> NeutralExpr -> Maybe NeutralExpr
tryDeforestGeneric env expr =
  let
    Tuple head allArgs = collectFlatApps expr
  in
    case peel head of
      Var (Qualified (Just (ModuleName "Data.Eq.Generic")) (Ident "genericEq"))
        | A.length allArgs >= 2
        , [ genArg, dictArg ] <- A.take 2 allArgs -> do
            shape <- resolveGeneric env genArg
            tree <- parseEqTree 32 env dictArg
            deforestEq expr shape tree (A.drop 2 allArgs)
      Var (Qualified (Just (ModuleName "Data.Ord.Generic")) (Ident "genericCompare"))
        | A.length allArgs >= 2
        , [ genArg, dictArg ] <- A.take 2 allArgs -> do
            shape <- resolveGeneric env genArg
            tree <- parseOrdTree 32 env dictArg
            deforestOrd expr shape tree (A.drop 2 allArgs)
      Var (Qualified (Just (ModuleName "Data.Show.Generic")) (Ident "genericShow"))
        | A.length allArgs >= 2
        , [ genArg, dictArg ] <- A.take 2 allArgs -> do
            shape <- resolveGeneric env genArg
            tree <- parseShowTree 32 env dictArg
            deforestShow expr shape tree (A.drop 2 allArgs)
      _ -> Nothing

resolveGeneric :: Env -> NeutralExpr -> Maybe GenericShape
resolveGeneric env e = case peel e of
  Var (Qualified (Just m) ident) | m == env.modName ->
    Map.lookup ident env.genericMap
  Local _ lvl ->
    Map.lookup lvl env.locals >>= parseGenericDict
  _ -> parseGenericDict e

resolveAlias :: Int -> Env -> NeutralExpr -> Maybe NeutralExpr
resolveAlias fuel env e
  | fuel <= 0 = Nothing
  | otherwise = case peel e of
      Var (Qualified (Just m) ident) | m == env.modName ->
        Map.lookup ident env.topBindings
      Local _ lvl ->
        Map.lookup lvl env.locals
      _ -> Nothing

parseEqTree :: Int -> Env -> NeutralExpr -> Maybe EqTree
parseEqTree fuel env e
  | fuel <= 0 = Nothing
  | otherwise =
      let
        Tuple head args = collectFlatApps e
      in
        case peel head, args of
          Var (Qualified (Just (ModuleName "Data.Eq.Generic")) (Ident "genericEqSum")), [ l, r ] ->
            EqSum <$> parseEqTree (fuel - 1) env l <*> parseEqTree (fuel - 1) env r
          Var (Qualified (Just (ModuleName "Data.Eq.Generic")) (Ident "genericEqConstructor")),
          [ inner ] ->
            EqCtor <$> parseEqTree (fuel - 1) env inner
          Var (Qualified (Just (ModuleName "Data.Eq.Generic")) (Ident "genericEqProduct")),
          [ l, r ] ->
            EqProduct <$> parseEqTree (fuel - 1) env l <*> parseEqTree (fuel - 1) env r
          Var (Qualified (Just (ModuleName "Data.Eq.Generic")) (Ident "genericEqArgument")),
          [ dict ] ->
            Just (EqArg dict)
          Var (Qualified (Just (ModuleName "Data.Eq.Generic")) (Ident "genericEqNoArguments")), [] ->
            Just EqNoArgs
          Var (Qualified (Just (ModuleName "Data.Eq.Generic")) (Ident "genericEqNoConstructors")),
          [] ->
            Just EqNoCtors
          _, [] -> case resolveAlias fuel env e of
            Just resolved -> parseEqTree (fuel - 1) env resolved
            Nothing -> Nothing
          _, _ -> Nothing

parseOrdTree :: Int -> Env -> NeutralExpr -> Maybe OrdTree
parseOrdTree fuel env e
  | fuel <= 0 = Nothing
  | otherwise =
      let
        Tuple head args = collectFlatApps e
      in
        case peel head, args of
          Var (Qualified (Just (ModuleName "Data.Ord.Generic")) (Ident "genericOrdSum")), [ l, r ] ->
            OrdSum <$> parseOrdTree (fuel - 1) env l <*> parseOrdTree (fuel - 1) env r
          Var (Qualified (Just (ModuleName "Data.Ord.Generic")) (Ident "genericOrdConstructor")),
          [ inner ] ->
            OrdCtor <$> parseOrdTree (fuel - 1) env inner
          Var (Qualified (Just (ModuleName "Data.Ord.Generic")) (Ident "genericOrdProduct")),
          [ l, r ] ->
            OrdProduct <$> parseOrdTree (fuel - 1) env l <*> parseOrdTree (fuel - 1) env r
          Var (Qualified (Just (ModuleName "Data.Ord.Generic")) (Ident "genericOrdArgument")),
          [ dict ] ->
            Just (OrdArg dict)
          Var (Qualified (Just (ModuleName "Data.Ord.Generic")) (Ident "genericOrdNoArguments")),
          [] ->
            Just OrdNoArgs
          Var (Qualified (Just (ModuleName "Data.Ord.Generic")) (Ident "genericOrdNoConstructors")),
          [] ->
            Just OrdNoCtors
          _, [] -> case resolveAlias fuel env e of
            Just resolved -> parseOrdTree (fuel - 1) env resolved
            Nothing -> Nothing
          _, _ -> Nothing

parseShowTree :: Int -> Env -> NeutralExpr -> Maybe ShowTree
parseShowTree fuel env e
  | fuel <= 0 = Nothing
  | otherwise =
      let
        Tuple head args = collectFlatApps e
      in
        case peel head, args of
          Var (Qualified (Just (ModuleName "Data.Show.Generic")) (Ident "genericShowSum")),
          [ l, r ] ->
            ShowSum <$> parseShowTree (fuel - 1) env l <*> parseShowTree (fuel - 1) env r
          Var (Qualified (Just (ModuleName "Data.Show.Generic")) (Ident "genericShowConstructor")),
          [ argsDict, symDict ] -> do
            ctorName <- extractReflectSymbol fuel env symDict
            argsTree <- parseShowArgsTree (fuel - 1) env argsDict
            Just (ShowCtor ctorName argsTree)
          Var
            (Qualified (Just (ModuleName "Data.Show.Generic")) (Ident "genericShowNoConstructors")),
          [] ->
            Just ShowNoCtors
          _, [] -> case resolveAlias fuel env e of
            Just resolved -> parseShowTree (fuel - 1) env resolved
            Nothing -> Nothing
          _, _ -> Nothing

parseShowArgsTree :: Int -> Env -> NeutralExpr -> Maybe ShowArgsTree
parseShowArgsTree fuel env e
  | fuel <= 0 = Nothing
  | otherwise =
      let
        Tuple head args = collectFlatApps e
      in
        case peel head, args of
          Var (Qualified (Just (ModuleName "Data.Show.Generic")) (Ident "genericShowArgsProduct")),
          [ l, r ] ->
            ShowArgsProduct <$> parseShowArgsTree (fuel - 1) env l
              <*> parseShowArgsTree (fuel - 1) env r
          Var (Qualified (Just (ModuleName "Data.Show.Generic")) (Ident "genericShowArgsArgument")),
          [ dict ] ->
            Just (ShowArgsArg dict)
          Var
            (Qualified (Just (ModuleName "Data.Show.Generic")) (Ident "genericShowArgsNoArguments")),
          [] ->
            Just ShowArgsNoArgs
          _, [] -> case resolveAlias fuel env e of
            Just resolved -> parseShowArgsTree (fuel - 1) env resolved
            Nothing -> Nothing
          _, _ -> Nothing

extractReflectSymbol :: Int -> Env -> NeutralExpr -> Maybe String
extractReflectSymbol fuel env e
  | fuel <= 0 = Nothing
  | otherwise = case peel e of
      Lit (LitRecord props) -> do
        fn <- findProp "reflectSymbol" props
        case peel fn of
          Abs _ body -> case peel body of
            Lit (LitString s) -> Just s
            _ -> Nothing
          _ -> Nothing
      _ -> case resolveAlias fuel env e of
        Just resolved -> extractReflectSymbol (fuel - 1) env resolved
        Nothing -> Nothing

-- | Align constructor representations against `EqTree` / `OrdTree` / `ShowTree`.
walkEqSum :: Array PathStep -> EqTree -> Maybe EqTree
walkEqSum path tree = case A.uncons path, tree of
  Nothing, EqCtor inner -> Just inner
  Just { head: GoInl, tail }, EqSum l _ -> walkEqSum tail l
  Just { head: GoInr, tail }, EqSum _ r -> walkEqSum tail r
  _, _ -> Nothing

zipEqRep :: RepVal -> EqTree -> Maybe (Array FieldOp)
zipEqRep rep tree = case rep, tree of
  RepNoArgs, EqNoArgs -> Just []
  RepField f, EqArg d -> Just [ { field: f, dict: d } ]
  RepProduct rl rr, EqProduct tl tr -> (<>) <$> zipEqRep rl tl <*> zipEqRep rr tr
  _, _ -> Nothing

walkOrdSum :: Array PathStep -> OrdTree -> Maybe OrdTree
walkOrdSum path tree = case A.uncons path, tree of
  Nothing, OrdCtor inner -> Just inner
  Just { head: GoInl, tail }, OrdSum l _ -> walkOrdSum tail l
  Just { head: GoInr, tail }, OrdSum _ r -> walkOrdSum tail r
  _, _ -> Nothing

zipOrdRep :: RepVal -> OrdTree -> Maybe (Array FieldOp)
zipOrdRep rep tree = case rep, tree of
  RepNoArgs, OrdNoArgs -> Just []
  RepField f, OrdArg d -> Just [ { field: f, dict: d } ]
  RepProduct rl rr, OrdProduct tl tr -> (<>) <$> zipOrdRep rl tl <*> zipOrdRep rr tr
  _, _ -> Nothing

walkShowSum :: Array PathStep -> ShowTree -> Maybe { ctorName :: String, argsTree :: ShowArgsTree }
walkShowSum path tree = case A.uncons path, tree of
  Nothing, ShowCtor ctorName argsTree -> Just { ctorName, argsTree }
  Just { head: GoInl, tail }, ShowSum l _ -> walkShowSum tail l
  Just { head: GoInr, tail }, ShowSum _ r -> walkShowSum tail r
  _, _ -> Nothing

zipShowRep :: RepVal -> ShowArgsTree -> Maybe (Array FieldOp)
zipShowRep rep tree = case rep, tree of
  RepNoArgs, ShowArgsNoArgs -> Just []
  RepField f, ShowArgsArg d -> Just [ { field: f, dict: d } ]
  RepProduct rl rr, ShowArgsProduct tl tr -> (<>) <$> zipShowRep rl tl <*> zipShowRep rr tr
  _, _ -> Nothing

-- | Hoist non-trivial field dictionaries outside any returned closure so
-- | dictionary expressions are evaluated eagerly and at most once.
hoistFieldDicts
  :: Int
  -> Array { ctorQual :: Maybe (Qualified Ident), ctorName :: String, ops :: Array FieldOp }
  -> { nextLvl :: Int
     , frames :: Array LetFrame
     , items ::
         Array { ctorQual :: Maybe (Qualified Ident), ctorName :: String, ops :: Array FieldOp }
     }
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

-- | Deforest `genericEq`.
deforestEq :: NeutralExpr -> GenericShape -> EqTree -> Array NeutralExpr -> Maybe NeutralExpr
deforestEq origExpr shape tree extraArgs = do
  entries <- case shape of
    SingleCtor rep -> case tree of
      EqCtor inner -> do
        ops <- zipEqRep rep inner
        Just [ { ctorQual: Nothing, ctorName: "", ops } ]
      _ -> Nothing
    MultiCtor ctors ->
      traverse
        ( \c -> do
            inner <- walkEqSum c.sumPath tree
            ops <- zipEqRep c.repVal inner
            Just { ctorQual: Just c.ctorQual, ctorName: "", ops }
        )
        ctors
  let
    base0 = max (maxLevel origExpr) (maxDictLevel (A.concatMap _.ops entries)) + 1
    hoisted = hoistFieldDicts base0 entries
    xLvl = Level hoisted.nextLvl
    yLvl = Level (hoisted.nextLvl + 1)
    xBinder = Tuple (Just (Ident "__gd_x")) xLvl
    yBinder = Tuple (Just (Ident "__gd_y")) yLvl
    xRef = NeutralExpr (Local (Just (Ident "__gd_x")) xLvl)
    yRef = NeutralExpr (Local (Just (Ident "__gd_y")) yLvl)
  body <- buildEqBody xRef yRef hoisted.items
  let
    fnTy = Func [ Any, Any ] Boolean
    fn2 = NeutralExpr (Typed fnTy (NeutralExpr (Abs (NEA.cons' xBinder [ yBinder ]) body)))
    withDicts = rewrapLetFrames hoisted.frames fn2
  Just (applyArgs withDicts extraArgs)

buildEqBody
  :: NeutralExpr
  -> NeutralExpr
  -> Array { ctorQual :: Maybe (Qualified Ident), ctorName :: String, ops :: Array FieldOp }
  -> Maybe NeutralExpr
buildEqBody xRef yRef items = case items of
  [ { ctorQual: Nothing, ops } ] -> Just (buildEqFields xRef yRef ops)
  _ -> do
    pairs <- traverse
      ( \item -> case item.ctorQual of
          Nothing -> Nothing
          Just q ->
            let
              sameTag = NeutralExpr (PrimOp (Op1 (OpIsTag q) yRef))
              rhs =
                if A.null item.ops then sameTag
                else NeutralExpr
                  (PrimOp (Op2 OpBooleanAnd sameTag (buildEqFields xRef yRef item.ops)))
            in
              Just (Pair (NeutralExpr (PrimOp (Op1 (OpIsTag q) xRef))) rhs)
      )
      items
    nePairs <- NEA.fromArray pairs
    Just (NeutralExpr (Branch nePairs (NeutralExpr (Fail "Failed pattern match"))))

buildEqFields :: NeutralExpr -> NeutralExpr -> Array FieldOp -> NeutralExpr
buildEqFields xRef yRef ops = case A.uncons ops of
  Nothing -> NeutralExpr (Lit (LitBoolean true))
  Just { head, tail } ->
    foldl
      (\acc op -> NeutralExpr (PrimOp (Op2 OpBooleanAnd acc (emitEqField xRef yRef op))))
      (emitEqField xRef yRef head)
      tail

emitEqField :: NeutralExpr -> NeutralExpr -> FieldOp -> NeutralExpr
emitEqField xRef yRef op =
  let
    a = readField xRef op.field
    b = readField yRef op.field
  in
    case peel op.dict of
      Var (Qualified (Just (ModuleName "Data.Eq")) (Ident "eqInt")) ->
        NeutralExpr (PrimOp (Op2 (OpIntOrd OpEq) a b))
      Var (Qualified (Just (ModuleName "Data.Eq")) (Ident "eqString")) ->
        NeutralExpr (PrimOp (Op2 (OpStringOrd OpEq) a b))
      Var (Qualified (Just (ModuleName "Data.Eq")) (Ident "eqBoolean")) ->
        NeutralExpr (PrimOp (Op2 (OpBooleanOrd OpEq) a b))
      Var (Qualified (Just (ModuleName "Data.Eq")) (Ident "eqChar")) ->
        NeutralExpr (PrimOp (Op2 (OpCharOrd OpEq) a b))
      Var (Qualified (Just (ModuleName "Data.Eq")) (Ident "eqNumber")) ->
        NeutralExpr (PrimOp (Op2 (OpNumberOrd OpEq) a b))
      _ ->
        NeutralExpr (App (NeutralExpr (Accessor op.dict (GetProp "eq"))) (NEA.cons' a [ b ]))

-- | Deforest `genericCompare`.
deforestOrd :: NeutralExpr -> GenericShape -> OrdTree -> Array NeutralExpr -> Maybe NeutralExpr
deforestOrd origExpr shape tree extraArgs = do
  entries <- case shape of
    SingleCtor rep -> case tree of
      OrdCtor inner -> do
        ops <- zipOrdRep rep inner
        Just [ { ctorQual: Nothing, ctorName: "", ops } ]
      _ -> Nothing
    MultiCtor ctors ->
      traverse
        ( \c -> do
            inner <- walkOrdSum c.sumPath tree
            ops <- zipOrdRep c.repVal inner
            Just { ctorQual: Just c.ctorQual, ctorName: "", ops }
        )
        ctors
  let
    base0 = max (maxLevel origExpr) (maxDictLevel (A.concatMap _.ops entries)) + 1
    hoisted = hoistFieldDicts base0 entries
    xLvl = Level hoisted.nextLvl
    yLvl = Level (hoisted.nextLvl + 1)
    xBinder = Tuple (Just (Ident "__gd_x")) xLvl
    yBinder = Tuple (Just (Ident "__gd_y")) yLvl
    xRef = NeutralExpr (Local (Just (Ident "__gd_x")) xLvl)
    yRef = NeutralExpr (Local (Just (Ident "__gd_y")) yLvl)
    nextLvl = hoisted.nextLvl + 2
  body <- buildOrdBody nextLvl xRef yRef hoisted.items
  let
    orderingTy = ADT "Data.Ordering.Ordering" [ "Data", "Ordering", "Ordering" ] []
    fnTy = Func [ Any, Any ] orderingTy
    fn2 = NeutralExpr (Typed fnTy (NeutralExpr (Abs (NEA.cons' xBinder [ yBinder ]) body)))
    withDicts = rewrapLetFrames hoisted.frames fn2
  Just (applyArgs withDicts extraArgs)

buildOrdBody
  :: Int
  -> NeutralExpr
  -> NeutralExpr
  -> Array { ctorQual :: Maybe (Qualified Ident), ctorName :: String, ops :: Array FieldOp }
  -> Maybe NeutralExpr
buildOrdBody startLvl xRef yRef items = case items of
  [ { ctorQual: Nothing, ops } ] -> Just (buildOrdFields startLvl xRef yRef ops)
  _ -> do
    let m = A.length items
    let tagYLvl = Level startLvl
    let tagYRef = NeutralExpr (Local (Just (Ident "__gd_tag_y")) tagYLvl)
    tagYPairs <- traverse
      ( \(Tuple idx item) -> case item.ctorQual of
          Nothing -> Nothing
          Just q -> Just
            (Pair (NeutralExpr (PrimOp (Op1 (OpIsTag q) yRef))) (NeutralExpr (Lit (LitInt idx))))
      )
      (A.mapWithIndex Tuple items)
    neTagYPairs <- NEA.fromArray tagYPairs
    let tagYExpr = NeutralExpr (Branch neTagYPairs (NeutralExpr (Fail "Failed pattern match")))
    xPairs <- traverse
      ( \(Tuple idx item) -> case item.ctorQual of
          Nothing -> Nothing
          Just q ->
            let
              sameBranch = buildOrdFields (startLvl + 1) xRef yRef item.ops
              eqCond = NeutralExpr
                (PrimOp (Op2 (OpIntOrd OpEq) tagYRef (NeutralExpr (Lit (LitInt idx)))))
              rhs =
                if m <= 1 then sameBranch
                else if idx == 0 then
                  NeutralExpr (Branch (NEA.singleton (Pair eqCond sameBranch)) orderingCtorLT)
                else if idx == m - 1 then
                  NeutralExpr (Branch (NEA.singleton (Pair eqCond sameBranch)) orderingCtorGT)
                else
                  let
                    ltCond = NeutralExpr
                      (PrimOp (Op2 (OpIntOrd OpLt) (NeutralExpr (Lit (LitInt idx))) tagYRef))
                  in
                    NeutralExpr
                      ( Branch (NEA.cons' (Pair eqCond sameBranch) [ Pair ltCond orderingCtorLT ])
                          orderingCtorGT
                      )
            in
              Just (Pair (NeutralExpr (PrimOp (Op1 (OpIsTag q) xRef))) rhs)
      )
      (A.mapWithIndex Tuple items)
    neXPairs <- NEA.fromArray xPairs
    Just
      ( NeutralExpr
          ( Let (Just (Ident "__gd_tag_y")) tagYLvl tagYExpr
              (NeutralExpr (Branch neXPairs (NeutralExpr (Fail "Failed pattern match"))))
          )
      )

buildOrdFields :: Int -> NeutralExpr -> NeutralExpr -> Array FieldOp -> NeutralExpr
buildOrdFields startLvl xRef yRef ops = go startLvl ops
  where
  go lvl xs = case A.uncons xs of
    Nothing -> orderingCtorEQ
    Just { head, tail }
      | A.null tail -> emitOrdField xRef yRef head
      | otherwise ->
          let
            rLvl = Level lvl
            rRef = NeutralExpr (Local (Just (Ident "__gd_ord")) rLvl)
            isEq = NeutralExpr
              ( PrimOp
                  ( Op1 (OpIsTag (Qualified (Just (ModuleName "Data.Ordering")) (Ident "EQ"))) rRef
                  )
              )
          in
            NeutralExpr
              ( Let (Just (Ident "__gd_ord")) rLvl (emitOrdField xRef yRef head)
                  (NeutralExpr (Branch (NEA.singleton (Pair isEq (go (lvl + 1) tail))) rRef))
              )

emitOrdField :: NeutralExpr -> NeutralExpr -> FieldOp -> NeutralExpr
emitOrdField xRef yRef op =
  let
    a = readField xRef op.field
    b = readField yRef op.field
    primImpl name = NeutralExpr
      ( App (NeutralExpr (Var (Qualified (Just (ModuleName "Data.Ord")) (Ident name))))
          (NEA.cons' orderingCtorLT [ orderingCtorEQ, orderingCtorGT, a, b ])
      )
  in
    case peel op.dict of
      Var (Qualified (Just (ModuleName "Data.Ord")) (Ident "ordInt")) -> primImpl "ordIntImpl"
      Var (Qualified (Just (ModuleName "Data.Ord")) (Ident "ordString")) -> primImpl "ordStringImpl"
      Var (Qualified (Just (ModuleName "Data.Ord")) (Ident "ordChar")) -> primImpl "ordCharImpl"
      Var (Qualified (Just (ModuleName "Data.Ord")) (Ident "ordBoolean")) -> primImpl
        "ordBooleanImpl"
      Var (Qualified (Just (ModuleName "Data.Ord")) (Ident "ordNumber")) -> primImpl "ordNumberImpl"
      _ ->
        NeutralExpr (App (NeutralExpr (Accessor op.dict (GetProp "compare"))) (NEA.cons' a [ b ]))

orderingCtorLT :: NeutralExpr
orderingCtorLT = NeutralExpr
  ( CtorSaturated (Qualified (Just (ModuleName "Data.Ordering")) (Ident "LT")) SumType
      (ProperName "Ordering")
      (Ident "LT")
      []
  )

orderingCtorEQ :: NeutralExpr
orderingCtorEQ = NeutralExpr
  ( CtorSaturated (Qualified (Just (ModuleName "Data.Ordering")) (Ident "EQ")) SumType
      (ProperName "Ordering")
      (Ident "EQ")
      []
  )

orderingCtorGT :: NeutralExpr
orderingCtorGT = NeutralExpr
  ( CtorSaturated (Qualified (Just (ModuleName "Data.Ordering")) (Ident "GT")) SumType
      (ProperName "Ordering")
      (Ident "GT")
      []
  )

-- | Deforest `genericShow`.
deforestShow :: NeutralExpr -> GenericShape -> ShowTree -> Array NeutralExpr -> Maybe NeutralExpr
deforestShow origExpr shape tree extraArgs = do
  entries <- case shape of
    SingleCtor rep -> case tree of
      ShowCtor ctorName argsTree -> do
        ops <- zipShowRep rep argsTree
        Just [ { ctorQual: Nothing, ctorName, ops } ]
      _ -> Nothing
    MultiCtor ctors ->
      traverse
        ( \c -> do
            { ctorName, argsTree } <- walkShowSum c.sumPath tree
            ops <- zipShowRep c.repVal argsTree
            Just { ctorQual: Just c.ctorQual, ctorName, ops }
        )
        ctors
  let
    base0 = max (maxLevel origExpr) (maxDictLevel (A.concatMap _.ops entries)) + 1
    hoisted = hoistFieldDicts base0 entries
    xLvl = Level hoisted.nextLvl
    xBinder = Tuple (Just (Ident "__gd_x")) xLvl
    xRef = NeutralExpr (Local (Just (Ident "__gd_x")) xLvl)
  body <- buildShowBody xRef hoisted.items
  let
    fnTy = Func [ Any ] String
    fn1 = NeutralExpr (Typed fnTy (NeutralExpr (Abs (NEA.singleton xBinder) body)))
    withDicts = rewrapLetFrames hoisted.frames fn1
  Just (applyArgs withDicts extraArgs)

buildShowBody
  :: NeutralExpr
  -> Array { ctorQual :: Maybe (Qualified Ident), ctorName :: String, ops :: Array FieldOp }
  -> Maybe NeutralExpr
buildShowBody xRef items = case items of
  [ { ctorQual: Nothing, ctorName, ops } ] -> Just (buildShowCtor xRef ctorName ops)
  _ -> do
    pairs <- traverse
      ( \item -> case item.ctorQual of
          Nothing -> Nothing
          Just q ->
            Just
              ( Pair (NeutralExpr (PrimOp (Op1 (OpIsTag q) xRef)))
                  (buildShowCtor xRef item.ctorName item.ops)
              )
      )
      items
    nePairs <- NEA.fromArray pairs
    Just (NeutralExpr (Branch nePairs (NeutralExpr (Fail "Failed pattern match"))))

-- | Matches `Data.Show.Generic.genericShowConstructor` verbatim:
-- |   - 0 args: `"CtorName"`
-- |   - N args: `"(CtorName " <> show a0 <> " " <> show a1 <> ... <> ")"`
buildShowCtor :: NeutralExpr -> String -> Array FieldOp -> NeutralExpr
buildShowCtor xRef ctorName ops = case A.uncons ops of
  Nothing -> NeutralExpr (Lit (LitString ctorName))
  Just { head, tail } ->
    let
      prefix = NeutralExpr (Lit (LitString ("(" <> ctorName <> " ")))
      first = strAppend prefix (emitShowField xRef head)
      withRest = foldl
        ( \acc op -> strAppend (strAppend acc (NeutralExpr (Lit (LitString " "))))
            (emitShowField xRef op)
        )
        first
        tail
    in
      strAppend withRest (NeutralExpr (Lit (LitString ")")))

strAppend :: NeutralExpr -> NeutralExpr -> NeutralExpr
strAppend a b = NeutralExpr (PrimOp (Op2 OpStringAppend a b))

emitShowField :: NeutralExpr -> FieldOp -> NeutralExpr
emitShowField xRef op =
  let
    a = readField xRef op.field
    primShow name = NeutralExpr
      ( App (NeutralExpr (Var (Qualified (Just (ModuleName "Data.Show")) (Ident name))))
          (NEA.singleton a)
      )
  in
    case peel op.dict of
      Var (Qualified (Just (ModuleName "Data.Show")) (Ident "showInt")) -> primShow "showIntImpl"
      Var (Qualified (Just (ModuleName "Data.Show")) (Ident "showString")) -> primShow
        "showStringImpl"
      Var (Qualified (Just (ModuleName "Data.Show")) (Ident "showChar")) -> primShow "showCharImpl"
      Var (Qualified (Just (ModuleName "Data.Show")) (Ident "showNumber")) -> primShow
        "showNumberImpl"
      Var (Qualified (Just (ModuleName "Data.Show")) (Ident "showBoolean")) ->
        NeutralExpr
          ( Branch (NEA.singleton (Pair a (NeutralExpr (Lit (LitString "true")))))
              (NeutralExpr (Lit (LitString "false")))
          )
      _ ->
        NeutralExpr (App (NeutralExpr (Accessor op.dict (GetProp "show"))) (NEA.singleton a))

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
